#!/usr/bin/env bash
# Secrets: generated once, never overwritten (rotating an encryption key in place makes stored data
# unreadable). A re-run only adds keys that are missing. Values never reach stdout or a command line.

gen_hex()    { openssl rand -hex "$1" | tr -d '\n'; }                                  # 2*N hex chars
gen_alnum()  { openssl rand -base64 96 | tr -dc 'A-Za-z0-9' | head -c "$1"; }
gen_b64url() { openssl rand -base64 "$1" | tr '+/' '-_' | tr -d '\n'; }            # base64url, padded
# Hub API-key signing key, in the format the Hub reads: "{base64}" + base64(PKCS#8 PEM, RSA 2048)
gen_pk_sign() { printf '{base64}%s' "$(openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 2>/dev/null | base64 | tr -d '\n')"; }

# ensure_secret NAME KEY=generator-or-literal ...
#   KEY=@hex:32 | @alnum:24 | @b64url:32 | @pksign  -> generated
#   KEY=value                                       -> literal (used only when the key is missing)
SECRETS_CREATED=""
ensure_secret() {
  local name=$1; shift
  local tmp; tmp=$(mktemp -d); chmod 700 "$tmp"
  local existing="" spec key val added=0
  if oc -n "$NAMESPACE" get secret "$name" >/dev/null 2>&1; then
    existing=$(oc -n "$NAMESPACE" get secret "$name" -o json | jq -r '.data // {} | keys[]')
  fi
  local patch='{}'
  for spec in "$@"; do
    key=${spec%%=*}; val=${spec#*=}
    grep -qx -- "$key" <<<"$existing" && continue
    case "$val" in
      @hex:*)   gen_hex "${val#@hex:}"     > "$tmp/v" ;;
      @alnum:*) gen_alnum "${val#@alnum:}" > "$tmp/v" ;;
      @b64url:*) gen_b64url "${val#@b64url:}" > "$tmp/v" ;;
      @pksign)  gen_pk_sign                > "$tmp/v" ;;
      *)        printf '%s' "$val"         > "$tmp/v" ;;
    esac
    patch=$(jq --arg k "$key" --rawfile v "$tmp/v" '. + {($k): ($v|@base64)}' <<<"$patch")
    added=$((added + 1))
  done
  if [[ -z "$existing" ]] && ! oc -n "$NAMESPACE" get secret "$name" >/dev/null 2>&1; then
    jq -n --arg n "$name" --argjson d "$patch" \
      '{apiVersion:"v1",kind:"Secret",type:"Opaque",metadata:{name:$n,labels:{"app.kubernetes.io/part-of":"ol-hub"}},data:$d}' \
      > "$tmp/s.json"
    oc -n "$NAMESPACE" create -f "$tmp/s.json" >/dev/null
    ok "secret/$name created"; SECRETS_CREATED+=" $name "
  elif (( added > 0 )); then
    jq -n --argjson d "$patch" '{data:$d}' > "$tmp/p.json"
    oc -n "$NAMESPACE" patch secret "$name" --type=merge --patch-file "$tmp/p.json" >/dev/null
    [[ "$SECRETS_CREATED" == *" $name "* ]] || ok "secret/$name: added $added missing key(s)"
  else
    SECRETS_KEPT=$((${SECRETS_KEPT:-0} + 1))
  fi
  rm -rf "$tmp"
}

# Nothing when the secret or the key is not there; a secret that cannot be read is an error (kubectl says why), never an empty value
secret_value() {
  local v
  if snapped; then jq -r --arg n "$1" --arg k "$2" '.[$n].data[$k] // empty' <<<"$SNAP_SECRETS" | base64 -d 2>/dev/null || true
  else
    v=$(oc -n "$NAMESPACE" get secret "$1" --ignore-not-found -o jsonpath="{.data.$2}") || return 1
    base64 -d <<<"$v" 2>/dev/null || true
  fi
}

