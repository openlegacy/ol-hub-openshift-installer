#!/usr/bin/env bash
# Keycloak realm ol-hub. Three kinds of Keycloak (KC_MODE, derive_keycloak):
#   bundled   the one this installer runs. Its realm is kept in sync on every run (keycloak_sync).
#   existing  the one of a 3.x install in this namespace. It stays exactly as it is.
#   external  your own (KEYCLOAK_URL). The installer has no administrator access to it, so it never changes it.
# For existing and external the installer only looks (keycloak_check): it signs in as the Hub's own client,
# hub-client, and lists what the Hub and the apps miss, with the exact setting to change. That needs no Keycloak
# administrator password and writes nothing.
#
# keycloak_sync works with kcadm inside the Keycloak pod (it logs in with the pod's own bootstrap-admin env; no
# admin password leaves the pod):
#   - user profile: unmanagedAttributePolicy=ENABLED, or the ol-tenantId / ol-company / ol-fullname user
#     attributes (copied into every token by the hub-spa mappers) are silently dropped (the realm template sets
#     it too; this repairs realms imported elsewhere)
#   - hub-spa redirect URIs + web origins: the Hub route, every app Route, EXTRA_REDIRECT_URIS (kept: existing ones)
#   - hub-client: the kc-admin-api client scope (Keycloak 26.8 refuses its Admin API calls without it)
#   - the built-in admin: user "ol-hub" with the fixed id 9a780e8b... (seeded as admin by the Hub and
#     OL-Integration), linked to the tenant (ol-tenantId), password from secret ol-hub-admin-user

# -> KC_MODE, KC_MANAGED (may this installer change the realm), and the addresses the charts use:
#    KC_ORIGIN / KC_INTERNAL_ORIGIN  what browsers / pods call, without /auth (the Hub adds /auth itself)
derive_keycloak() {
  if [[ -n "$KEYCLOAK_URL" ]]; then
    KC_MODE=external
    KEYCLOAK_URL=${KEYCLOAK_URL%/}; KEYCLOAK_INTERNAL_URL=${KEYCLOAK_INTERNAL_URL%/}
    keycloak_url_ok "$KEYCLOAK_URL" || die "KEYCLOAK_URL: $KC_URL_ERR"
    [[ -z "$KEYCLOAK_INTERNAL_URL" ]] || keycloak_url_ok "$KEYCLOAK_INTERNAL_URL" || die "KEYCLOAK_INTERNAL_URL: $KC_URL_ERR"
    KC_ORIGIN=${KEYCLOAK_URL%/auth}
    KC_INTERNAL_ORIGIN=${KEYCLOAK_INTERNAL_URL:-$KEYCLOAK_URL}; KC_INTERNAL_ORIGIN=${KC_INTERNAL_ORIGIN%/auth}
    KEYCLOAK_HOST=${KC_ORIGIN#https://}
  else
    KC_MODE=bundled
    [[ "$LEGACY" != no && "$LEGACY_KEYCLOAK" == true ]] && KC_MODE=existing
    KC_ORIGIN="https://$KEYCLOAK_HOST"
    KC_INTERNAL_ORIGIN="https://hub-enterprise-keycloak"
  fi
  KC_PUBLIC="$KC_ORIGIN/auth"
  case "$KEYCLOAK_MANAGE:$KC_MODE" in
    true:external) die "KEYCLOAK_MANAGE=true is not possible with KEYCLOAK_URL: the installer has no administrator access to your Keycloak" ;;
    true:*|auto:bundled) KC_MANAGED=true ;;
    *) KC_MANAGED=false ;;
  esac
}

