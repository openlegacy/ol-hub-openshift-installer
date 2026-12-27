#!/usr/bin/env bash
# Tenant + master licence, the way the official on-prem bundle and the Hub do it (ol-hub release/4.0.0):
#
# 1. seed_tenant - always. A fresh Hub migration creates no tenant (no route creates one either), so the
#    installer inserts the ACTIVE operational.tenant row by SQL, like ol-hub/ops/onprem/install.sh. Default id:
#    the built-in tenant 4a6bfc5d... whose admin (Keycloak user ol-hub, 9a780e8b...) OL-Integration seeds in
#    data_<tenant> at boot - so the row must exist before OL-Integration first starts. keycloak_sync then
#    creates that user and its auth.tenant_user_role admin row.
#
# 2. activate_license - when MASTER_LICENSE_FILE is set. The licence is NOT written by SQL: it is activated
#    through the Hub, PUT /backoffice/api/v1/tenants/<id>/license {"license": "<JWT>"}, as the tenant admin
#    (the shell's licence screen calls the same route). The Hub verifies the RS256 signature, refuses expired
#    or non-MASTER licences, truncates expirationDate to the day (every app's licence check compares that
#    value with the JWT) and stores the row (key = the JWT, dev_key = its devKey). Run after the apps are up,
#    when the admin role resolves (RBAC "hub", or "legacy" = OL-Integration with OL_INTEGRATION_RBAC=legacy).

