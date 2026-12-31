#!/usr/bin/env bash
# SQL against the shared database. Bundled (or taken over from 3.x): in the PostgreSQL pod. External: in one small
# helper pod per run, removed at the end. SQL is passed on stdin; the credentials stay in the cluster (secret ol-db).

PSQL_POD="ol-psql-$$"
DB_CA_CONFIGMAP=ol-db-ca

# The CA certificate of your own PostgreSQL. The Hub and OL Integration check the server's certificate against Java's
# list of public CAs (Keycloak only encrypts), so a private or cloud-provider CA must be given to it.
ca_file_ok() {   # ca_file_ok <file> -> 0, or 1 with CA_ERR
  CA_ERR=""
  if [[ ! -f "$1" ]]; then CA_ERR="file not found: $1"
  elif ! openssl x509 -in "$1" -noout >/dev/null 2>&1; then CA_ERR="$(basename "$1") is not a certificate file in PEM format (-----BEGIN CERTIFICATE-----)"
  elif grep -q 'PRIVATE KEY' "$1"; then CA_ERR="$(basename "$1") also holds a private key: give only the certificates"; fi
  [[ -z "$CA_ERR" ]]
}
db_ca() {   # -> the CA certificates in use, or nothing
  if [[ -n "$DB_SSL_CA_FILE" ]]; then cat "$DB_SSL_CA_FILE"
  else oc -n "$NAMESPACE" get configmap "$DB_CA_CONFIGMAP" -o json 2>/dev/null | jq -r '.data["ca.crt"] // empty' || true; fi
}

psql_pod_flag() { printf '%s' "$GEN/.psql-pod.$$"; }

# The helper pod: one container that sleeps, under the restricted Pod Security profile
psql_pod_up() {
  [[ -f "$(psql_pod_flag)" ]] && return 0
  local spec
  spec=$(jq -n --arg n "$PSQL_POD" --arg img "$IMAGE_POSTGRES" --arg ps "$IMAGE_PULL_SECRET" --arg ssl "$DB_SSL" --arg cpu "$(cpu_limit)" '{
    apiVersion:"v1", kind:"Pod", metadata:{name:$n, labels:{app:"ol-psql","app.kubernetes.io/part-of":"ol-hub"}},
    spec:{restartPolicy:"Never", automountServiceAccountToken:false, activeDeadlineSeconds:7200, terminationGracePeriodSeconds:1,
      imagePullSecrets:(if $ps=="" then [] else [{name:$ps}] end),
      securityContext:{runAsNonRoot:true, seccompProfile:{type:"RuntimeDefault"}},
      containers:[{name:"psql", image:$img, command:["sleep","7200"],
        securityContext:{allowPrivilegeEscalation:false, capabilities:{drop:["ALL"]}},
        resources:{requests:{cpu:"10m",memory:"32Mi"},limits:({memory:"256Mi"} + (if $cpu=="" then {} else {cpu:$cpu} end))},
        env:[{name:"PGSSLMODE",value:(if $ssl=="true" then "require" else "disable" end)}],
        envFrom:[{secretRef:{name:"ol-db"}}]}]}}')
  oc -n "$NAMESPACE" create -f - <<<"$spec" >/dev/null || return 1
  mkdir -p "$GEN"; : > "$(psql_pod_flag)"
  oc -n "$NAMESPACE" wait "pod/$PSQL_POD" --for=condition=Ready --timeout=180s >/dev/null 2>&1 && return 0
  warn "the database helper pod did not start: $(pod_problem ol-psql)"
  return 1
}
psql_pod_down() {
  [[ -f "$(psql_pod_flag)" ]] || return 0
  oc -n "$NAMESPACE" delete pod "$PSQL_POD" --wait=false --ignore-not-found >/dev/null 2>&1 || true
  rm -f "$(psql_pod_flag)"
}