keycloak_url_ok() {   # keycloak_url_ok <url> -> 0, or 1 with KC_URL_ERR
  KC_URL_ERR=""
  if [[ ! "$1" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/.*)?$ ]]; then
    KC_URL_ERR="'$1' is not an https address (example: https://sso.example.com/auth)"
  elif [[ ! "$1" =~ ^https://[^/]+/auth$ ]]; then
    KC_URL_ERR="'$1' must be https://<host>/auth. OL-Hub always calls Keycloak under /auth, so Keycloak has to answer there: start it with KC_HTTP_RELATIVE_PATH=/auth, or let its proxy publish it under /auth"
  fi
  [[ -z "$KC_URL_ERR" ]]
}

# Pod-side prelude: log in with a fresh, per-call config (a cached session expires and kcadm then fails with
# "Session has expired"), then $K <subcommand> ... runs kcadm with it; the config is removed on exit.
# (kcadm only accepts --config after the subcommand.) KEYCLOAK_ADMIN*: the names a 3.x Keycloak pod has.
KC_PRELUDE='
  C=$(mktemp /tmp/kcadm.XXXXXX); trap "rm -f $C" EXIT
  kc() { /opt/keycloak/bin/kcadm.sh "$@" --config "$C" 2> >(sed "/^\$/d" >&2); }   # kcadm writes empty lines to stderr
  /opt/keycloak/bin/kcadm.sh config credentials --config "$C" --server http://localhost:8080/auth \
    --realm master --user "${KC_BOOTSTRAP_ADMIN_USERNAME:-$KEYCLOAK_ADMIN}" --password "${KC_BOOTSTRAP_ADMIN_PASSWORD:-$KEYCLOAK_ADMIN_PASSWORD}" >/dev/null 2>&1 \
    || { echo "kcadm login failed (the Keycloak administrator password was changed after the installation?)" >&2; exit 1; }
  K=kc
'
kc_exec() {   # kc_exec '$K get ...' ; stdin is passed through
  [[ -n "${KC_POD:-}" ]] || KC_POD=$(running_pod hub-enterprise-keycloak)
  [[ -n "$KC_POD" ]] || die "Keycloak is not running: $(pod_problem hub-enterprise-keycloak)"
  oc -n "$NAMESPACE" exec -i "$KC_POD" -- bash -c "$KC_PRELUDE$1"
}

# Your own Keycloak (KEYCLOAK_URL) is somewhere else, and secrets go there over the network: its certificate is always
# checked. The one in the namespace has the certificate of this cluster's own address.
kc_https() {   # kc_https <curl args...>
  if [[ "$KC_MODE" != external ]]; then curl -sk "$@"
  elif [[ -n "$KEYCLOAK_CA" ]]; then curl -s --cacert "$KEYCLOAK_CA" "$@"
  else curl -s "$@"; fi
}
kc_untrusted() {   # -> 0: this computer does not trust the certificate of KEYCLOAK_URL (KC_TLS_ERR says why)
  local rc=0; KC_TLS_ERR=""
  [[ "$KC_MODE" == external ]] || return 1
  if [[ -n "$KEYCLOAK_CA" ]] && ! ca_file_ok "$KEYCLOAK_CA"; then KC_TLS_ERR="KEYCLOAK_CA: $CA_ERR"; return 0; fi
  KC_TLS_ERR=$(kc_https -S --max-time 30 -o /dev/null "$KC_PUBLIC/realms/ol-hub" 2>&1) || rc=$?
  KC_TLS_ERR=$(sed -n '1s/^curl: *//p' <<<"$KC_TLS_ERR")
  [[ $rc == 51 || $rc == 60 || $rc == 77 ]]
}
realm_answers() { [[ "$(kc_https --max-time 15 -o /dev/null -w '%{http_code}' "$KC_PUBLIC/realms/ol-hub" 2>/dev/null)" == 200 ]]; }
wait_realm() {
  local i
  for i in $(seq 1 60); do realm_answers && return 0; sleep 5; done
  die "realm ol-hub does not answer at $KC_PUBLIC/realms/ol-hub (this computer must reach that address over HTTPS)"
}

required_redirects() {
  local uris=("https://${HUB_HOST}/*") a
  for a in "${SELECTED_APPS[@]}"; do [[ -n "${APP_HOST[$a]:-}" ]] && uris+=("https://${APP_HOST[$a]}/*"); done
  for a in $EXTRA_REDIRECT_URIS; do uris+=("$a"); done
  printf '%s\n' "${uris[@]}"
}

# ---- look only -----------------------------------------------------------------------------------------------
hub_client_secret() {   # given for this run; before an upgrade the one of the 3.x Hub, unless another was given; else the one 4.x has
  local s=$KEYCLOAK_CLIENT_SECRET k=KEYCLOAK_MANAGEMENT_CLIENT_SECRET
  if [[ -z "$s" && "$LEGACY" == pending && "$(secret_note ol-hub-secrets "$SECRET_GIVEN" 2>/dev/null)" != "$k" ]]; then s=$(legacy_value $k); fi
  [[ -n "$s" ]] || s=$(secret_value ol-hub-secrets $k)
  printf '%s' "$s"
}
hub_client_token() {   # -> stdout: hub-client's own token; empty when Keycloak refuses the secret
  hub_client_secret \
    | kc_https --max-time 30 -d grant_type=client_credentials -d client_id=hub-client --data-urlencode client_secret@- \
        "$KC_PUBLIC/realms/ol-hub/protocol/openid-connect/token" 2>/dev/null | jq -r '.access_token // empty' 2>/dev/null || true
}
kc_api() {   # kc_api <path under /admin/realms/ol-hub/> <answer file> -> HTTP code (token in $KC_TOK)
  printf 'Authorization: Bearer %s' "$KC_TOK" \
    | kc_https --max-time 30 -H @- -o "$2" -w '%{http_code}' "$KC_PUBLIC/admin/realms/ol-hub/$1" 2>/dev/null || true
}
# Does hub-spa accept this address? Asks for the login page as a browser does.
redirect_accepted() {   # redirect_accepted <uri> -> 0 yes
  local code
  code=$(kc_https --max-time 30 -o /dev/null -w '%{http_code}' -G "$KC_PUBLIC/realms/ol-hub/protocol/openid-connect/auth" \
    -d client_id=hub-spa -d response_type=code -d scope=openid -d code_challenge_method=S256 \
    -d code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM --data-urlencode "redirect_uri=$1" 2>/dev/null)
  [[ "$code" =~ ^[23] ]]
}

KC_MISSING=()   # what the realm lacks, "<what>|<how to fix>"
kc_missing() { KC_MISSING+=("$1|$2"); warn "missing: $1"; info "     fix: $2"; }
# Keycloak did not let us look: neither there nor missing
kc_unchecked() {   # kc_unchecked <HTTP code> <what> <where to look>
  KC_UNCHECKED=$((KC_UNCHECKED + 1)); warn "could not check ($([[ "$1" == 200 ]] && echo "Keycloak does not show it to hub-client" || echo "HTTP $1")): $2"; info "     look there yourself: $3"
}

# The realm as the Hub and the apps need it. Writes nothing. 1 = the Hub cannot work with it at all.
keycloak_check() {
  local tmp code uri n=0
  KC_MISSING=(); KC_UNCHECKED=0
  if kc_untrusted; then
    kc_missing "this computer does not trust the certificate of $KC_PUBLIC, so no secret is sent there: $KC_TLS_ERR" \
      "KEYCLOAK_CA in $(basename "$CONF_FILE"): a file with the CA certificate (PEM) that signed your Keycloak's certificate. That certificate must name this host and be in date"
    return 1
  fi
  if ! realm_answers; then
    if [[ "$LEGACY" == no ]]; then kc_missing "realm ol-hub does not answer at $KC_PUBLIC/realms/ol-hub" "import the realm file: ./install.sh keycloak-realm writes it"
    else       # the realm is there since 3.x: a second import would be wrong
      kc_missing "realm ol-hub does not answer at $KC_PUBLIC/realms/ol-hub" "3.x uses this realm, so do not import a new one. Look whether that Keycloak runs, and whether this computer can open the address"
    fi
    return 1
  fi
  ok "realm ol-hub answers at $KC_PUBLIC"
  KC_TOK=$(hub_client_token)
  if [[ -z "$KC_TOK" ]]; then
    kc_missing "client hub-client cannot sign in with the secret OL-Hub has" \
      "Clients > hub-client: Client authentication and Service accounts on; copy its secret (Credentials), give it with:  read -rs KEYCLOAK_CLIENT_SECRET; export KEYCLOAK_CLIENT_SECRET   and run this again"
    return 1
  fi
  ok "client hub-client: secret accepted"
  tmp=$(mktemp -d)
  code=$(kc_api "users?max=1" "$tmp/users")
  case $code in
    200) ok "client hub-client: may read users" ;;
    401) kc_missing "Keycloak refuses OL-Hub's administration calls (401): Team page, add user and change password fail" \
           "Clients > hub-client > Client scopes > Add client scope: kc-admin-api, as Default" ;;
    *)   kc_missing "client hub-client may not manage users (HTTP $code)" \
           "Clients > hub-client > Service accounts roles > Assign role: realm-management manage-users, view-users, query-users, view-realm" ;;
  esac
  while IFS= read -r uri; do
    if redirect_accepted "${uri%\*}"; then n=$((n + 1))
    else kc_missing "client hub-spa does not accept $uri: sign-in there ends with \"Invalid parameter: redirect_uri\"" \
           "Clients > hub-spa > Settings > Valid redirect URIs: add $uri"; fi
  done < <(required_redirects)
  (( n == 0 )) || ok "client hub-spa: $n address(es) accepted for sign-in"
  if [[ "$code" == 200 ]]; then
    code=$(kc_api users/profile "$tmp/profile")
    if [[ "$code" != 200 ]]; then
      kc_unchecked "$code" "whether the realm keeps the user attributes ol-tenantId, ol-company and ol-fullname" \
        "Realm settings > General > Unmanaged attributes: Enabled"
    elif ! jq -e '.unmanagedAttributePolicy == "ENABLED" or any(.attributes[]?; .name == "ol-tenantId")' "$tmp/profile" >/dev/null 2>&1; then
      kc_missing "the realm drops the user attributes ol-tenantId, ol-company and ol-fullname" \
        "Realm settings > General > Unmanaged attributes: Enabled"
    fi
    code=$(kc_api "clients?clientId=hub-spa" "$tmp/spa")
    if [[ "$code" != 200 ]] || ! jq -e 'length > 0' "$tmp/spa" >/dev/null 2>&1; then     # 200 without it: hub-client may not see it
      kc_unchecked "$code" "whether client hub-spa puts the tenant into the token" \
        "Clients > hub-spa > Client scopes > hub-spa-dedicated: a User Attribute mapper for ol-tenantId"
    elif ! jq -e 'any(.[0].protocolMappers[]?; .config["user.attribute"] == "ol-tenantId")' "$tmp/spa" >/dev/null 2>&1; then
      kc_missing "client hub-spa does not put the tenant into the token" \
        "Clients > hub-spa > Client scopes > hub-spa-dedicated: add User Attribute mappers as in the realm file (./install.sh keycloak-realm)"
    fi
    code=$(kc_api "users/$HUB_ADMIN_ID" "$tmp/admin")
    case $code in
      200) if [[ -n "$(jq -r '.attributes["ol-tenantId"][0] // empty' "$tmp/admin")" ]]; then ok "administrator '$(jq -r .username "$tmp/admin")' is there and linked to a tenant"
           else kc_missing "administrator '$(jq -r .username "$tmp/admin")' has no tenant" "Users > $(jq -r .username "$tmp/admin") > Attributes: ol-tenantId = $(tenant_id_target)"; fi ;;
      404) kc_missing "the built-in administrator (user id $HUB_ADMIN_ID) is not in the realm" \
             "Realm settings > Action > Partial import: the realm file of ./install.sh keycloak-realm, only its user $HUB_ADMIN_USER" ;;
      *)   kc_unchecked "$code" "whether the built-in administrator is linked to a tenant" "Users > $HUB_ADMIN_USER > Attributes: ol-tenantId" ;;
    esac
  fi
  rm -rf "$tmp"; KC_TOK=""
  if (( ${#KC_MISSING[@]} + KC_UNCHECKED == 0 )); then ok "Keycloak has everything OL-Hub needs"
  elif (( ${#KC_MISSING[@]} == 0 )); then info "Nothing is missing in what could be checked. $KC_UNCHECKED setting(s) could not be checked, see above"
  else info "Nothing was changed in Keycloak. ${#KC_MISSING[@]} setting(s) to look at, see above; check again: ./install.sh check-keycloak"; fi
  return 0
}

# The realm to import into your own Keycloak: the template with this installation's addresses, client secret and
# administrator filled in. It holds secrets: readable by you only, and in generated/ (never committed).
REALM_FILE_NAME=realm-ol-hub.json
write_realm_file() {
  local f="$GEN/$REALM_FILE_NAME" tmp; tmp=$(mktemp -d); chmod 700 "$tmp"
  mkdir -p "$GEN"
  ensure_secret ol-hub-admin-user username="$HUB_ADMIN_USER" password=@alnum:20 >/dev/null
  secret_value ol-hub-secrets KEYCLOAK_MANAGEMENT_CLIENT_SECRET > "$tmp/client"
  secret_value ol-hub-admin-user password > "$tmp/admin"
  [[ -s "$tmp/client" && -s "$tmp/admin" ]] || { rm -rf "$tmp"; die "secret ol-hub-secrets or ol-hub-admin-user is not there yet - run ./install.sh first"; }
  required_redirects > "$tmp/uris"
  # the OpenLegacy login theme is only in the OpenLegacy Keycloak image: without it here, Keycloak uses its own
  ( umask 077; jq --rawfile secret "$tmp/client" --rawfile pw "$tmp/admin" --rawfile uris "$tmp/uris" \
    --arg id "$HUB_ADMIN_ID" --arg u "$HUB_ADMIN_USER" --arg e "$HUB_ADMIN_EMAIL" --arg t "$(tenant_id_target)" --arg o "$TENANT_ORGANIZATION" '
      del(.loginTheme, .accountTheme, .adminTheme, .emailTheme)
      | .clients |= map(del(.attributes.login_theme)
          | if .clientId == "hub-client" then .secret = $secret
            elif .clientId == "hub-spa" then .redirectUris = ($uris | split("\n") | map(select(length > 0)))
            else . end)
      | .users = ((.users // []) + [{id:$id, username:$u, email:(if $e == "" then null else $e end), enabled:true, emailVerified:true,
          firstName:"ol", lastName:"hub", attributes:{"ol-tenantId":[$t],"ol-company":[$o],"ol-fullname":["ol-hub"]},
          credentials:[{type:"password", value:$pw, temporary:false}],
          realmRoles:["uma_authorization","offline_access"], clientRoles:{account:["manage-account","view-profile"]}}])' \
    "$ROOT/charts/ol-keycloak/files/realm-ol-hub.json" > "$f.tmp" ) || { rm -rf "$tmp"; die "could not write $f"; }
  mv "$f.tmp" "$f"; chmod 600 "$f"; rm -rf "$tmp"
  ok "realm file: ${f#"$ROOT"/}"
}

realm_import_help() {
  cat <<TXT

     In your Keycloak ($KEYCLOAK_URL/admin), as an administrator:
       1. Realm drop-down > Create realm.
       2. Resource file: generated/$REALM_FILE_NAME  (it brings the clients, roles and the user $HUB_ADMIN_USER).
       3. Create.
     The file holds passwords: delete it when the import is done.

TXT
}

# Step "Keycloak" with your own Keycloak: it must be ready before the Hub starts
keycloak_external() {
  info "your own Keycloak: $KEYCLOAK_URL (nothing is installed or changed there)"
  cluster_reaches "${KC_INTERNAL_ORIGIN#https://}" || die "pods in $NAMESPACE cannot open $KC_INTERNAL_ORIGIN. Open the firewall / DNS from the cluster, or set KEYCLOAK_INTERNAL_URL to an address the pods can reach"
  if [[ "$LEGACY" != no ]]; then      # it served 3.x: no realm to import, whatever is wrong here
    keycloak_check || die "4.x cannot use your Keycloak yet (see above). Fix it and run ./install.sh again$([[ "$LEGACY" != pending ]] || echo '; the old OL-Hub was not touched')"
    if [[ "$LEGACY" == pending ]] && (( ${#KC_MISSING[@]} )) && interactive; then
      yes_no "     Your Keycloak misses ${#KC_MISSING[@]} setting(s), see above. You can add them later. Go on with the upgrade?" n ||
        { info "Stopped; the old OL-Hub was not touched. Run ./install.sh again when the settings are there."; exit 0; }
    fi
    return 0
  fi
  while ! keycloak_check; do
    write_realm_file
    realm_import_help
    interactive || die "your Keycloak is not ready (see above). Fix it and run ./install.sh again: it continues here"
    yes_no "     Done? Check again" y || { info "Stopped before OL-Hub was installed. Run ./install.sh again when Keycloak is ready."; exit 0; }
  done
}

# After the Hub is up: change the realm (managed), or look and report (not managed)
keycloak_apply() {
  if [[ "$KC_MANAGED" == true ]]; then
    spin "configuring the sign-in (Keycloak)" keycloak_sync || exit 1
    return 0
  fi
  info "checking the sign-in settings in Keycloak (nothing is changed there)"
  keycloak_check || true
  [[ "$LEGACY" != no ]] || admin_role_rows     # an upgrade keeps the roles as they are
}

# ./install.sh check-keycloak. Works on 3.x too, so that everything can be ready before the upgrade.
do_check_keycloak() {
  local before=false; [[ "$LEGACY" != pending ]] || before=true
  section "Keycloak check (nothing is changed)"
  if [[ "$before" == true ]]; then info "OL-Hub 3.x runs here. This is what 4.x needs, with these apps: $(app_names "${SELECTED_APPS[*]}")"; fi
  keycloak_check || exit 1
  (( ${#KC_MISSING[@]} )) || return 0
  if [[ "$KC_MODE" == external ]]; then
    info "Add the ${#KC_MISSING[@]} setting(s) above in your Keycloak$([[ "$before" == false ]] || echo " before the upgrade"), then run this check again."
  elif [[ "$before" == true ]]; then info "This Keycloak came with 3.x: nothing to do now. After the upgrade, ./install.sh sync-keycloak adds what is missing, after your yes."
  else info "./install.sh sync-keycloak adds what is missing."; fi
}

# ./install.sh sync-keycloak. An existing realm of a 3.x install is changed only after a clear yes.
do_sync_keycloak() {
  if [[ "$KC_MODE" == external ]]; then
    section "Keycloak check (nothing is changed)"
    keycloak_check || die "OL-Hub cannot work with this Keycloak yet"
    return 0
  fi
  if [[ "$KC_MANAGED" != true ]]; then
    section "Keycloak check"
    keycloak_check || true
    (( ${#KC_MISSING[@]} )) || return 0
    warn "This Keycloak comes from your 3.x install. The installer leaves it alone unless you say otherwise."
    interactive || die "nothing was changed. To let the installer add the missing settings: KEYCLOAK_MANAGE=true ./install.sh sync-keycloak"
    yes_no "Add the missing settings to realm ol-hub now? Existing settings stay" n || { info "Nothing was changed in Keycloak"; return 0; }
  fi
  keycloak_sync
}

keycloak_sync() {
  wait_realm
  KC_POD=$(running_pod hub-enterprise-keycloak)
  local tmp; tmp=$(mktemp -d); chmod 700 "$tmp"

  # 1. user profile
  # || die everywhere: this function runs where "set -e" does not work (spin ... || exit)
  kc_exec '$K get users/profile -r ol-hub' > "$tmp/profile.json" || die "could not read the user profile of realm ol-hub"
  if [[ "$(jq -r '.unmanagedAttributePolicy // ""' "$tmp/profile.json")" != ENABLED ]]; then
    jq '.unmanagedAttributePolicy="ENABLED"' "$tmp/profile.json" | kc_exec '$K update users/profile -r ol-hub -f -' >/dev/null \
      || die "could not change the user profile of realm ol-hub (unmanaged attributes), without which users lose their tenant"
    ok "user profile: unmanaged attributes enabled"
  fi

  # 2. hub-spa redirect URIs / web origins (union - URIs added by hand are kept)
  kc_exec '$K get clients -r ol-hub -q clientId=hub-spa' > "$tmp/clients.json" || die "could not read client hub-spa of realm ol-hub"
  local cid; cid=$(jq -r '.[0].id // empty' "$tmp/clients.json")
  [[ -n "$cid" ]] || die "client hub-spa not found in realm ol-hub"
  required_redirects > "$tmp/req.txt"
  jq --rawfile req "$tmp/req.txt" '.[0]
      | .redirectUris = ((.redirectUris // []) + ($req|split("\n")|map(select(length>0))) | map(select(test("__|\\$\\{")|not)) | unique)
      | .webOrigins = ((.webOrigins // []) + ["+"] | unique)' "$tmp/clients.json" > "$tmp/hub-spa.json" || die "could not prepare client hub-spa"
  kc_exec "\$K update clients/$cid -r ol-hub -f -" < "$tmp/hub-spa.json" >/dev/null \
      || die "could not add the sign-in addresses to client hub-spa, without which nobody can sign in at them"
  ok "hub-spa accepts sign-in from $(jq -r '.redirectUris|length' "$tmp/hub-spa.json") address(es)"

  # 2b. hub-client: the scope the Admin REST API requires
  hub_client_admin_api_scope

  # 3. the built-in admin: realm user "ol-hub" with the fixed id HUB_ADMIN_ID, which the Hub
  #    (auth.tenant_user_role) and OL-Integration (data_<tenant>.user_role) seed as admin of the default tenant.
  #    Created by partial import - the only admin API that keeps a given id. Password: secret ol-hub-admin-user.
  local pw
  if [[ -z "${TENANT_PREF:-}" ]]; then TENANT_PREF=${CONF_TENANT_ID:-$DEFAULT_TENANT_ID}; fi
  psql_c "SELECT 1;" >/dev/null || die "cannot read the database, so the tenant of user '$HUB_ADMIN_USER' is not known"
  read_tenant
  local attrs='{}'
  if [[ -n "$TENANT_ID" ]]; then
    attrs=$(jq -n --arg t "$TENANT_ID" --arg o "${TENANT_ORG:-OpenLegacy}" \
      '{"ol-tenantId":[$t],"ol-company":[$o],"ol-fullname":["ol-hub"]}')
  else
    warn "No ACTIVE tenant (MASTER_LICENSE_FILE + ./install.sh create-tenant) - user '$HUB_ADMIN_USER' is not linked yet"
  fi
  if ! kc_exec "\$K get users/$HUB_ADMIN_ID -r ol-hub" > "$tmp/u.json" 2>/dev/null; then
    jq -n --arg id "$HUB_ADMIN_ID" --arg u "$HUB_ADMIN_USER" --arg e "$HUB_ADMIN_EMAIL" --argjson a "$attrs" '{ifResourceExists:"SKIP", users:[{
        id:$id, username:$u, email:(if $e == "" then null else $e end), enabled:true, emailVerified:true, firstName:"ol", lastName:"hub", attributes:$a,
        realmRoles:["uma_authorization","offline_access"], clientRoles:{account:["manage-account","view-profile"]}}]}' \
      | kc_exec '$K create partialImport -r ol-hub -f -' >/dev/null
    kc_exec "\$K get users/$HUB_ADMIN_ID -r ol-hub" > "$tmp/u.json" 2>/dev/null \
      || die "could not create user '$HUB_ADMIN_USER' with id $HUB_ADMIN_ID (another user named '$HUB_ADMIN_USER'? delete it in the Keycloak console)"
    ensure_secret ol-hub-admin-user username="$HUB_ADMIN_USER" password=@alnum:20 >/dev/null
    pw=$(secret_value ol-hub-admin-user password); [[ -n "$pw" ]] || die "user '$HUB_ADMIN_USER' was created, but secret ol-hub-admin-user has no password: ./install.sh reset-password"
    printf '%s\n' "$pw" | kc_exec "read -r PW; \$K set-password -r ol-hub --userid $HUB_ADMIN_ID --new-password \"\$PW\"" >/dev/null \
      || die "user '$HUB_ADMIN_USER' was created, but its password could not be set: ./install.sh reset-password"
    ok "user '$HUB_ADMIN_USER'${HUB_ADMIN_EMAIL:+ <$HUB_ADMIN_EMAIL>} ($HUB_ADMIN_ID) created${TENANT_ID:+, tenant $TENANT_ID}"
  else
    # a realm taken over from 3.x keeps the e-mail its admin has
    local email=$HUB_ADMIN_EMAIL; [[ "$KC_MODE" == bundled ]] || email=""
    jq --argjson a "$attrs" --arg e "$email" '.attributes = ((.attributes // {}) + $a)
        | if $e != "" then .email = $e | .emailVerified = true else . end' "$tmp/u.json" \
      | kc_exec "\$K update users/$HUB_ADMIN_ID -r ol-hub -f -" >/dev/null \
      || die "could not update user '$HUB_ADMIN_USER' (is '$HUB_ADMIN_EMAIL' already the email of another realm user?)"
    ok "user '$HUB_ADMIN_USER'${email:+ <$email>}${TENANT_ID:+ linked to tenant $TENANT_ID}"
  fi
  rm -rf "$tmp"
  admin_role_rows
}

# The admin role rows (normally seeded already for the default tenant; added for any other TENANT_ID).
# Without them every backoffice / licence call answers 503 "Could not resolve the tenant role".
admin_role_rows() {
  if [[ -z "${TENANT_PREF:-}" ]]; then TENANT_PREF=${CONF_TENANT_ID:-$DEFAULT_TENANT_ID}; fi
  read_tenant
  [[ -n "$TENANT_ID" ]] || return 0
  local ds="data_${TENANT_ID//-/_}"
  psql_c "INSERT INTO auth.tenant_user_role (tenant_id, user_id, role) VALUES ('$TENANT_ID', '$HUB_ADMIN_ID', 'admin') ON CONFLICT (tenant_id, user_id) DO NOTHING;
DO \$\$ BEGIN
  IF to_regclass('$ds.user_role') IS NOT NULL THEN
    INSERT INTO $ds.user_role (user_id, role) SELECT '$HUB_ADMIN_ID', 'admin'
    WHERE NOT EXISTS (SELECT 1 FROM $ds.user_role WHERE user_id = '$HUB_ADMIN_ID');
  END IF;
END \$\$;" >/dev/null || die "could not write the admin role of user '$HUB_ADMIN_USER'"
  # OL-Integration seeds the default tenant itself when it first starts
  if [[ "$TENANT_ID" != "$DEFAULT_TENANT_ID" ]] && ! psql_c "SELECT to_regclass('$ds.user_role') IS NOT NULL;" | grep -q t; then
    warn "OL-Integration has no schema $ds - roles for tenant $TENANT_ID come only from OL-Hub (OL-Integration seeds the default tenant only)"
  fi
  ok "user '$HUB_ADMIN_USER' is admin of tenant $TENANT_ID"
}

# Keycloak 26.8 gates the Admin REST API behind the kc-admin-api client scope, which carries the admin-URL
# audience the API demands. Keycloak gives it to its own admin clients when a realm is created; an imported
# client never gets it, and without it every user and role read the Hub makes (password change, user lookups)
# answers 401 while the token itself looks valid. The realm file declares it for new installs; this adds it
# to realms imported before. (Ported from ol-hub ops/openshift-installer, HUB-139.)
hub_client_admin_api_scope() {
  local hcid sid out
  hcid=$(kc_exec '$K get clients -r ol-hub -q clientId=hub-client --fields id' | jq -r '.[0].id // empty') || die "could not read client hub-client of realm ol-hub"
  [[ -n "$hcid" ]] || die "client hub-client not found in realm ol-hub"
  out=$(kc_exec '$K get client-scopes -r ol-hub --fields id,name') \
    || die "could not list the client scopes of realm ol-hub"
  sid=$(jq -r '.[] | select(.name=="kc-admin-api") | .id' <<<"$out" | head -1)
  if [[ -z "$sid" ]]; then
    info "hub-client: this Keycloak has no kc-admin-api scope, so none is needed"
    return
  fi
  if kc_exec "\$K get clients/$hcid/default-client-scopes -r ol-hub" | jq -e 'any(.[]; .name=="kc-admin-api")' >/dev/null; then
    info "hub-client: already carries the kc-admin-api scope"
    return
  fi
  [[ "$sid" =~ ^[0-9a-fA-F-]{36}$ ]] || die "unexpected client scope id for kc-admin-api"
  kc_exec "\$K update clients/$hcid/default-client-scopes/$sid -r ol-hub" >/dev/null \
    || die "could not give hub-client the kc-admin-api scope, without which every Keycloak admin call OL-Hub makes answers 401"
  ok "hub-client: kc-admin-api scope assigned"
}