# secret_add_missing <name> <file with a JSON object key -> base64 value>: adds the keys that are not there yet
secret_add_missing() {
  local tmp; tmp=$(mktemp -d); chmod 700 "$tmp"
  if oc -n "$NAMESPACE" get secret "$1" -o json > "$tmp/now.json" 2>/dev/null; then
    jq -n --slurpfile n "$tmp/now.json" --slurpfile d "$2" '{data:($d[0] | with_entries(select(.key as $k | ($n[0].data // {}) | has($k) | not)))}' > "$tmp/p.json"
    [[ "$(jq '.data | length' "$tmp/p.json")" == 0 ]] || oc -n "$NAMESPACE" patch secret "$1" --type=merge --patch-file "$tmp/p.json" >/dev/null
  else
    jq --arg n "$1" '{apiVersion:"v1",kind:"Secret",type:"Opaque",metadata:{name:$n,labels:{"app.kubernetes.io/part-of":"ol-hub"}},data:.}' "$2" > "$tmp/s.json"
    oc -n "$NAMESPACE" create -f "$tmp/s.json" >/dev/null
  fi
  rm -rf "$tmp"
}

# secret_set <name> <key> < value : replaces one value. Only for values that are settings (never encryption keys).
secret_set() {
  local tmp; tmp=$(mktemp -d); chmod 700 "$tmp"
  cat > "$tmp/v"
  jq -n --arg k "$2" --rawfile v "$tmp/v" '{data:{($k):($v|@base64)}}' > "$tmp/p.json"
  oc -n "$NAMESPACE" patch secret "$1" --type=merge --patch-file "$tmp/p.json" >/dev/null
  rm -rf "$tmp"
}

# DataIQ decodes its key as base64url (ol-common AesEncryption). Earlier installs stored plain base64, and a
# key holding '+' or '/' failed every encrypt and decrypt ("Password encryption failed").
# Rewriting those two characters keeps the same 32 key bytes, so nothing already stored is lost.
repair_dataiq_key() {
  local tmp; tmp=$(mktemp -d); chmod 700 "$tmp"
  secret_value dataiq-secrets db-encryption-secret > "$tmp/v"
  if grep -q '[+/]' "$tmp/v"; then
    tr '+/' '-_' < "$tmp/v" > "$tmp/u"
    jq -n --rawfile v "$tmp/u" '{data:{"db-encryption-secret":($v|@base64)}}' > "$tmp/p.json"
    oc -n "$NAMESPACE" patch secret dataiq-secrets --type=merge --patch-file "$tmp/p.json" >/dev/null
    ok "secret/dataiq-secrets: db-encryption-secret rewritten as base64url (same key)"
    local d   # an app not upgraded since the ol- prefix still runs under its old Deployment name
    for d in ol-dataiq "$(app_obj ol-dataiq)"; do
      oc -n "$NAMESPACE" rollout restart "deploy/$d" >/dev/null 2>&1 && { info "restarted deploy/$d"; break; }
    done
  fi
  rm -rf "$tmp"
}

SECRET_GIVEN=openlegacy.com/given-by-user      # annotation: this key was given to the installer (DB_PASSWORD, KEYCLOAK_CLIENT_SECRET)
secret_given() { oc -n "$NAMESPACE" annotate secret "$1" "$SECRET_GIVEN=$2" --overwrite >/dev/null; }