b64url_decode() { local s; s=$(tr '_-' '/+'); while (( ${#s} % 4 )); do s="$s="; done; printf '%s' "$s" | openssl base64 -d -A; }

# Check a licence file here, before anything is installed -> LIC_JWT, LIC_ID, LIC_EXP, LIC_GRACE; 1 with LIC_ERR
check_license() {   # check_license <file>
  local file=$1 payload f
  LIC_ERR=""
  [[ -f "$file" ]] || { LIC_ERR="File not found: $file"; return 1; }
  LIC_JWT=$(tr -d ' \r\n\t' < "$file" | tr -d '\000')
  [[ "$LIC_JWT" =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]] || { LIC_ERR="$file is not a licence key (it should be the .jwt file from OpenLegacy)"; return 1; }
  payload=$(cut -d. -f2 <<<"$LIC_JWT" | b64url_decode 2>/dev/null || true)
  jq -e type >/dev/null 2>&1 <<<"$payload" || { LIC_ERR="The licence in $file cannot be read (is the file complete?)"; return 1; }
  [[ "$(jq -r '.licenseType // ""' <<<"$payload")" == MASTER ]] || { LIC_ERR="$file is not a master licence. Ask OpenLegacy for the master-licence key"; return 1; }
  for f in masterLicenseId expirationDate gracePeriodDays tenantId issueDate; do
    jq -e --arg f "$f" '.[$f] != null' >/dev/null <<<"$payload" || { LIC_ERR="The licence in $file has no $f - ask OpenLegacy for a new one"; return 1; }
  done
  LIC_ID=$(jq -r .masterLicenseId <<<"$payload"); LIC_EXP=$(jq -r .expirationDate <<<"$payload"); LIC_GRACE=$(jq -r .gracePeriodDays <<<"$payload")
  if [[ "$(jq -rn --arg e "$LIC_EXP" --argjson g "$LIC_GRACE" '(($e|sub("\\.[0-9]+";"")|fromdateiso8601) + $g*86400) < now' 2>/dev/null)" == true ]]; then
    LIC_ERR="The licence expired on ${LIC_EXP%%T*} and its $LIC_GRACE-day grace period is over: the Hub refuses it. Ask OpenLegacy for a new one"; return 1
  fi
  return 0
}
read_license() {
  check_license "$MASTER_LICENSE_FILE" || die "$LIC_ERR"
  info "Licence:    $(basename "$MASTER_LICENSE_FILE") ($LIC_ID), valid until ${LIC_EXP%%T*}"
}

# The licence is kept as master-license.jwt beside install.sh (in .gitignore)
keep_license_file() {   # keep_license_file <file>
  local dest="$ROOT/master-license.jwt"
  if [[ "$1" != "$dest" ]]; then
    if [[ -f "$dest" ]] && ! cmp -s "$1" "$dest"; then mv "$dest" "$dest.previous"; fi
    ( umask 077; cat "$1" > "$dest" )
  fi
  chmod 600 "$dest" 2>/dev/null || true
  MASTER_LICENSE_FILE=$dest
  if [[ "${CONF_EXISTS:-true}" == true ]]; then set_conf MASTER_LICENSE_FILE ./master-license.jwt; fi
}
# Ask for the licence file until a good one is given; Enter without one = later (in the Hub)
ask_license() {
  local def="" f found=()
  if [[ -f "$ROOT/master-license.jwt" ]]; then def=./master-license.jwt
  else
    mapfile -t found < <(cd "$ROOT" && ls -1 ./*.jwt 2>/dev/null || true)
    (( ${#found[@]} != 1 )) || def=${found[0]}
  fi
  echo "     The .jwt file you received from OpenLegacy. Easiest: copy it into this"
  echo "     folder first. You can also type its full path."
  echo "     No file yet? Press Enter: you can give the licence later, in the Hub or with"
  echo "     ./install.sh activate-license <file>. The apps work only with a licence."
  echo
  while :; do
    ask f "     Licence file" "$def"
    f=${f#[\"\']}; f=${f%[\"\']}
    if [[ -z "$f" ]]; then MASTER_LICENSE_FILE=""; return 0; fi
    if [[ "$f" == "$def" ]]; then f="$ROOT/${f#./}"; else f=$(abs_path "$f" || true); fi
    if check_license "$f"; then break; fi
    echo "     $LIC_ERR"
    [[ "$f" != "$ROOT/${def#./}" ]] || def=""
  done
  printf '     %sOK%s  master licence, valid until %s\n' "$C_GREEN" "$C_RESET" "${LIC_EXP%%T*}"
  keep_license_file "$f"
}

tenant_id_target() { echo "${CONF_TENANT_ID:-${TENANT_PREF:-$DEFAULT_TENANT_ID}}"; }

# The tenant's licence as the Hub stores it: "<id>|<expiry>", "none|", or nothing when there is no tenant
tenant_license() {
  psql_c "SELECT coalesce(m.id::text,'none') || '|' || coalesce(to_char(m.expiration_date AT TIME ZONE 'UTC','YYYY-MM-DD'),'') FROM operational.tenant t LEFT JOIN operational.master_license m ON m.id = t.master_license_id WHERE t.id = '$(tenant_id_target)';" 2>/dev/null | head -1 || true
}

# 1. The ACTIVE tenant row (idempotent). Columns as in ol-hub/ops/onprem/install.sh. A database that already has a
#    tenant (an upgrade from 3.x, your own database) keeps it: no second one, unless TENANT_ID asks for it.
seed_tenant() {
  if [[ -z "$CONF_TENANT_ID" ]]; then
    read_tenant
    if [[ -n "$TENANT_ID" ]]; then
      TENANT_PREF=$TENANT_ID; TENANT_ORGANIZATION=${TENANT_ORG:-$TENANT_ORGANIZATION}
      ok "tenant $TENANT_ID ($TENANT_ORGANIZATION) is there"; return 0
    fi
  fi
  local tid; tid=$(tenant_id_target)
  [[ "$tid" =~ ^[0-9a-fA-F-]{36}$ ]] || die "TENANT_ID '$tid' is not a UUID"
  local contact=${TENANT_CONTACT:-${HUB_ADMIN_USER:-ol-hub}}
  psql_stdin >/dev/null <<SQL
INSERT INTO operational.tenant (id, organization, contact_person, created_at, status, update_status_at, update_at)
VALUES (\$ol\$$tid\$ol\$::uuid, \$ol\$$TENANT_ORGANIZATION\$ol\$, \$ol\$$contact\$ol\$, now(), 'ACTIVE', now(), now())
ON CONFLICT (id) DO NOTHING;
SQL
  TENANT_PREF=$tid
  local st; st=$(psql_c "SELECT status FROM operational.tenant WHERE id = '$tid';" | head -1)
  [[ -n "$st" ]] || die "tenant $tid was not written"
  [[ "$st" == ACTIVE ]] || warn "tenant $tid exists with status $st (not ACTIVE) - left as it is"
  ok "tenant $tid ($st, $TENANT_ORGANIZATION)"
}

# Admin token for user ol-hub (hub-spa password grant) -> stdout. Never printed by callers.
admin_token() {
  secret_value ol-hub-admin-user password \
    | curl -sk --max-time 30 -d grant_type=password -d client_id=hub-spa -d "username=$HUB_ADMIN_USER" \
        --data-urlencode password@- "$KC_PUBLIC/realms/ol-hub/protocol/openid-connect/token" 2>/dev/null \
    | jq -r '.access_token // empty' 2>/dev/null || true
}

# 2. Licence activation through the Hub (idempotent).
activate_license() {
  local tid row; tid=$(tenant_id_target)
  if [[ -z "$MASTER_LICENSE_FILE" ]]; then
    row=$(tenant_license)
    if [[ -n "$row" && "${row%%|*}" != none ]]; then ok "the tenant has a licence, valid until ${row#*|}"
    else warn "the tenant has no licence yet: activate one in the Hub (it asks for it after sign-in), or run ./install.sh activate-license <file>"; fi
    return 0
  fi
  read_license

  # One licence, one tenant
  local owner; owner=$(psql_c "SELECT tenant_id FROM operational.master_license WHERE id = '$LIC_ID';" | head -1 || true)
  if [[ -n "$owner" && "$owner" != "$tid" ]]; then
    die "licence $LIC_ID is already stored for tenant $owner - a tenant needs its own licence (or set TENANT_ID=$owner)"
  fi
  # Rows written by earlier installer versions (raw expiry time, not the Hub's day-truncated value): the Hub
  # only re-links an existing licence row, so drop it and let the Hub store it again.
  local stale; stale=$(psql_c "SELECT count(*) FROM operational.master_license WHERE id = '$LIC_ID' AND expiration_date <> date_trunc('day', expiration_date AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';" | head -1)
  if [[ "$stale" == 1 ]]; then
    psql_c "BEGIN; UPDATE operational.tenant SET master_license_id = NULL WHERE master_license_id = '$LIC_ID'; DELETE FROM operational.master_license WHERE id = '$LIC_ID'; COMMIT;" >/dev/null
    info "replaced licence row $LIC_ID written by an earlier installer version (expiry not day-truncated)"
  fi

  # Already active for this tenant: nothing to do, so no admin login (whose password may have been
  # changed in the Keycloak UI) is needed on a re-install.
  local linked; linked=$(psql_c "SELECT to_char(m.expiration_date AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI') FROM operational.tenant t JOIN operational.master_license m ON m.id = t.master_license_id WHERE t.id = '$tid' AND m.id = '$LIC_ID';" | head -1 || true)
  if [[ -n "$linked" ]]; then
    ok "the licence is active already, valid until ${linked%% *}"
    return 0
  fi

  local tok i code body; body=$(mktemp); chmod 600 "$body"
  for i in 1 2 3 4 5 6; do   # the admin role may take a moment to resolve right after the apps start
    tok=$(admin_token)
    if [[ -z "$tok" ]]; then   # its password was changed, or this Keycloak has no such user: a person has to do it
      rm -f "$body"
      warn "the licence is not active yet: the installer cannot sign in as '$HUB_ADMIN_USER' (its password is not the one in secret ol-hub-admin-user)."
      info "Sign in to https://$HUB_HOST as an administrator and activate $(basename "$MASTER_LICENSE_FILE") there"
      LICENSE_PENDING=true; return 0
    fi
    code=$(jq -n --arg l "$LIC_JWT" '{license:$l}' | curl -sk --max-time 60 -o "$body" -w '%{http_code}' -X PUT \
      -H "Authorization: Bearer $tok" -H 'Content-Type: application/json' --data-binary @- \
      "https://${HUB_HOST}/backoffice/api/v1/tenants/${tid}/license")
    [[ "$code" == 2* ]] && break
    [[ "$code" == 503 || "$code" == 000 ]] || break   # 4xx: refused for good
    info "  Hub answered $code - retrying in 10s ($i/6)"; sleep 10
  done
  unset tok
  if [[ "$code" != 2* ]]; then
    local msg; msg=$(jq -r '.detailedMessage // .message // empty' "$body" 2>/dev/null | head -c 300); rm -f "$body"
    die "licence activation failed: HTTP $code${msg:+ - $msg}"
  fi
  rm -f "$body"

  row=$(tenant_license)
  [[ "${row%%|*}" == "$LIC_ID" ]] || die "the Hub accepted the licence but tenant $tid is linked to '${row%%|*}'"
  ok "licence $LIC_ID is active, valid until ${row#*|}"
}

# ./install.sh create-tenant : the same steps on an existing install
create_tenant() {
  [[ -z "$MASTER_LICENSE_FILE" ]] || read_license
  seed_tenant
  keycloak_apply
  activate_license
}
