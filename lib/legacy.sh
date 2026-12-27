#!/usr/bin/env bash
# Upgrade of a 3.x install (one Helm release of chart hub-enterprise: Hub + Keycloak + PostgreSQL) to 4.x, in place.
#
# What stays as it is, inside the old release: PostgreSQL with its volume, Keycloak with its realm, the Hub's Route
# (address and certificate). What changes: the old Hub Deployment is scaled to 0, the 4.x Hub answers behind the
# same Service name "hub-enterprise", and OL-Integration (the designer and the APIs, part of the Hub in 3.x) is added
# with the files of the old Hub. The old release must therefore stay: never `helm uninstall` it.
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
    die "release '$LEGACY_RELEASE' in $NAMESPACE is a 3.x Hub, but its secret 'hub-enterprise' is not there (another release name?). Contact OpenLegacy before upgrading it"
  LEGACY=pending; LEGACY_ALIAS=true
  [[ -z "$(secret_note ol-hub-secrets "$LEGACY_DONE")" ]] || LEGACY=done
}

legacy_value() { secret_value hub-enterprise "$1"; }
url_host() { local h=${1#*://}; printf '%s' "${h%%/*}"; }

# The addresses, database and Keycloak of the 3.x install win over the installer's defaults, never over install.conf
legacy_settings() {
  local h r
  h=$(legacy_value KEYCLOAK_MANAGEMENT_CLIENT_ID)
  [[ -z "$h" || "$h" == hub-client ]] || die "the 3.x Hub uses Keycloak client '$h' instead of hub-client: 4.x expects hub-client. Contact OpenLegacy before upgrading"
  if exists_deploy hub-enterprise-postgres; then
    LEGACY_POSTGRES=true; DB_MODE=bundled
    DB_NAME=$(legacy_value OL_DB_NAME); DB_USER=$(legacy_value OL_DB_USER); DB_PORT=5432
    : "${DB_NAME:=postgres}" "${DB_USER:=postgres}"
  else
    DB_MODE=external
    DB_HOST=$(legacy_value OL_DB_HOST); DB_PORT=$(legacy_value OL_DB_PORT)
    DB_NAME=$(legacy_value OL_DB_NAME); DB_USER=$(legacy_value OL_DB_USER); DB_PASSWORD=$(legacy_value OL_DB_PASSWORD)
    : "${DB_PORT:=5432}" "${DB_NAME:=postgres}" "${DB_USER:=postgres}"
    [[ "$(legacy_value OL_DB_FORCE_SSL)" != true ]] || DB_SSL=true
    [[ -n "$DB_HOST" ]] || die "cannot read the database address of the 3.x install (secret hub-enterprise, OL_DB_HOST)"
  fi

  # an install that is (partly) upgraded keeps the addresses it was given then
  local now; now=$(hub_values)
  if [[ -z "$KEYCLOAK_URL" ]]; then
    h=$(url_host "$(legacy_value AUTH_DOMAIN)")
    if exists_deploy hub-enterprise-keycloak; then
      LEGACY_KEYCLOAK=true
      : "${KEYCLOAK_HOST:=$(jq -r '.global.keycloakHost // empty' <<<"$now")}"
      [[ -n "$KEYCLOAK_HOST" ]] || KEYCLOAK_HOST=$(legacy_host Keycloak "$h" hub-enterprise-keycloak /auth/realms/ol-hub)
    else
      [[ -n "$h" ]] || die "cannot read the Keycloak address of the 3.x install (secret hub-enterprise, AUTH_DOMAIN). Set KEYCLOAK_URL"
      KEYCLOAK_URL="https://$h/auth"
    fi
  fi

  # the Hub's address. Its Route keeps working, because the new Hub takes over the Service behind it
  : "${HUB_HOST:=$(jq -r '.global.hubHost // empty' <<<"$now")}"
  [[ -n "$HUB_HOST" ]] || HUB_HOST=$(legacy_host "The Hub" "$(url_host "$(legacy_value OL_HUB_URL)")" hub-enterprise /health)
  LEGACY_ROUTE=$(legacy_routes hub-enterprise | awk -v h="$HUB_HOST" '$2 == h {print $1; exit}')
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
  info "Found:      OpenLegacy Hub 3.x ($(legacy_version), Helm release $LEGACY_RELEASE)"
  info "This run upgrades it to $(image_tag "$IMAGE_HUB"):"
  echo "             1. Stop the old Hub. The Hub does not answer from here until step 4 is done"
  if [[ "$UPGRADE_BACKUP" == true ]]; then echo "             2. Back up the database to a file in generated/"
  else echo "             2. (no database backup: UPGRADE_BACKUP=false)"; fi
  echo "             3. Copy its files, update the database"
  echo "             4. Start the new Hub at the same address, then the apps"
  if [[ "$KC_MODE" == existing ]]; then
    info "Not changed: Keycloak (realm, users, sign-in), PostgreSQL, the licence, the encryption keys, the API keys"
  else
    info "Not changed: your Keycloak, the licence, the encryption keys, the API keys"
  fi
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
  if ! db_dump "$f" || ! gzip -t "$f" 2>/dev/null || ! gzip -dc "$f" | tail -5 | grep -q 'PostgreSQL database dump complete'; then
    rm -f "$f"; die "the database backup failed. Fix the cause, or make your own backup and set UPGRADE_BACKUP=false"
  fi
  ok "database backup: ${f#"$ROOT"/} ($(du -h "$f" | cut -f1))"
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
  # what an administrator added to the old Hub and 4.x does not get by itself
  k=$(jq -r '{OL_TOKEN_REVOCATION_ENABLED:"false", OL_PREMIUM_CLASSIFICATION_MODE:"ENFORCE", OL_FLOW_TEST_CASE_HISTORY_LIMIT:""} as $default
      | .data | to_entries[] | select($default[.key] == null or (.value | @base64d) != $default[.key]) | .key' "$tmp/old.json" \
    | grep -vxE 'AUTH_DOMAIN|BACKOFFICE_IAM_URL|HUB_IAM_URL|JAEGER_.*|KEYCLOAK_BASE_URL|KEYCLOAK_MANAGEMENT_CLIENT_(ID|SECRET)|OL_DB_(HOST|NAME|PASSWORD|PORT|USER|TYPE|FORCE_SSL)|OL_HUB_(ENCRYPT_SECRET|PK_API_KEY_SIGN|URL|REGION|DB_ENCRYPTION_SECRET)|OL_SCREEN_PORT|HUB_ENVIRONMENT_NAME' | tr '\n' ' ' || true)
  [[ -z "${k// /}" ]] || info "Settings of the old Hub that you changed and 4.x does not take over: $k"
  rm -rf "$tmp"
}

LEGACY_STOPPED=false; LEGACY_REPLICAS=1     # on_exit starts it again while the database is still 3.x
legacy_stop_hub() {
  LEGACY_REPLICAS=$(oc -n "$NAMESPACE" get deploy hub-enterprise -o jsonpath='{.spec.replicas}' 2>/dev/null || true)
  [[ "${LEGACY_REPLICAS:-0}" != 0 ]] || { info "the old Hub is stopped"; return 0; }
  LEGACY_STOPPED=true
  oc -n "$NAMESPACE" scale deploy hub-enterprise --replicas=0 >/dev/null || die "could not stop the old Hub"
  oc -n "$NAMESPACE" wait pod -l app=hub-enterprise --for=delete --timeout=180s >/dev/null 2>&1 || true
  ok "the old Hub is stopped"
}

# Projects, generated services and uploads: volume hub-enterprise -> the volume of OL-Integration. The old volume is
# only read. A pod with both volumes copies them before OL-Integration starts for the first time.
legacy_copy_files() {
  local pod=ol-copy-files-$$ size class spec out
  oc -n "$NAMESPACE" get pvc hub-enterprise >/dev/null 2>&1 || { info "the old Hub has no file volume"; return 0; }
  if ! oc -n "$NAMESPACE" get pvc ol-integration-data >/dev/null 2>&1; then
    # the volume the ol-integration release would create, at least as large as the old one; Helm adopts it
    size=$(oc -n "$NAMESPACE" get pvc hub-enterprise -o json | jq -r '.status.capacity.storage // .spec.resources.requests.storage')
    (( $(quantity_mb "$size") > 10240 )) || size=10Gi
    class=${STORAGE_CLASS:-$(oc -n "$NAMESPACE" get pvc hub-enterprise -o jsonpath='{.spec.storageClassName}')}
    jq -n --arg s "$size" --arg c "$class" --arg ns "$NAMESPACE" '{apiVersion:"v1",kind:"PersistentVolumeClaim",
      metadata:{name:"ol-integration-data",labels:{app:"ol-integration","app.kubernetes.io/managed-by":"Helm"},
        annotations:{"helm.sh/resource-policy":"keep","meta.helm.sh/release-name":"ol-integration","meta.helm.sh/release-namespace":$ns}},
      spec:({accessModes:["ReadWriteOnce"],resources:{requests:{storage:$s}}} + (if $c=="" then {} else {storageClassName:$c} end))}' \
      | oc -n "$NAMESPACE" create -f - >/dev/null || die "could not create the volume of OL-Integration"
  fi
  # shellcheck disable=SC2016
  spec=$(jq -n --arg n "$pod" --arg img "$IMAGE_POSTGRES" --arg ps "$IMAGE_PULL_SECRET" --arg cpu "$(cpu_limit)" --arg cmd '
      set -eo pipefail; shopt -s globstar dotglob nullglob
      count() { local n=0 f; for f in "$1"/**; do if [ -f "$f" ] && [ ! -L "$f" ]; then n=$((n+1)); fi; done; echo $n; }
      # copied completely once (marker beside the folder): never again, the files there are the current ones
      if [ ! -e /new/.artifacts-from-3x ]; then
        mkdir -p /new/artifacts
        tar -C /old --exclude=./lost+found -cf - . | tar -C /new/artifacts --no-same-owner -xf -
        o=$(count /old); n=$(count /new/artifacts); [ "$n" -ge "$o" ] || { echo "only $n of $o files copied"; exit 1; }
        date > /new/.artifacts-from-3x
      else o=$(count /old); n=$o; fi
      echo "FILES $o $n $(count /lib3x)"' '{
    apiVersion:"v1",kind:"Pod",metadata:{name:$n,labels:{app:"ol-copy-files"}},
    spec:{restartPolicy:"Never",automountServiceAccountToken:false,activeDeadlineSeconds:7200,imagePullSecrets:(if $ps=="" then [] else [{name:$ps}] end),
      securityContext:{runAsNonRoot:true,seccompProfile:{type:"RuntimeDefault"}},
      containers:[{name:"copy",image:$img,command:["bash","-c",$cmd],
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
  [[ "$phase" == Succeeded && "$out" =~ FILES\ ([0-9]+)\ ([0-9]+)\ ([0-9]+) ]] || die "the files of the old Hub could not be copied ($phase): $out"
  (( BASH_REMATCH[2] >= BASH_REMATCH[1] )) || die "only ${BASH_REMATCH[2]} of ${BASH_REMATCH[1]} files were copied"
  ok "files of the old Hub: ${BASH_REMATCH[1]} copied to OL-Integration"
  (( BASH_REMATCH[3] == 0 )) || warn "the old Hub has ${BASH_REMATCH[3]} file(s) in its library folder (/usr/app/lib, volume hub-enterprise-lib: your own JDBC drivers?). They are not copied: ask OpenLegacy how to add them to OL-Integration"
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

legacy_mark_done() {
  oc -n "$NAMESPACE" annotate secret ol-hub-secrets "$LEGACY_DONE=$(date -u +%Y-%m-%dT%H:%M:%SZ)" --overwrite >/dev/null
  LEGACY=done
  ok "upgraded from 3.x"
  info "Keep the Helm release '$LEGACY_RELEASE': it still holds $(legacy_holds). Do not uninstall it"
}
legacy_holds() {
  local x=()
  [[ "$LEGACY_POSTGRES" == true ]] && x+=("PostgreSQL"); [[ "$LEGACY_KEYCLOAK" == true ]] && x+=("Keycloak"); [[ -n "$LEGACY_ROUTE" ]] && x+=("the Hub's Route")
  local IFS=,; local s="${x[*]:-the old settings}"; printf '%s' "${s//,/, }"
}

# ./install.sh rollback-3x <backup file>: back to the 3.x Hub, as it was when the backup was made
rollback_3x() {   # rollback_3x <file>
  local f=$1 r a s schemas rels rev
  gzip -t "$f" 2>/dev/null && gzip -dc "$f" | tail -5 | grep -q 'PostgreSQL database dump complete' || die "$f is not a complete backup made by the upgrade (generated/backup-3x-...sql.gz)"
  mapfile -t schemas < <(gzip -dc "$f" | sed -n 's/^CREATE SCHEMA "\{0,1\}\([a-z0-9_]*\)"\{0,1\};$/\1/p')
  in_list operational "${schemas[@]}" || die "$f does not hold the Hub's database"
  section "Back to 3.x"
  info "Namespace:  $NAMESPACE"
  info "Backup:     $(basename "$f")"
  warn "The Hub goes back to $(legacy_version) with the data of that backup. Everything done since the upgrade is lost:"
  warn "projects, users and settings, also in the apps. The 4.x Hub and the apps are removed."
  if [[ "$ASSUME_YES" != true ]]; then
    interactive || die "this needs a terminal to confirm (or -y)"
    ask_read a "Type the name of the namespace to go back: " || true
    [[ "$a" == "$NAMESPACE" ]] || stop_here
  fi
  rels=$(releases) || exit 1
  for r in $(printf '%s\n' "${APP_ORDER[@]}" "${APP_ALIAS[@]}" | tac) hub; do
    ! grep -qx -- "$r" <<<"$rels" || { spin "removing $r" helm -n "$NAMESPACE" uninstall "$r" --wait --timeout 5m >/dev/null && ok "removed $r"; }
  done
  if [[ "$LEGACY_KEYCLOAK" == true ]]; then
    oc -n "$NAMESPACE" scale deploy hub-enterprise-keycloak --replicas=0 >/dev/null
    oc -n "$NAMESPACE" wait pod -l app=hub-enterprise-keycloak --for=delete --timeout=180s >/dev/null 2>&1 || true
  fi
  # only the schemas of the backup are replaced; in one transaction, so a failure leaves the database as it is
  { echo 'BEGIN; SET client_min_messages = warning;'
    for s in "${schemas[@]}"; do printf 'DROP SCHEMA IF EXISTS "%s" CASCADE;\n' "$s"; done
    # schema public itself is not in a backup, the tables in it are
    gzip -dc "$f" | sed -n -e 's/^CREATE TABLE public\.\([^ ]*\) (.*/DROP TABLE IF EXISTS public.\1 CASCADE;/p' \
      -e 's/^CREATE SEQUENCE public\.\([^ ;]*\).*/DROP SEQUENCE IF EXISTS public.\1 CASCADE;/p'
    gzip -dc "$f"
    printf '\nCOMMIT;\n'; } > "$GEN/.restore.$$.sql"
  if ! psql_stdin -q < "$GEN/.restore.$$.sql" >/dev/null 2> >(grep -m 3 -E 'ERROR|FATAL|psql:' >&2); then
    : > "$GEN/.restore.$$.sql"
    die "the backup could not be loaded; the database is unchanged. Fix the cause and run the same command again"
  fi
  : > "$GEN/.restore.$$.sql"
  ok "database restored"
  # the files 4.x worked with: the 3.x volume was only read, and a later upgrade copies it again
  oc -n "$NAMESPACE" delete pvc ol-integration-data --ignore-not-found --timeout=120s >/dev/null
  oc -n "$NAMESPACE" annotate secret ol-hub-secrets "$LEGACY_DONE-" >/dev/null 2>&1 || true
  rev=$(releases_json | jq -r --arg r "$LEGACY_RELEASE" '.[] | select(.name == $r) | .revision')
  # brings back the Service of 3.x and starts the old Hub and Keycloak
  helm -n "$NAMESPACE" rollback "$LEGACY_RELEASE" "$rev" --force-conflicts >/dev/null || die "helm could not start the 3.x release again (helm -n $NAMESPACE rollback $LEGACY_RELEASE $rev --force-conflicts)"
  for r in hub-enterprise-keycloak hub-enterprise; do
    ! exists_deploy "$r" || { oc -n "$NAMESPACE" scale deploy "$r" --replicas=1 >/dev/null; wait_ready "$r" "$([[ $r == hub-enterprise ]] && echo 'OpenLegacy Hub 3.x' || echo Keycloak)"; }
  done
  ok "OpenLegacy Hub 3.x is back: https://$HUB_HOST"
}