# Every secret the selected install needs
ensure_all_secrets() {
  SECRETS_KEPT=0
  if [[ "$LEGACY" != no ]]; then legacy_carry_secrets; fi
  local dbpw=@alnum:24
  [[ -n "$DB_PASSWORD" ]] && dbpw=$DB_PASSWORD
  # One DB secret for everything: the same OL_DB_* names are read by the Hub and every app (envFrom)
  ensure_secret ol-db OL_DB_TYPE=postgres OL_DB_HOST="$DB_HOST" OL_DB_PORT="$DB_PORT" OL_DB_NAME="$DB_NAME" \
    OL_DB_USER="$DB_USER" OL_DB_PASSWORD="$dbpw"
  [[ -z "$DB_PASSWORD" || "$DB_MODE" != external || "$LEGACY" != pending || "$DB_PASSWORD" == "$(legacy_value OL_DB_PASSWORD)" ]] || secret_given ol-db OL_DB_PASSWORD
  DB_ACCESS_CHANGED=false      # a new password or TLS setting: the running pods read it only at start
  if [[ "$DB_MODE" == external && -n "$DB_PASSWORD" && "$(secret_value ol-db OL_DB_PASSWORD)" != "$DB_PASSWORD" ]]; then
    printf '%s' "$DB_PASSWORD" | secret_set ol-db OL_DB_PASSWORD; DB_ACCESS_CHANGED=true
    ok "secret/ol-db: the new DB_PASSWORD"
    [[ "$LEGACY" != done ]] || legacy_new_db_password
  fi
  if [[ "$(secret_value ol-db OL_DB_FORCE_SSL)" != "$DB_SSL" ]] &&
     [[ "$DB_SSL" != false || -n "$(secret_value ol-db OL_DB_FORCE_SSL)" ]]; then
    printf '%s' "$DB_SSL" | secret_set ol-db OL_DB_FORCE_SSL; DB_ACCESS_CHANGED=true
  fi
  if [[ -n "$DB_SSL_CA_FILE" ]]; then
    oc -n "$NAMESPACE" create configmap "$DB_CA_CONFIGMAP" --from-file=ca.crt="$DB_SSL_CA_FILE" --dry-run=client -o yaml \
      | oc -n "$NAMESPACE" apply -f - >/dev/null 2>&1 || die "could not store the CA certificate of the database (configmap $DB_CA_CONFIGMAP)"
  fi
  # Hub secrets; KEYCLOAK_MANAGEMENT_CLIENT_SECRET is also the realm's hub-client secret
  ensure_secret ol-hub-secrets OL_HUB_ENCRYPT_SECRET=@alnum:32 OL_HUB_PK_API_KEY_SIGN=@pksign \
    OL_INTERNAL_SERVICE_SECRET=@hex:32 "KEYCLOAK_MANAGEMENT_CLIENT_SECRET=${KEYCLOAK_CLIENT_SECRET:-@alnum:32}"
  [[ -z "$KEYCLOAK_CLIENT_SECRET" || "$LEGACY" != pending ]] || secret_given ol-hub-secrets KEYCLOAK_MANAGEMENT_CLIENT_SECRET
  if [[ -n "$KEYCLOAK_CLIENT_SECRET" && "$(secret_value ol-hub-secrets KEYCLOAK_MANAGEMENT_CLIENT_SECRET)" != "$KEYCLOAK_CLIENT_SECRET" ]]; then
    printf '%s' "$KEYCLOAK_CLIENT_SECRET" | secret_set ol-hub-secrets KEYCLOAK_MANAGEMENT_CLIENT_SECRET
    ok "secret/ol-hub-secrets: the new KEYCLOAK_CLIENT_SECRET"
    local d; for d in ol-hub ol-integration; do   # they read it only at start
      oc -n "$NAMESPACE" rollout restart "deploy/$d" >/dev/null 2>&1 && info "restarted deploy/$d"
    done
  fi
  if [[ "$(integration_rbac)" == hub ]]; then ensure_integration_app_key; fi
  # A Keycloak taken over from 3.x has its own administrator and its own password for user ol-hub: no invented ones
  if [[ "$KC_MODE" == bundled ]]; then ensure_secret ol-keycloak-admin username=admin password=@alnum:24; fi
  if [[ "$LEGACY" == no ]]; then
    ensure_secret ol-hub-admin-user username="$HUB_ADMIN_USER" password=@alnum:20
    if [[ "$(secret_value ol-hub-admin-user username)" != "$HUB_ADMIN_USER" ]]; then   # installs made before the fixed admin
      oc -n "$NAMESPACE" patch secret ol-hub-admin-user --type=merge -p "{\"stringData\":{\"username\":\"$HUB_ADMIN_USER\"}}" >/dev/null
    fi
  fi

  local a
  for a in "${SELECTED_APPS[@]}"; do
    case $a in
      ol-code)      ensure_secret ol-code-secrets OL_PASSWORD=@alnum:24 CREDENTIAL_ENCRYPTION_KEY=@hex:32 ;;
      ol-terminal)  ensure_secret ol-terminal-secrets OL_ADMIN=admin OL_PASSWORD=@alnum:24 CREDENTIAL_ENCRYPTION_KEY=@hex:32 ;;
      ol-coreiq)    ensure_secret coreiq-secrets CREDENTIAL_ENCRYPTION_KEY=@hex:32 ADMIN_PASSKEY=@alnum:32 OL_ADMIN=admin OL_PASSWORD=@alnum:24
                    if [[ "$(coreiq_rbac)" == hub ]]; then ensure_coreiq_app_key; fi ;;
      ol-atomiq)    ensure_secret atomiq-secrets ADMIN_PASSKEY=@alnum:32 SETTINGS_ENCRYPTION_KEY=@hex:32 CREDENTIAL_ENCRYPTION_KEY=@hex:32 ;;
      ol-dataiq)    ensure_secret dataiq-secrets db-encryption-secret=@b64url:32; repair_dataiq_key ;;
      ol-dataiq-batch) ensure_secret dataiq-batch-secrets api-key=@hex:24 ;;
      # Shared by both sides, so it exists whichever of the two is deployed first
      ol-spec|ol-agent-runtime) ensure_secret ol-agent-runtime-secrets AGENT_RUNTIME_TOKEN=@hex:32 ;;
    esac
  done
  (( SECRETS_KEPT == 0 )) || info "$SECRETS_KEPT secret(s) from before kept as they are"
}