# cat: psql ends at the first error, and exec would wait for ever for someone to read the rest
psql_stdin() {   # psql_stdin [extra psql args] < file.sql
  if [[ "$BUNDLED_DB" == true ]]; then
    # shellcheck disable=SC2016
    oc -n "$NAMESPACE" exec -i deploy/hub-enterprise-postgres -- \
      sh -c 'db=$1; shift; PGPASSWORD="$POSTGRES_PASSWORD" psql -v ON_ERROR_STOP=1 -h 127.0.0.1 -U "$POSTGRES_USER" -d "$db" -At "$@"; r=$?; cat >/dev/null; exit $r' psql "$DB_NAME" "$@"
  else
    psql_pod_up || die "cannot reach the external database: no helper pod"
    # shellcheck disable=SC2016
    oc -n "$NAMESPACE" exec -i "$PSQL_POD" -- \
      sh -c 'PGPASSWORD="$OL_DB_PASSWORD" PGCONNECT_TIMEOUT=15 psql -v ON_ERROR_STOP=1 -h "$OL_DB_HOST" -p "$OL_DB_PORT" -U "$OL_DB_USER" -d "$OL_DB_NAME" -At "$@"; r=$?; cat >/dev/null; exit $r' psql "$@"
  fi
}

psql_c() { printf '%s\n' "$1" | psql_stdin; }

# A dump of the database, compressed -> file
db_dump() {   # db_dump <file> [extra pg_dump args]
  local f=$1; shift
  # shellcheck disable=SC2016
  if [[ "$BUNDLED_DB" == true ]]; then
    oc -n "$NAMESPACE" exec deploy/hub-enterprise-postgres -- \
      bash -c 'set -o pipefail; PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h 127.0.0.1 -U "$POSTGRES_USER" -d "$@" | gzip' pg_dump "$DB_NAME" "$@" > "$f"
  else
    psql_pod_up || return 1
    oc -n "$NAMESPACE" exec "$PSQL_POD" -- \
      bash -c 'set -o pipefail; PGPASSWORD="$OL_DB_PASSWORD" pg_dump -h "$OL_DB_HOST" -p "$OL_DB_PORT" -U "$OL_DB_USER" -d "$OL_DB_NAME" "$@" | gzip' pg_dump "$@" > "$f"
  fi
}

# Can the cluster reach the external database, and may the user create schemas in it? Checked before anything starts.
db_check_external() {
  local out ver create ssl public trgm sql
  # OL-Integration also creates extension pg_trgm and one table in schema public (PostgreSQL 15+: only the owner may)
  sql="SELECT current_setting('server_version_num') || '|' || has_database_privilege(current_database(), 'CREATE')
    || '|' || coalesce((SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()), false)
    || '|' || coalesce((SELECT has_schema_privilege(oid, 'CREATE') FROM pg_namespace WHERE nspname = 'public'), false)
    || '|' || EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pg_trgm');"
  if ! out=$(psql_c "$sql" 2>&1) && [[ "$LEGACY" != no && "$DB_SSL" != true ]] && grep -qE 'no encryption|SSL off|SSL is required|nsecure' <<<"$out"; then
    info "the database accepts only encrypted connections: 4.x uses them too (DB_SSL=true)"
    DB_SSL=true; printf true | secret_set ol-db OL_DB_FORCE_SSL; write_global_values
    psql_pod_down; PSQL_POD+=-tls      # a new pod: the old one still has to go
  fi
  if ! out=$(psql_c "$sql" 2>&1); then
    out=$(grep -v '^$' <<<"$out" | grep -v 'command terminated' | tail -2 | tr '\n' ' ')
    case $out in
      *"no encryption"*|*"SSL off"*|*"SSL is required"*|*"nsecure"*) die "the database accepts only encrypted connections: set DB_SSL=true in $(basename "$CONF_FILE") and run again ($out)" ;;
      *"does not support SSL"*) die "the database does not offer encryption: set DB_SSL=false ($out)" ;;
      *"password authentication"*) die "the database refuses user '$DB_USER': check DB_USER and DB_PASSWORD ($out)" ;;
      *) die "the cluster cannot use the database $DB_HOST:$DB_PORT/$DB_NAME: $out" ;;
    esac
  fi
  IFS='|' read -r ver create ssl public trgm <<<"$(tail -1 <<<"$out")"
  [[ "$create$public" == t*t* ]] ||
    die "database user '$DB_USER' may not create everything OL-Hub needs in '$DB_NAME'. As the database administrator run:  ALTER DATABASE \"$DB_NAME\" OWNER TO \"$DB_USER\";"
  [[ "$trgm" == t* ]] || die "the PostgreSQL server has no extension pg_trgm, which OL-Integration needs: install the server's contrib package (postgresql-contrib)"
  ok "external database answers: PostgreSQL $((ver / 10000)), $([[ "$ssl" == t* ]] && echo "encrypted" || echo "not encrypted"), user '$DB_USER' has the rights it needs"
  [[ "$DB_SSL" != true ]] || db_check_certificate
  if [[ "$LEGACY" == pending && "$UPGRADE_BACKUP" == true ]]; then
    out=$(oc -n "$NAMESPACE" exec "$PSQL_POD" -- pg_dump --version 2>/dev/null | grep -oE '[0-9]+' | head -1 || true)
    (( ver / 10000 <= ${out:-99} )) || die "your PostgreSQL $((ver / 10000)) is newer than the tools that make the backup ($out). Set IMAGE_POSTGRES to a PostgreSQL $((ver / 10000)) image, or make your own backup and set UPGRADE_BACKUP=false"
  fi
  (( ver / 10000 >= 14 )) || die "PostgreSQL $((ver / 10000)) is too old: 14 is the oldest that Keycloak and OL-Hub run on. Upgrade the database first"
  (( ver / 10000 >= 17 )) || warn "OpenLegacy is tested with PostgreSQL 17; this is $((ver / 10000))"
}

