#!/usr/bin/env bash
# Upgrade of a 3.x install (one Helm release of chart hub-enterprise: Hub + Keycloak + PostgreSQL) to 4.x, in place.
#
# What stays as it is, inside the old release: PostgreSQL with its volume, Keycloak with its realm, the Hub's Route
# (address and certificate). What changes: the old Hub Deployment is scaled to 0, the 4.x Hub answers behind the
# same Service name "hub-enterprise", and OL-Integration (the designer and the APIs, part of the Hub in 3.x) is added
# with the files of the old Hub. The old release must therefore stay: never `helm uninstall` it.
#
# A 3.x Hub can also use your own PostgreSQL (3.x: DB_PROVISIONED=true) and your own Keycloak (hubEnterprise.env in the
# 3.x values). Both are found in its secret and used on. Your Keycloak is only read, and is checked before the old Hub
# stops. 3.x always installs a Keycloak of its own too: when the Hub does not use it, it is left as it is.
#
# LEGACY = no       no 3.x release in the namespace
#          pending  a 3.x release that is not (completely) upgraded: ./install.sh upgrades it, also after an interruption
#          done     upgraded; its PostgreSQL / Keycloak are still used
LEGACY=no; LEGACY_RELEASE=""; LEGACY_KEYCLOAK=false; LEGACY_POSTGRES=false; LEGACY_ROUTE=""; LEGACY_ALIAS=false
LEGACY_DONE=openlegacy.com/upgraded-from-3x     # annotation on secret ol-hub-secrets once the upgrade is complete

detect_legacy() {
  local rels; rels=$(releases_json) || exit 1
  LEGACY_RELEASE=$(jq -r '[.[] | select(.chart | startswith("hub-enterprise-"))][0].name // empty' <<<"$rels")
  # the Service name of 3.x, kept for good once an upgrade added it
  [[ "$(hub_values | jq -r '.legacyService.enabled // false')" != true ]] || LEGACY_ALIAS=true
  [[ -n "$LEGACY_RELEASE" ]] || return 0
  exists_secret hub-enterprise ||
    die "release '$LEGACY_RELEASE' in $NAMESPACE is a 3.x OL-Hub, but its secret 'hub-enterprise' is not there (another release name?). Contact OpenLegacy before upgrading it"
  LEGACY=pending; LEGACY_ALIAS=true
  [[ -z "$(secret_note ol-hub-secrets "$LEGACY_DONE")" ]] || LEGACY=done
}