# ./install.sh set-secret <app> KEY=VALUE  - set one key of <app>-secrets and restart the app
set_app_secret() {
  local app; app=$(canonical_app "$1"); local kv=$2 key=${2%%=*} val=${2#*=}
  in_list "$app" "${APP_ORDER[@]}" || die "Unknown app '$app'"
  local name; name="$(app_obj "$app")-secrets"; local tmp; tmp=$(mktemp -d); chmod 700 "$tmp"
  printf '%s' "$val" > "$tmp/v"
  jq -n --arg k "$key" --rawfile v "$tmp/v" '{data:{($k):($v|@base64)}}' > "$tmp/p.json"
  if oc -n "$NAMESPACE" get secret "$name" >/dev/null 2>&1; then
    oc -n "$NAMESPACE" patch secret "$name" --type=merge --patch-file "$tmp/p.json" >/dev/null
  else
    jq --arg n "$name" '{apiVersion:"v1",kind:"Secret",type:"Opaque",metadata:{name:$n}} + .' "$tmp/p.json" > "$tmp/s.json"
    oc -n "$NAMESPACE" create -f "$tmp/s.json" >/dev/null
  fi
  rm -rf "$tmp"; : "$kv"
  ok "secret/$name: $key set"
  oc -n "$NAMESPACE" rollout restart "deploy/$app" >/dev/null 2>&1 && info "restarted deploy/$app"
}

# Hub 4.0.4 and later (integration_rbac = hub): the Hub refuses OL-Integration's grant writes, and refuses to start
# attached, unless OL_RBAC_APP_KEYS binds ol-integration to the key OL-Integration sends as OL_RBAC_APP_KEY. Both live
# in ol-hub-secrets; generated once, and an operator's own OL_RBAC_APP_KEYS is kept.
ensure_integration_app_key() {
  local had keys
  had=$(secret_value ol-hub-secrets OL_INTEGRATION_RBAC_APP_KEY)
  ensure_secret ol-hub-secrets "OL_INTEGRATION_RBAC_APP_KEY=oli-$(gen_hex 24)"
  keys=$(secret_value ol-hub-secrets OL_RBAC_APP_KEYS)
  if [[ -z "$keys" ]]; then
    ensure_secret ol-hub-secrets "OL_RBAC_APP_KEYS=ol-integration=$(secret_value ol-hub-secrets OL_INTEGRATION_RBAC_APP_KEY)"
  elif [[ ",$keys," != *,ol-integration=* ]]; then
    warn "OL_RBAC_APP_KEYS in ol-hub-secrets does not bind ol-integration: OL-Hub refuses to start attached until it does"
  fi
  # A running OL-Integration reads its key only at start
  if [[ -z "$had" ]] && oc -n "$NAMESPACE" get deploy ol-integration >/dev/null 2>&1; then
    oc -n "$NAMESPACE" rollout restart deploy/ol-integration >/dev/null && info "restarted deploy/ol-integration to pick up its RBAC app key"
  fi
}

# At hub posture CoreIQ registers its resource types over the Hub's internal port, which the Hub takes only while
# OL_RBAC_APP_KEYS binds coreiq to the key CoreIQ sends as OL_RBAC_APP_KEY.
ensure_coreiq_app_key() {
  local had key keys tmp d
  had=$(secret_value ol-hub-secrets OL_COREIQ_RBAC_APP_KEY)
  ensure_secret ol-hub-secrets "OL_COREIQ_RBAC_APP_KEY=coreiq-$(gen_hex 24)"
  key=$(secret_value ol-hub-secrets OL_COREIQ_RBAC_APP_KEY)
  keys=$(secret_value ol-hub-secrets OL_RBAC_APP_KEYS)
  if [[ -z "$keys" ]]; then
    ensure_secret ol-hub-secrets "OL_RBAC_APP_KEYS=coreiq=$key"
  elif [[ ",$keys," != *,coreiq=* ]]; then
    tmp=$(mktemp -d); chmod 700 "$tmp"
    printf '%s,coreiq=%s' "$keys" "$key" > "$tmp/v"
    jq -n --rawfile v "$tmp/v" '{data:{OL_RBAC_APP_KEYS:($v|@base64)}}' > "$tmp/p.json"
    oc -n "$NAMESPACE" patch secret ol-hub-secrets --type=merge --patch-file "$tmp/p.json" >/dev/null
    rm -rf "$tmp"
    ok "secret/ol-hub-secrets: OL_RBAC_APP_KEYS now binds coreiq"
    if oc -n "$NAMESPACE" get deploy ol-hub >/dev/null 2>&1; then   # OL-Hub reads the list only at start
      oc -n "$NAMESPACE" rollout restart deploy/ol-hub >/dev/null && info "restarted deploy/ol-hub"
    fi
  fi
  if [[ -z "$had" ]]; then   # a running CoreIQ reads its key only at start
    for d in ol-coreiq "$(app_obj ol-coreiq)"; do   # an app not upgraded since the ol- prefix keeps its old name
      if oc -n "$NAMESPACE" get deploy "$d" >/dev/null 2>&1; then
        oc -n "$NAMESPACE" rollout restart "deploy/$d" >/dev/null && info "restarted deploy/$d to pick up its RBAC app key"
        break
      fi
    done
  fi
}

# remove ol-coreiq: the Hub stops accepting CoreIQ's key. Only the coreiq entry leaves OL_RBAC_APP_KEYS; every other
# one (ol-integration, an operator's own) stays as it is. OL_COREIQ_RBAC_APP_KEY is kept: adding CoreIQ again binds it.
drop_coreiq_app_key() {
  local keys entry name rest="" found=false tmp entries=()
  keys=$(secret_value ol-hub-secrets OL_RBAC_APP_KEYS) || die "Cannot read secret/ol-hub-secrets - nothing was changed"
  IFS=, read -r -a entries <<<"$keys"
  for entry in "${entries[@]}"; do
    name=${entry%%=*}
    if [[ "${name//[[:space:]]/}" == coreiq ]]; then found=true; else rest+="${rest:+,}$entry"; fi
  done
  [[ "$found" == true ]] || return 0
  tmp=$(mktemp -d); chmod 700 "$tmp"
  printf '%s' "$rest" > "$tmp/v"
  # nothing left: the key itself goes (null), because ensure_secret fills in only a key that is missing
  jq -n --rawfile v "$tmp/v" '{data:{OL_RBAC_APP_KEYS:(if $v == "" then null else ($v|@base64) end)}}' > "$tmp/p.json"
  oc -n "$NAMESPACE" patch secret ol-hub-secrets --type=merge --patch-file "$tmp/p.json" >/dev/null
  rm -rf "$tmp"
  ok "secret/ol-hub-secrets: OL_RBAC_APP_KEYS no longer binds coreiq"
}