db_prepare() {
  # Keycloak keeps its tables in its own schema (KC_DB_SCHEMA=keycloak). The Hub image creates it too, but
  # Keycloak starts before the Hub, so make sure it exists first (no-op when it does).
  psql_c "SET client_min_messages = warning; CREATE SCHEMA IF NOT EXISTS keycloak;" >/dev/null || die "could not create schema keycloak in the database"
  ok "schema keycloak ready"
}

# First ACTIVE tenant -> TENANT_ID / TENANT_ORG (empty when there is none yet)
# Prefers TENANT_PREF (the tenant create_tenant wrote / TENANT_ID / the licence's tenant) when it is ACTIVE.
read_tenant() {
  local row pref=${TENANT_PREF:-${CONF_TENANT_ID:-}}
  [[ "$pref" =~ ^[0-9a-fA-F-]{36}$ ]] || pref=$DEFAULT_TENANT_ID
  row=$(psql_c "SELECT id || '|' || coalesce(organization,'') FROM operational.tenant WHERE status='ACTIVE' ORDER BY (id = '$pref') DESC, created_at LIMIT 1;" 2>/dev/null | head -1 || true)
  TENANT_ID=${row%%|*}; TENANT_ORG=${row#*|}
  [[ "$row" == *"|"* ]] || { TENANT_ID=""; TENANT_ORG=""; }
}

# Would the Hub trust the server's certificate? (Its name is not checked by the Hub.) The Hub's /health stays OK when it
# does not, and only its APIs fail - so this looks at the certificate itself.
#   CERT_STATE  ok | none (not readable) | wrong-ca (not from DB_SSL_CA_FILE) | private (self-signed, or an own CA) | unknown
db_certificate_state() {
  local tmp out how
  CERT_STATE=none; CERT_ISSUER=""
  tmp=$(mktemp -d)
  # shellcheck disable=SC2016
  oc -n "$NAMESPACE" exec "$PSQL_POD" -- sh -c 'openssl s_client -starttls postgres -connect "$OL_DB_HOST:$OL_DB_PORT" -showcerts </dev/null 2>/dev/null' 2>/dev/null \
    | sed -n '/-----BEGIN CERTIFICATE/,/-----END CERTIFICATE/p' > "$tmp/chain" || true
  if [[ -s "$tmp/chain" ]]; then
    db_ca > "$tmp/ca"
    how=(-untrusted "$tmp/chain"); [[ ! -s "$tmp/ca" ]] || how+=(-partial_chain -CAfile "$tmp/ca")      # like Java: any certificate in the list will do
    CERT_ISSUER=$(openssl x509 -in "$tmp/chain" -noout -issuer 2>/dev/null | sed 's/^issuer= *//')
    if out=$(openssl verify "${how[@]}" "$tmp/chain" 2>&1); then CERT_STATE=ok
    elif grep -qi 'expired' <<<"$out"; then CERT_STATE=expired
    elif [[ -s "$tmp/ca" ]]; then CERT_STATE=wrong-ca
    elif grep -qi 'self.signed' <<<"$out"; then CERT_STATE=private
    else CERT_STATE=unknown; fi
  fi
  rm -rf "$tmp"
}
db_certificate_problem() {   # after db_certificate_state: one line, or nothing
  local conf; conf=$(basename "$CONF_FILE")
  case $CERT_STATE in
    expired)  echo "the database's certificate has expired (issued by: $CERT_ISSUER)" ;;
    wrong-ca) if [[ "$DB_SSL_TRUST_SERVER" == true ]]; then echo "the database shows another certificate (issued by: $CERT_ISSUER) than the one trusted at the last install. When that is expected, run ./install.sh install: it trusts the new one"; else echo "the database's certificate (issued by: $CERT_ISSUER) does not belong to the CA certificate in use. Set DB_SSL_CA_FILE=<file.pem> in $conf and run ./install.sh install"; fi ;;
    private)  echo "the database's certificate is not from a public authority (issued by: $CERT_ISSUER). OL-Hub needs its CA certificate: set DB_SSL_CA_FILE=<file.pem>, or DB_SSL_TRUST_SERVER=true to trust the certificate it shows, in $conf and run ./install.sh install" ;;
  esac
}
# DB_SSL_TRUST_SERVER=true: no CA file. The certificate the server shows now is taken as the trusted one, and is kept where
# a CA file would be. The apps are all Java, which accepts a certificate that is itself in the truststore, whoever signed
# it. Only "install" looks again, so a certificate that changed later is never accepted unseen.
db_trust_server() {
  local pem old
  old=$(db_ca)
  [[ "$CMD" == install || -z "$old" ]] || return 0
  # shellcheck disable=SC2016
  pem=$(oc -n "$NAMESPACE" exec "$PSQL_POD" -- sh -c 'openssl s_client -starttls postgres -connect "$OL_DB_HOST:$OL_DB_PORT" </dev/null 2>/dev/null' 2>/dev/null | openssl x509 2>/dev/null || true)
  [[ -n "$pem" ]] || die "could not read the certificate of the database $DB_HOST:$DB_PORT. Set DB_SSL_CA_FILE=<file.pem> in $(basename "$CONF_FILE") instead of DB_SSL_TRUST_SERVER"
  [[ "$pem" != "$old" ]] || return 0
  jq -n --arg n "$DB_CA_CONFIGMAP" --arg c "$pem" '{apiVersion:"v1",kind:"ConfigMap",metadata:{name:$n},data:{"ca.crt":($c+"\n")}}' \
    | oc -n "$NAMESPACE" apply -f - >/dev/null 2>&1 || die "could not store the certificate of the database (configmap $DB_CA_CONFIGMAP)"
  [[ -z "$old" ]] || warn "the database shows another certificate than the one trusted until now. The new one is trusted from here on"
  info "trusted without a check of who issued it (DB_SSL_TRUST_SERVER=true):"
  openssl x509 -noout -subject -issuer -enddate -fingerprint -sha256 <<<"$pem" | sed 's/^/      /'
  write_global_values
}
db_check_certificate() {
  local why; [[ "$DB_SSL_TRUST_SERVER" != true ]] || db_trust_server
  db_certificate_state; why=$(db_certificate_problem)
  [[ -z "$why" ]] || die "$why"
  case $CERT_STATE in
    ok)      ok "the database's certificate is trusted" ;;
    unknown) warn "this computer does not know the authority of the database's certificate (issued by: $CERT_ISSUER). If the APIs of OL-Hub answer \"SSL handshake failed\" later: DB_SSL_CA_FILE or DB_SSL_TRUST_SERVER in $(basename "$CONF_FILE")" ;;
  esac
}