legacy_value() { secret_value hub-enterprise "$1"; }
url_host() { local h=${1#*://}; printf '%s' "${h%%/*}"; }

# The addresses, database and Keycloak of the 3.x install win over the installer's defaults, never over install.conf
legacy_settings() {
  local h r
  h=$(legacy_value KEYCLOAK_MANAGEMENT_CLIENT_ID)
  [[ -z "$h" || "$h" == hub-client ]] || die "the 3.x OL-Hub uses Keycloak client '$h' instead of hub-client: 4.x expects hub-client. Contact OpenLegacy before upgrading"
  if [[ -n "$(secret_value ol-db OL_DB_HOST)" ]] && exists_deploy ol-hub; then      # 4.x is there: its own settings count
    if [[ "$DB_HOST" == hub-enterprise-postgres ]]; then LEGACY_POSTGRES=true; DB_MODE=bundled
    else DB_MODE=external; [[ "$(secret_value ol-db OL_DB_FORCE_SSL)" != true ]] || DB_SSL=true; fi
  elif exists_deploy hub-enterprise-postgres && [[ "$(legacy_value OL_DB_HOST)" =~ ^(hub-enterprise-postgres(\..*)?)?$ ]]; then
    LEGACY_POSTGRES=true; DB_MODE=bundled
    DB_NAME=$(legacy_value OL_DB_NAME); DB_USER=$(legacy_value OL_DB_USER); DB_PORT=5432
    : "${DB_NAME:=postgres}" "${DB_USER:=postgres}"
  else
    DB_MODE=external
    DB_HOST=$(legacy_value OL_DB_HOST); DB_PORT=$(legacy_value OL_DB_PORT)
    DB_NAME=$(legacy_value OL_DB_NAME); DB_USER=$(legacy_value OL_DB_USER)
    [[ -n "$DB_PASSWORD" || -n "$(secret_value ol-db OL_DB_PASSWORD)" ]] || DB_PASSWORD=$(legacy_value OL_DB_PASSWORD)
    : "${DB_PORT:=5432}" "${DB_NAME:=postgres}" "${DB_USER:=postgres}"
    [[ "$(legacy_value OL_DB_FORCE_SSL)" != true && "$(secret_value ol-db OL_DB_FORCE_SSL)" != true && -z "$DB_SSL_CA_FILE" && "$DB_SSL_TRUST_SERVER" != true ]] || DB_SSL=true
    [[ -n "$DB_HOST" ]] || die "cannot read the database address of the 3.x install (secret hub-enterprise, OL_DB_HOST)"
  fi

  # an install that is (partly) upgraded keeps the addresses it was given then
  local now; now=$(hub_values)
  if [[ -z "$KEYCLOAK_URL" ]]; then
    h=$(url_host "$(legacy_value AUTH_DOMAIN)")
    if legacy_own_keycloak; then
      LEGACY_KEYCLOAK=true
      : "${KEYCLOAK_HOST:=$(jq -r '.global.keycloakHost // empty' <<<"$now")}"
      [[ -n "$KEYCLOAK_HOST" ]] || KEYCLOAK_HOST=$(legacy_host Keycloak "$h" hub-enterprise-keycloak /auth/realms/ol-hub)
    else
      [[ -n "$h" ]] || die "cannot read the Keycloak address of the 3.x install (secret hub-enterprise, AUTH_DOMAIN). Set KEYCLOAK_URL"
      r=$(legacy_value HUB_IAM_URL)
      [[ -z "$r" || "${r%/}" =~ ^https?://[^/]+/auth/realms/ol-hub$ ]] ||
        die "the 3.x OL-Hub signs in at $r. 4.x needs realm ol-hub under /auth (https://<host>/auth/realms/ol-hub). Nothing was changed; contact OpenLegacy before upgrading"
      KEYCLOAK_URL="https://$h/auth"
      # the address the pods use, when it is another one
      r=$(legacy_value KEYCLOAK_BASE_URL)
      if [[ -z "$KEYCLOAK_INTERNAL_URL" && "$(url_host "$r")" != "$h" ]]; then
        if [[ "$r" == https://* ]]; then KEYCLOAK_INTERNAL_URL="https://$(url_host "$r")/auth"
        else info "The 3.x OL-Hub calls Keycloak at $r. 4.x calls it over https only: at $KEYCLOAK_URL (or set KEYCLOAK_INTERNAL_URL)"; fi
      fi
    fi
  fi

  # the Hub's address. Its Route keeps working, because the new Hub takes over the Service behind it
  : "${HUB_HOST:=$(jq -r '.global.hubHost // empty' <<<"$now")}"
  [[ -n "$HUB_HOST" ]] || HUB_HOST=$(legacy_host "OL-Hub" "$(url_host "$(legacy_value OL_HUB_URL)")" hub-enterprise /health)
  LEGACY_ROUTE=$(legacy_routes hub-enterprise | awk -v h="$HUB_HOST" '$2 == h {print $1; exit}')
}

# Does the 3.x Hub use the Keycloak that 3.x installed? That one is always there, also next to your own Keycloak.
legacy_own_keycloak() {
  exists_deploy hub-enterprise-keycloak || return 1
  local h; h=$(url_host "$(legacy_value KEYCLOAK_BASE_URL)"); h=${h%%:*}
  [[ -z "$h" || "$h" =~ ^hub-enterprise-keycloak(\..*)?$ ]] || legacy_routes hub-enterprise-keycloak | cut -d' ' -f2 | grep -qxF -- "$h"
}

legacy_routes() {   # legacy_routes <service> -> "name host" of each Route to it
  if snapped; then jq -r --arg s "$1" '.[] | select(.to == $s) | "\(.name) \(.host)"' <<<"$SNAP_ROUTES"; return 0; fi
  oc -n "$NAMESPACE" get route -o json 2>/dev/null | jq -r --arg s "$1" '.items[] | select(.spec.to.name == $s) | "\(.metadata.name) \(.spec.host)"' || true
}

# The address people use: the one 3.x was set up with. 3.x does not put that name on its Route (OpenShift makes one up),
# so when nothing answers there, the Route that does answer is the address in use.
legacy_host() {   # legacy_host <what> <host in the 3.x settings> <service> <path> -> host
  local r h
  r=$(legacy_routes "$3" | cut -d' ' -f2)
  if [[ -n "$2" ]] && { grep -qxF -- "$2" <<<"$r" || address_answers "$2" "$4"; }; then echo "$2"; return 0; fi
  for h in $r; do
    address_answers "$h" "$4" || continue
    [[ -z "$2" ]] || warn "$1: 3.x is set up for $2, but only $h answers. Using $h" >&2
    echo "$h"; return 0
  done
  [[ -z "$2" ]] || warn "$1 does not answer at https://$2 from this computer" >&2
  h=${r%%$'\n'*}; echo "${2:-$h}"
}
address_answers() { [[ "$(curl -sk -m 10 -o /dev/null -w '%{http_code}' "https://$1$2" 2>/dev/null)" == 200 ]]; }

legacy_version() {
  local i; i=$(oc -n "$NAMESPACE" get deploy hub-enterprise -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
  i=${i##*/}; printf '%s' "${i:-3.x}"
}

legacy_plan() {
  info "Found:      OL-Hub 3.x ($(legacy_version), Helm release $LEGACY_RELEASE)"
  info "This run upgrades it to $(image_tag "$IMAGE_HUB"):"
  echo "             1. Stop the old OL-Hub. OL-Hub does not answer from here until step 4 is done"
  if [[ "$UPGRADE_BACKUP" == true ]]; then echo "             2. Back up the database to a file in generated/"
  else echo "             2. (no database backup: UPGRADE_BACKUP=false)"; fi
  echo "             3. Copy its files, update the database"
  echo "             4. Start the new OL-Hub at the same address, then the apps"
  info "OL Integration is always part of the upgrade: it takes over the projects and the users' roles of 3.x"
  info "Not changed: $([[ "$KC_MODE" == external ]] && echo "your own Keycloak" || echo "Keycloak") (realm, users, sign-in), the licence, the encryption keys, the API keys"
  if [[ "$LEGACY_POSTGRES" == true ]]; then info "PostgreSQL stays as it is; only OL-Hub's tables are updated"
  else info "Your own PostgreSQL: only OL-Hub's schemas are updated; other schemas in it are not touched"; fi
}

# Your own database can hold more than the Hub. -> LEGACY_FOREIGN: pg_dump arguments that leave the rest out of the
# backup, so that going back to 3.x never touches it. LEGACY_FOREIGN_NAMES: the same, to show.
LEGACY_FOREIGN=(); LEGACY_FOREIGN_NAMES=""
legacy_hub_schemas() {   # -> pattern of the schema names OL-Hub and its apps use
  local uuid='[0-9a-f]{8}(_[0-9a-f]{4}){3}_[0-9a-f]{12}'
  printf '%s' "audit|auth|metering|notifications|operational|solution_center|flags_router|grafana|data_$uuid|olcode(_$uuid|_mcp)?|olterminal_$uuid|(mcp_)?termiq(_$uuid)?"
}

# Views and foreign keys of your own that use the Hub's tables -> names. Replacing the Hub's schemas would remove them.
legacy_dependents() {
  [[ "$BUNDLED_DB" != true ]] || return 0
  local own; own="$(legacy_hub_schemas)|keycloak"
  psql_c "WITH dep AS (
      SELECT v.relnamespace AS ns, v.relname AS name, t.relnamespace AS used FROM pg_depend d
        JOIN pg_rewrite r ON d.classid = 'pg_rewrite'::regclass AND r.oid = d.objid JOIN pg_class v ON v.oid = r.ev_class
        JOIN pg_class t ON d.refclassid = 'pg_class'::regclass AND t.oid = d.refobjid
      UNION SELECT f.relnamespace, f.relname, t.relnamespace FROM pg_constraint c
        JOIN pg_class f ON f.oid = c.conrelid JOIN pg_class t ON t.oid = c.confrelid WHERE c.contype = 'f')
    SELECT DISTINCT n.nspname || '.' || name FROM dep JOIN pg_namespace n ON n.oid = ns JOIN pg_namespace u ON u.oid = used
    WHERE u.nspname ~ '^($own)\$' AND n.nspname !~ '^($own|pg_.*|information_schema)\$' ORDER BY 1;" | tr '\n' ' '
}

# 3.x connects to your own PostgreSQL without encryption, unless its secret says OL_DB_FORCE_SSL. When the database was closed for that
# after the upgrade, 3.x could not start: say so while 4.x still runs.
legacy_db_reachable() {
  local out
  [[ "$BUNDLED_DB" != true && "$(secret_value hub-enterprise OL_DB_FORCE_SSL)" != true ]] || return 0
  psql_pod_up || die "cannot reach the external database: no helper pod"
  # shellcheck disable=SC2016
  out=$(oc -n "$NAMESPACE" exec "$PSQL_POD" -- sh -c 'PGSSLMODE=disable PGPASSWORD="$OL_DB_PASSWORD" PGCONNECT_TIMEOUT=15 psql -h "$OL_DB_HOST" \
    -p "$OL_DB_PORT" -U "$OL_DB_USER" -d "$OL_DB_NAME" -Atc "select 1"' 2>&1) && return 0
  die "OL-Hub 3.x connects to your PostgreSQL without encryption, and the database refuses that now. Allow it for user '$DB_USER' (pg_hba.conf, or your cloud's setting) until you are on 4.x again, then run this again. Nothing was changed ($(grep -v '^$' <<<"$out" | grep -v 'command terminated' | tail -1 | cut -c1-200))"
}

legacy_foreign() {
  LEGACY_FOREIGN=(); LEGACY_FOREIGN_NAMES=""
  [[ "$BUNDLED_DB" != true ]] || return 0
  local rows kind name own; own=$(legacy_hub_schemas)
  [[ "$LEGACY_KEYCLOAK" != true ]] || own="$own|keycloak"
  rows=$(psql_c "SELECT 'n ' || nspname FROM pg_namespace WHERE nspname !~ '^pg_' AND nspname NOT IN ('information_schema','public') AND nspname !~ '^($own)\$'
    UNION ALL SELECT 'T ' || relname FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r','p','v','m','S','f') AND relname !~ '^flyway_schema_history'
      AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = pg_class.oid AND d.deptype = 'e') ORDER BY 1;") || return 1
  while read -r kind name; do
    [[ -n "$name" ]] || continue
    if [[ "$kind" == n ]]; then LEGACY_FOREIGN+=("--exclude-schema=\"$name\""); LEGACY_FOREIGN_NAMES+=" $name"
    else LEGACY_FOREIGN+=("--exclude-table=public.\"$name\""); LEGACY_FOREIGN_NAMES+=" public.$name"; fi
  done <<<"$rows"
}

# A compressed dump, checked before anything is changed
legacy_backup() {
  [[ "$UPGRADE_BACKUP" == true ]] || { warn "no database backup (UPGRADE_BACKUP=false): there is no way back to 3.x without your own"; return 0; }
  local f
  if helm -n "$NAMESPACE" status hub >/dev/null 2>&1; then   # a second run: the database may be on 4.x already
    f=$(ls -1 "$GEN/backup-3x-$NAMESPACE-"*.sql.gz 2>/dev/null | head -1 || true)
    info "database backup: from the first run${f:+, ${f#"$ROOT"/}}"; return 0
  fi
  f="$GEN/backup-3x-$NAMESPACE-$(date +%Y%m%d-%H%M%S).sql.gz"
  mkdir -p "$GEN"
  ( umask 077; : > "$f" )
  legacy_foreign || { rm -f "$f"; die "cannot list the schemas of the database"; }
  if ! db_dump "$f" "${LEGACY_FOREIGN[@]}" || ! gzip -t "$f" 2>/dev/null || ! gzip -dc "$f" | tail -5 | grep -q 'PostgreSQL database dump complete'; then
    rm -f "$f"; die "the database backup failed. Fix the cause, or make your own backup and set UPGRADE_BACKUP=false"
  fi
  ok "database backup: ${f#"$ROOT"/} ($(du -h "$f" | cut -f1))"
  [[ -z "$LEGACY_FOREIGN_NAMES" ]] || info "not OL-Hub's, so not in the backup and not touched:$LEGACY_FOREIGN_NAMES"
  f=$(legacy_dependents || true)
  [[ -z "$f" ]] || warn "of your own, but built on OL-Hub's tables: ${f% }. If the database update stops at one of them, drop it, run the installer again, and create it again afterwards"
}

# The keys the stored data needs, copied inside the cluster from the old secret (never over a value that is there)
legacy_carry_secrets() {
  local tmp k; tmp=$(mktemp -d); chmod 700 "$tmp"
  oc -n "$NAMESPACE" get secret hub-enterprise -o json > "$tmp/old.json"
  for k in OL_HUB_ENCRYPT_SECRET OL_HUB_PK_API_KEY_SIGN KEYCLOAK_MANAGEMENT_CLIENT_SECRET; do
    jq -e --arg k "$k" '(.data[$k] // "") != ""' "$tmp/old.json" >/dev/null ||
      { rm -rf "$tmp"; die "the 3.x secret 'hub-enterprise' has no $k: without it the stored data cannot be read. Nothing was changed; contact OpenLegacy"; }
  done
  jq '{OL_HUB_ENCRYPT_SECRET, OL_HUB_PK_API_KEY_SIGN, KEYCLOAK_MANAGEMENT_CLIENT_SECRET, OL_HUB_DB_ENCRYPTION_SECRET} as $w
      | {} + (.data | with_entries(select(.key as $k | $w | has($k))))' "$tmp/old.json" > "$tmp/hub.json"
  secret_add_missing ol-hub-secrets "$tmp/hub.json"
  jq '.data | with_entries(select(.key == "OL_DB_PASSWORD"))' "$tmp/old.json" > "$tmp/db.json"
  secret_add_missing ol-db "$tmp/db.json"
  # an earlier try stopped before 4.x was there: what you corrected in the 3.x Hub since then counts, but never
  # over a password or client secret that was given to this installer
  if [[ "$LEGACY" == pending ]] && ! exists_deploy ol-hub; then
    for k in ol-hub-secrets:hub ol-db:db; do
      jq --arg given "$(secret_note "${k%:*}" "$SECRET_GIVEN")" '{data:del(.[$given])}' "$tmp/${k#*:}.json" > "$tmp/p.json"
      oc -n "$NAMESPACE" patch secret "${k%:*}" --type=merge --patch-file "$tmp/p.json" >/dev/null || { rm -rf "$tmp"; die "could not update secret ${k%:*}"; }
    done
  fi
  # what an administrator added to the old Hub and 4.x does not get by itself
  k=$(jq -r '{OL_TOKEN_REVOCATION_ENABLED:"false", OL_PREMIUM_CLASSIFICATION_MODE:"ENFORCE", OL_FLOW_TEST_CASE_HISTORY_LIMIT:""} as $default
      | .data | to_entries[] | select($default[.key] == null or (.value | @base64d) != $default[.key]) | .key' "$tmp/old.json" \
    | grep -vxE 'AUTH_DOMAIN|BACKOFFICE_IAM_URL|HUB_IAM_URL|JAEGER_.*|KEYCLOAK_BASE_URL|KEYCLOAK_MANAGEMENT_CLIENT_(ID|SECRET)|OL_DB_(HOST|NAME|PASSWORD|PORT|USER|TYPE|FORCE_SSL)|OL_HUB_(ENCRYPT_SECRET|PK_API_KEY_SIGN|URL|REGION|DB_ENCRYPTION_SECRET)|OL_SCREEN_PORT|HUB_ENVIRONMENT_NAME' | tr '\n' ' ' || true)
  [[ -z "${k// /}" ]] || info "Settings of the old OL-Hub that you changed and 4.x does not take over: $k"
  rm -rf "$tmp"
}

# Your own PostgreSQL got a new password: the parts of 3.x keep their own copy of it (secrets hub-enterprise and
# hub-enterprise-keycloak). Keycloak needs it now, the old Hub on the way back.
legacy_new_db_password() {
  [[ "$BUNDLED_DB" != true ]] || return 0
  local s k tmp; tmp=$(mktemp -d); chmod 700 "$tmp"
  secret_value ol-db OL_DB_PASSWORD > "$tmp/pw"
  for s in hub-enterprise:OL_DB_PASSWORD hub-enterprise-keycloak:KC_DB_PASSWORD hub-enterprise-keycloak:DB_PASSWORD hub-enterprise-db-migration-job:OL_DB_PASSWORD; do
    k=${s#*:}; s=${s%%:*}
    [[ -n "$(secret_value "$s" "$k")" && "$(secret_value "$s" "$k")" != "$(cat "$tmp/pw")" ]] || continue
    secret_set "$s" "$k" < "$tmp/pw" && LEGACY_SECRETS_SET=true
  done
  rm -rf "$tmp"
}

# Helm's rollback writes its own older copy of the secrets of 3.x. Keys and passwords changed in the cluster since then must stay:
# with an older encryption key the stored data cannot be read.
legacy_save_secrets() {   # legacy_save_secrets <folder>
  local s
  for s in hub-enterprise hub-enterprise-keycloak hub-enterprise-postgres hub-enterprise-db-migration-job; do
    [[ -z "$(oc -n "$NAMESPACE" get secret "$s" --ignore-not-found -o name)" ]] || oc -n "$NAMESPACE" get secret "$s" -o json | jq -S '{data}' > "$1/$s" || return 1
  done
}
legacy_restore_secrets() {
  local f s
  for f in "$1"/*; do
    s=$(basename "$f")
    cmp -s "$f" <(oc -n "$NAMESPACE" get secret "$s" -o json | jq -S '{data}') && continue
    oc -n "$NAMESPACE" patch secret "$s" --type=merge --patch-file "$f" >/dev/null || return 1
    LEGACY_SECRETS_SET=true
  done
}

LEGACY_SECRETS_SET=false
LEGACY_STOPPED=false; LEGACY_REPLICAS=1     # on_exit starts it again while the database is still 3.x
legacy_stop_hub() {
  LEGACY_REPLICAS=$(oc -n "$NAMESPACE" get deploy hub-enterprise -o jsonpath='{.spec.replicas}' 2>/dev/null || true)
  [[ "${LEGACY_REPLICAS:-0}" != 0 ]] || { info "the old OL-Hub is stopped"; return 0; }
  LEGACY_STOPPED=true
  oc -n "$NAMESPACE" scale deploy hub-enterprise --replicas=0 >/dev/null || die "could not stop the old OL-Hub"
  oc -n "$NAMESPACE" wait pod -l app=hub-enterprise --for=delete --timeout=180s >/dev/null 2>&1 || true
  ok "the old OL-Hub is stopped"
}

# Projects, generated services and uploads: volume hub-enterprise -> the volume of OL-Integration. The old volume is
# only read. A pod with both volumes copies them before OL-Integration starts for the first time.
legacy_copy_files() {
  local pod=ol-copy-files-$$ size class spec out used
  out=$(oc -n "$NAMESPACE" get pvc hub-enterprise --ignore-not-found -o name) || die "cannot read the volumes of $NAMESPACE"
  [[ -n "$out" ]] || { info "the old OL-Hub has no file volume"; return 0; }
  if ! oc -n "$NAMESPACE" get pvc ol-integration-data >/dev/null 2>&1; then
    # the volume the ol-integration release would create, at least as large as the old one; Helm adopts it
    size=$(oc -n "$NAMESPACE" get pvc hub-enterprise -o json | jq -r '.status.capacity.storage // .spec.resources.requests.storage') || die "cannot read the file volume of 3.x"
    (( $(quantity_mb "$size") > 10240 )) || size=10Gi
    class=${STORAGE_CLASS:-$(oc -n "$NAMESPACE" get pvc hub-enterprise -o jsonpath='{.spec.storageClassName}')}
    jq -n --arg s "$size" --arg c "$class" --arg ns "$NAMESPACE" '{apiVersion:"v1",kind:"PersistentVolumeClaim",
      metadata:{name:"ol-integration-data",labels:{app:"ol-integration","app.kubernetes.io/managed-by":"Helm"},
        annotations:{"helm.sh/resource-policy":"keep","meta.helm.sh/release-name":"ol-integration","meta.helm.sh/release-namespace":$ns}},
      spec:({accessModes:["ReadWriteOnce"],resources:{requests:{storage:$s}}} + (if $c=="" then {} else {storageClassName:$c} end))}' \
      | oc -n "$NAMESPACE" create -f - >/dev/null || die "could not create the volume of OL-Integration"
  fi
  used=$(oc -n "$NAMESPACE" get pvc ol-integration-data -o json | jq -r --arg k "$LEGACY_FILES_USED" '.metadata.annotations[$k] // "false"') || die "cannot read the volume of OL-Integration"
  # shellcheck disable=SC2016
  spec=$(jq -n --arg used "$used" --arg n "$pod" --arg img "$IMAGE_POSTGRES" --arg ps "$IMAGE_PULL_SECRET" --arg cpu "$(cpu_limit)" --arg cmd '
      set -eo pipefail; shopt -s globstar dotglob nullglob
      count() { local n=0 f; for f in "$1"/**; do if [ -f "$f" ] && [ ! -L "$f" ]; then n=$((n+1)); fi; done; echo $n; }
      # Once 4.x has worked with the files (USED, or a file changed after the copy), they are the current ones: never copied
      # again. Until then 3.x may have run and changed its files after an earlier try, so they are copied anew.
      m=/new/.artifacts-from-3x; keep=false
      if [ -e $m ] && { [ "$USED" = true ] || [ -n "$(find /new/artifacts -newer $m -print -quit)" ]; }; then keep=true; fi
      if [ $keep = false ]; then
        if [ -e $m ]; then rm -rf /new/artifacts $m; fi
        mkdir -p /new/artifacts
        tar -C /old --exclude=./lost+found -cf - . | tar -C /new/artifacts --no-same-owner -xf -
        o=$(count /old); n=$(count /new/artifacts); [ "$n" -ge "$o" ] || { echo "only $n of $o files copied"; exit 1; }
        date > $m
      else o=$(count /old); n=$o; fi
      echo "FILES $o $n $(count /lib3x)"' '{
    apiVersion:"v1",kind:"Pod",metadata:{name:$n,labels:{app:"ol-copy-files"}},
    spec:{restartPolicy:"Never",automountServiceAccountToken:false,activeDeadlineSeconds:7200,imagePullSecrets:(if $ps=="" then [] else [{name:$ps}] end),
      securityContext:{runAsNonRoot:true,seccompProfile:{type:"RuntimeDefault"}},
      containers:[{name:"copy",image:$img,command:["bash","-c",$cmd], env:[{name:"USED",value:$used}],
        securityContext:{allowPrivilegeEscalation:false,capabilities:{drop:["ALL"]}},
        resources:{requests:{cpu:"50m",memory:"64Mi"},limits:({memory:"512Mi"} + (if $cpu=="" then {} else {cpu:$cpu} end))},
        volumeMounts:[{name:"old",mountPath:"/old",readOnly:true},{name:"lib",mountPath:"/lib3x",readOnly:true},{name:"new",mountPath:"/new"}]}],
      volumes:[{name:"old",persistentVolumeClaim:{claimName:"hub-enterprise"}},{name:"lib",persistentVolumeClaim:{claimName:"hub-enterprise-lib"}},
        {name:"new",persistentVolumeClaim:{claimName:"ol-integration-data"}}]}}')
  oc -n "$NAMESPACE" get pvc hub-enterprise-lib >/dev/null 2>&1 ||
    spec=$(jq '(.spec.volumes[] | select(.name=="lib")) |= {name:"lib",emptyDir:{}}' <<<"$spec")
  oc -n "$NAMESPACE" create -f - <<<"$spec" >/dev/null || die "could not start the pod that copies the files"
  local i phase=""
  for (( i = 0; i < 3600; i++ )); do
    phase=$(oc -n "$NAMESPACE" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [[ "$phase" == Succeeded || "$phase" == Failed ]] && break
    (( i != 60 )) || info "still copying ($(pod_problem ol-copy-files))"
    sleep 2
  done
  out=$(oc -n "$NAMESPACE" logs "$pod" 2>&1 | tail -3)
  oc -n "$NAMESPACE" delete pod "$pod" --wait=true --timeout=60s >/dev/null 2>&1 || true
  [[ "$phase" == Succeeded && "$out" =~ FILES\ ([0-9]+)\ ([0-9]+)\ ([0-9]+) ]] || die "the files of the old OL-Hub could not be copied ($phase): $out"
  (( BASH_REMATCH[2] >= BASH_REMATCH[1] )) || die "only ${BASH_REMATCH[2]} of ${BASH_REMATCH[1]} files were copied"
  ok "files of the old OL-Hub: ${BASH_REMATCH[1]} copied to OL-Integration"
  (( BASH_REMATCH[3] == 0 )) || warn "the old OL-Hub has ${BASH_REMATCH[3]} file(s) in its library folder (/usr/app/lib, volume hub-enterprise-lib: your own JDBC drivers?). They are not copied: ask OpenLegacy how to add them to OL-Integration"
}

# Service hub-enterprise goes from the old release to the release hub (chart ol-hub, legacyService): 3.x clients and
# generated projects that call http://hub-enterprise reach the new Hub, and so does the Hub's Route
legacy_adopt_service() {
  oc -n "$NAMESPACE" get service hub-enterprise >/dev/null 2>&1 || return 0
  oc -n "$NAMESPACE" annotate service hub-enterprise meta.helm.sh/release-name=hub "meta.helm.sh/release-namespace=$NAMESPACE" --overwrite >/dev/null
  oc -n "$NAMESPACE" label service hub-enterprise app.kubernetes.io/managed-by=Helm --overwrite >/dev/null
  if [[ -n "$LEGACY_ROUTE" && -z "$(oc -n "$NAMESPACE" get route "$LEGACY_ROUTE" -o json | jq -r '.metadata.annotations["haproxy.router.openshift.io/timeout"] // empty')" ]]; then
    oc -n "$NAMESPACE" annotate route "$LEGACY_ROUTE" haproxy.router.openshift.io/timeout=900s >/dev/null   # long AI answers
  fi
}

# From here on 4.x works with the copied files, and 3.x does not run again: a later try must not copy over them
LEGACY_FILES_USED=openlegacy.com/files-in-use
legacy_files_in_use() {
  local pvc; pvc=$(oc -n "$NAMESPACE" get pvc ol-integration-data --ignore-not-found -o name) || die "cannot read the volumes of $NAMESPACE"
  [[ -z "$pvc" ]] || oc -n "$NAMESPACE" annotate pvc ol-integration-data "$LEGACY_FILES_USED=true" --overwrite >/dev/null || die "could not mark the volume of OL-Integration"
}

# ./install.sh status while there is no 4.x OL-Hub yet
legacy_status() {
  local bad=0
  section "Running (namespace $NAMESPACE)"
  if deploy_ready hub-enterprise; then printf '  %-16s %sOK%s    %s\n' "ol-hub 3.x" "$C_GREEN" "$C_RESET" "$(legacy_version)"
  elif [[ "$(deploy_field hub-enterprise replicas)" == 0 ]]; then printf '  %-16s %sstopped%s  %s\n' "ol-hub 3.x" "$C_YELLOW" "$C_RESET" "$(legacy_version)"; bad=1
  else printf '  %-16s %sFAIL%s  %s\n' "ol-hub 3.x" "$C_RED" "$C_RESET" "$(legacy_version)"; bad=1; fi
  printf '  OL-Hub:    https://%s\n' "$HUB_HOST"
  if (( bad )); then warn "OL-Hub does not run, and 4.x is not installed. If an upgrade stopped here: ./install.sh install$NS_OPT continues it"
  else info "./install.sh install$NS_OPT upgrades it to $(image_tag "$IMAGE_HUB") (it shows the plan first)"; fi
  return $bad
}

# An upgrade stopped after the database update began: what runs now, what is missing, how to go on. From on_exit.
legacy_where_it_stopped() {
  local a left=() f
  snapshot_off
  if exists_deploy ol-hub; then      # it is created only after its database job succeeded
    if deploy_ready ol-hub; then printf 'OL-Hub %s is running at https://%s. Its database is on 4.x already.\n' "$(image_tag "$(deploy_field ol-hub image)")" "$HUB_HOST"
    else printf 'OL-Hub %s is installed, but does not run yet. Its database is on 4.x already.\n' "$(image_tag "$(deploy_field ol-hub image)")"; fi
    for a in "${SELECTED_APPS[@]}"; do deploy_ready "$a" || deploy_ready "$(app_obj "$a")" || left+=("$a"); done
    (( ${#left[@]} == 0 )) || printf 'Not running yet: %s. What needs it does not work until the upgrade is finished.\n' "$(app_names "${left[*]}")"
  else printf 'The new OL-Hub is not installed yet. The update of its database was started.\n'; fi
  f=$(ls -1 "$GEN/backup-3x-$NAMESPACE-"*.sql.gz 2>/dev/null | head -1 || true)
  printf 'The 3.x OL-Hub is stopped and its data is kept. Fix the cause and run the upgrade again: it continues here.\n'
  printf 'To go back to 3.x instead: ./install.sh rollback-3x %s%s\n' "${f:+generated/${f##*/}}" "$NS_OPT" | sed 's/rollback-3x  *$/rollback-3x <backup file>/; s/rollback-3x  *-n/rollback-3x <backup file> -n/'
}

legacy_mark_done() {
  oc -n "$NAMESPACE" annotate secret ol-hub-secrets "$LEGACY_DONE=$(date -u +%Y-%m-%dT%H:%M:%SZ)" --overwrite >/dev/null
  LEGACY=done
  ok "upgraded from 3.x"
  info "Keep the Helm release '$LEGACY_RELEASE': it still holds $(legacy_holds). Do not uninstall it"
}
legacy_holds() {
  local x=()
  [[ "$LEGACY_POSTGRES" == true ]] && x+=("PostgreSQL"); [[ "$LEGACY_KEYCLOAK" == true ]] && x+=("Keycloak"); [[ -n "$LEGACY_ROUTE" ]] && x+=("OL-Hub's Route")
  local IFS=,; local s="${x[*]:-the old settings}"; printf '%s' "${s//,/, }"
}

# Going back to 3.x: 4.x (and the Keycloak of 3.x) must not write while the backup is loaded, and must come back when the
# loading fails. ROLLBACK_PARTS: "<deployment> <replicas>" of what was stopped; ROLLBACK_DB tells whether the database was replaced.
ROLLBACK_PARTS=(); ROLLBACK_DB=""; ROLLBACK_APP=ol-rollback-3x
rollback_db_id() { psql_c "SELECT coalesce(to_regclass('operational.tenant')::oid::text, 'none');" | tail -1; }   # a new number after a restore
rollback_stop_4x() {   # rollback_stop_4x <release>...
  local all p kc=""; [[ "$LEGACY_KEYCLOAK" != true ]] || kc=hub-enterprise-keycloak
  all=$(oc -n "$NAMESPACE" get deploy -o json) || die "cannot read what runs in $NAMESPACE. Nothing was changed"
  ROLLBACK_DB=$(rollback_db_id) || die "cannot read the database. Nothing was changed"
  all=$(jq -r --arg kc "$kc" '.items[] | select((.metadata.annotations["meta.helm.sh/release-name"] as $r | $ARGS.positional | index($r)) or .metadata.name == $kc)
    | "\(.metadata.name) \(.spec.replicas)"' --args "$@" <<<"$all") || die "cannot read what runs in $NAMESPACE. Nothing was changed"
  [[ -z "$all" ]] || mapfile -t ROLLBACK_PARTS <<<"$all"
  for p in "${ROLLBACK_PARTS[@]}"; do oc -n "$NAMESPACE" scale deploy "${p% *}" --replicas=0 >/dev/null || die "could not stop ${p% *}"; done
  for p in "${ROLLBACK_PARTS[@]}"; do
    oc -n "$NAMESPACE" wait pod -l "app=${p% *}" --field-selector 'status.phase!=Failed,status.phase!=Succeeded' --for=delete --timeout=180s >/dev/null 2>&1 || true
    all=$(oc -n "$NAMESPACE" get pod -l "app=${p% *}" --field-selector 'status.phase!=Failed,status.phase!=Succeeded' -o name) && [[ -z "$all" ]] ||
      die "${p% *} did not stop, so the database was not touched"
  done
  ok "OL-Hub 4.x is stopped"
}
rollback_undo() {      # from on_exit
  (( ${#ROLLBACK_PARTS[@]} )) || return 0
  local p now ran=false
  for p in "${ROLLBACK_PARTS[@]}"; do [[ "${p#* }" == 0 ]] || ran=true; done      # false: an earlier try had stopped 4.x already
  # an interrupted load may still run in the database: end it, then look
  now=$(psql_c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = '$ROLLBACK_APP'; SELECT pg_sleep(1);" >/dev/null 2>&1; rollback_db_id 2>/dev/null)
  if [[ -n "$ROLLBACK_DB" && "$now" == "$ROLLBACK_DB" && $ran == true ]]; then
    for p in "${ROLLBACK_PARTS[@]}"; do oc -n "$NAMESPACE" scale deploy "${p% *}" --replicas="${p#* }" >/dev/null; done
    printf 'The database was not changed: OL-Hub 4.x is started again.\n' >&2
  else
    printf 'OL-Hub 4.x stays stopped: the database may hold the backup already. Run the same command again, it goes on from here.\n' >&2
  fi
  ROLLBACK_PARTS=()
}

# Helm 4 applies server-side: --force-conflicts lets the release win over manual edits. A release that Helm 3 wrote stays
# on the client-side way ("csa", or no method at all), and there Helm 4 refuses that option.
helm_ssa() {   # helm_ssa <release> -> HELM_SSA
  local m; HELM_SSA=()
  m=$(helm -n "$NAMESPACE" get metadata "$1" -o json) || die "Helm cannot read release $1"
  [[ "$(jq -r '.applyMethod // empty' <<<"$m")" != ssa ]] || HELM_SSA=(--force-conflicts)
}

# Only the schemas of the backup are replaced; in one transaction, so a failure leaves the database as it is.
# Piped, never on disk: it is the whole database as plain text. No COMMIT unless the backup was read to its end.
# transaction_timeout: pg_dump 17 writes it, PostgreSQL 14-16 does not know it.
rollback_sql() {   # rollback_sql <file> <schema>...
  local f=$1 s; shift
  printf "SET application_name = '%s';\nBEGIN; SET client_min_messages = warning; SET lock_timeout = '2min';\n" "$ROLLBACK_APP"
  for s in "$@"; do printf 'DROP SCHEMA IF EXISTS "%s" CASCADE;\n' "$s"; done
  # schema public itself is not in a backup, the tables in it are
  gzip -dc "$f" | LC_ALL=C sed -n -e 's/^CREATE TABLE public\.\([^ ]*\) (.*/DROP TABLE IF EXISTS public.\1 CASCADE;/p' \
    -e 's/^CREATE SEQUENCE public\.\([^ ;]*\).*/DROP SEQUENCE IF EXISTS public.\1 CASCADE;/p' &&
  gzip -dc "$f" | LC_ALL=C sed '1,/^SELECT pg_catalog.set_config/{/^SET transaction_timeout = /d;}' &&
  printf '\nCOMMIT;\n'
}

# ./install.sh rollback-3x <backup file>: back to the 3.x Hub, as it was when the backup was made
rollback_3x() {   # rollback_3x <file>
  local f=$1 r a schemas rels rev keep ours=()
  gzip -t "$f" 2>/dev/null && gzip -dc "$f" | tail -5 | grep -q 'PostgreSQL database dump complete' || die "$f is not a complete backup made by the upgrade (generated/backup-3x-...sql.gz)"
  mapfile -t schemas < <(gzip -dc "$f" | sed -n 's/^CREATE SCHEMA "\{0,1\}\([a-z0-9_]*\)"\{0,1\};$/\1/p')
  in_list operational "${schemas[@]}" || die "$f does not hold OL-Hub's database"
  a=$(legacy_dependents) || die "cannot read the database"
  [[ -z "$a" ]] || die "these are your own, but use OL-Hub's tables, and would be lost: ${a% }. Save their definitions (pg_dump), drop them, run this again, and create them again afterwards. Nothing was changed"
  legacy_db_reachable
  section "Back to 3.x"
  info "Namespace:  $NAMESPACE"
  info "Backup:     $(basename "$f")"
  warn "OL-Hub goes back to $(legacy_version) with the data of that backup. Everything done since the upgrade is lost:"
  warn "projects, users and settings, also in the apps. The 4.x OL-Hub and the apps are removed."
  if [[ "$ASSUME_YES" != true ]]; then
    interactive || die "this needs a terminal to confirm (or -y)"
    ask_read a "Type the name of the namespace to go back: " || true
    [[ "$a" == "$NAMESPACE" ]] || stop_here
  fi
  rels=$(releases) || exit 1
  rm -f "$GEN"/.restore.*.sql      # an earlier version of this command left the database there as plain text when it was interrupted
  for r in $(printf '%s\n' "${APP_ORDER[@]}" "${APP_ALIAS[@]}" | reverse) hub; do ! grep -qx -- "$r" <<<"$rels" || ours+=("$r"); done
  # 4.x is only stopped until the backup is loaded: when that fails, it is started again
  rollback_stop_4x "${ours[@]}"
  if ! rollback_sql "$f" "${schemas[@]}" | psql_stdin -q >/dev/null 2> >(grep -m 3 -E 'ERROR|FATAL|psql:' >&2); then
    die "the backup could not be loaded. Fix the cause and run the same command again"      # on_exit starts 4.x again
  fi
  ROLLBACK_PARTS=()
  ok "database restored"
  for r in "${ours[@]}"; do helm_remove "$r"; done
  # the files 4.x worked with: the 3.x volume was only read, and a later upgrade copies it again
  oc -n "$NAMESPACE" delete pvc ol-integration-data --ignore-not-found --timeout=120s >/dev/null
  oc -n "$NAMESPACE" annotate secret ol-hub-secrets "$LEGACY_DONE-" >/dev/null 2>&1 || true
  rev=$(releases_json | jq -r --arg r "$LEGACY_RELEASE" '.[] | select(.name == $r) | .revision')
  # brings back the Service of 3.x and starts the old Hub and Keycloak
  keep=$(mktemp -d); chmod 700 "$keep"
  legacy_save_secrets "$keep" || { rm -rf "$keep"; die "cannot read the secrets of 3.x. The database is back as it was before the upgrade; run the same command again"; }
  helm_ssa "$LEGACY_RELEASE"
  helm -n "$NAMESPACE" rollback "$LEGACY_RELEASE" "$rev" "${HELM_SSA[@]}" >/dev/null || { rm -rf "$keep"; die "helm could not start the 3.x release again (helm -n $NAMESPACE rollback $LEGACY_RELEASE $rev ${HELM_SSA[*]})"; }
  legacy_restore_secrets "$keep" || warn "the secrets of 3.x could not be set back to what they were: compare them with Helm's (oc -n $NAMESPACE get secret hub-enterprise)"
  rm -rf "$keep"
  legacy_new_db_password
  # its pods hold the older password and would try it again and again; the database is up to date already
  [[ "$LEGACY_SECRETS_SET" != true ]] || oc -n "$NAMESPACE" delete job hub-enterprise-db-migration-job --ignore-not-found --wait=false >/dev/null
  # Helm started everything at once. One after the other: the Hub of 3.x fails until its Keycloak answers
  for r in hub-enterprise-keycloak hub-enterprise; do
    [[ "$r" != hub-enterprise-keycloak || "$LEGACY_KEYCLOAK" == true ]] || continue      # OL-Hub does not use it
    ! exists_deploy "$r" || oc -n "$NAMESPACE" scale deploy "$r" --replicas=0 >/dev/null
  done
  for r in hub-enterprise-keycloak hub-enterprise; do
    [[ "$r" != hub-enterprise-keycloak || "$LEGACY_KEYCLOAK" == true ]] || continue
    ! exists_deploy "$r" || { oc -n "$NAMESPACE" scale deploy "$r" --replicas=1 >/dev/null; wait_ready "$r" "$([[ $r == hub-enterprise ]] && echo 'OL-Hub 3.x' || echo Keycloak)"; }
  done
  ok "OL-Hub 3.x is back: https://$HUB_HOST"
}
