#!/usr/bin/env bash
# Shared helpers: the app catalog and the configuration (messages and questions: lib/ui.sh).

# kubectl-style calls in files shared with the EKS installer (lib/carry.sh) - oc here
kube() { oc "$@"; }

# ---- app catalog ---------------------------------------------------------------------------------
# App names (what APPS, add and remove take; also the Helm release names) all carry the ol- prefix.
# Install order: ol-integration before the apps that call /backend when it is there, ol-dataiq-batch before ol-dataiq,
# ol-agent-runtime (in-cluster only, no Hub switch) before ol-spec, which posts its AI turns to it.
# The Hub and OL-Integration ship a built-in default tenant and its admin: their migrations seed
# auth.tenant_user_role and data_<tenant>.user_role with (tenant 4a6bfc5d..., Keycloak user 9a780e8b..., admin).
# Only the operational.tenant row + master licence are left to create (create_tenant), and the realm user
# with exactly that id (keycloak_sync). Same as a-one.
DEFAULT_TENANT_ID=4a6bfc5d-3bae-45a3-99b9-d1e255875adb
HUB_ADMIN_ID=9a780e8b-ba98-4f0c-8424-4e4cc27b1f67
HUB_ADMIN_USER=ol-hub

APP_ORDER=(ol-integration ol-dataiq-batch ol-termiq ol-dataiq ol-next ol-agent-runtime ol-spec ol-code ol-terminal ol-coreiq ol-atomiq)

# Deployment, pod label and Route are named after the app (= values "name:" in apps/<app>.yaml).
# Apps whose objects had another name before the ol- prefix: the Service ("serviceName:" - the gateway and
# other apps address it), <name>-secrets and the <name>-data PVC of an existing install keep that name.
declare -A APP_OLD_NAME=(
  [ol-dataiq]=dataiq [ol-dataiq-batch]=dataiq-batch [ol-spec]=olspec
  [ol-coreiq]=coreiq [ol-atomiq]=atomiq
)
# Every app works alone in OL-Hub, except the batch part of DataIQ. What TermIQ and DataIQ use of another app is
# switched on only while that app is installed (write_global_values: integrationUrl, dataiqBatch)
declare -A APP_DEPS=(
  [ol-dataiq-batch]="ol-dataiq"
)
# Names used before the ol- prefix (still accepted in APPS / add / remove / IMAGE_*; an install whose Helm
# release has the old name keeps that release - Helm cannot rename one, and a second release would collide)
declare -A APP_ALIAS=(
  [ol-termiq]=termiq [ol-dataiq]=dataiq [ol-dataiq-batch]=dataiq-batch
  [ol-coreiq]=coreiq [ol-atomiq]=atomiq
)
declare -A APP_FROM_ALIAS=()
for __a in "${!APP_ALIAS[@]}"; do APP_FROM_ALIAS[${APP_ALIAS[$__a]}]=$__a; done; unset __a
# Apps with their own public Route (standalone page / browser link) - hub-spa must allow them
APPS_WITH_ROUTE=(ol-code ol-terminal ol-dataiq-batch)
# Apps the Hub switches on in its shell/gateway (ol-hub chart "apps.<name>")
APPS_IN_HUB=(ol-integration ol-termiq ol-dataiq ol-next ol-spec ol-code ol-terminal ol-coreiq ol-atomiq)
# Apps that got a volume after their first release: the paths (= their persistence.mounts in apps/<app>.yaml)
# that an older install keeps in the container and lib/carry.sh moves onto the new volume once
declare -A APP_CARRY=(
  [ol-integration]="/home/ubuntu/ol-hub-tenant-artifacts /home/ubuntu/.ol"
)

# The name people know
app_name() {
  case $1 in
    ol-hub)           echo "OL-Hub" ;;
    keycloak)         echo "Keycloak" ;;
    postgres)         echo "PostgreSQL" ;;
    ol-integration)   echo "OL Integration" ;;
    ol-dataiq-batch)  echo "DataIQ batch" ;;
    ol-termiq)        echo "TermIQ" ;;
    ol-dataiq)        echo "DataIQ" ;;
    ol-next)          echo "OL Next" ;;
    ol-agent-runtime) echo "Agent runtime" ;;
    ol-spec)          echo "OL Spec" ;;
    ol-code)          echo "OL Code" ;;
    ol-terminal)      echo "OL Terminal" ;;
    ol-coreiq)        echo "CoreIQ" ;;
    ol-atomiq)        echo "AtomIQ" ;;
    *)                echo "$1" ;;
  esac
}
app_names() { local a out=""; for a in $1; do out="${out:+$out, }$(app_name "$a")"; done; printf '%s' "${out:-none}"; }

# The apps this installer has an image for (ol-agent-runtime has no public one: IMAGE_OL_AGENT_RUNTIME)
installable_apps() { local a out=""; for a in "${APP_ORDER[@]}"; do [[ -z "$(app_image "$a")" ]] || out="$out $a"; done; trim "$out"; }

# Every app on its own row, [x] for the ones that will be installed
# "4.0.6-onprem   (now 4.0.5-onprem; set in install.conf, this installer brings 4.0.5-onprem)"
declare -A BROUGHT=()   # the images of images.conf, by variable
version_note() {   # version_note <component> <image>
  local v new now="" own note=""; new=$(image_tag "$2")
  if in_list "$1" hub keycloak postgres "${INSTALLED_APPS[@]}"; then now=$(running_image "$1"); now=${now:+$(image_tag "$now")}; fi
  v=$(image_var "$1"); own=${BROUGHT[$v]:-}; own=${own:+$(image_tag "$own")}
  [[ -z "$now" || "$now" == "$new" ]] || note="now $now"
  [[ "$own" == "$new" ]] || note="${note:+$note; }set in $(basename "$CONF_FILE")${own:+, this installer brings $own}"
  echo "$new${note:+   ($note)}"
}
app_checklist() {   # app_checklist "<chosen apps>"
  local a mark
  printf '     Apps   ([x] = will be installed)\n'
  for a in $(installable_apps); do
    # shellcheck disable=SC2086
    mark="[ ]"; if in_list "$a" $1; then mark="[x]"; fi
    if [[ "$mark" == "[x]" ]]; then printf '       %s %-15s %s\n' "$mark" "$(app_name "$a")" "$(version_note "$a" "$(app_image "$a")")"
    else printf '       %s %s\n' "$mark" "$(app_name "$a")"; fi
  done
}

# The memory a component requests from the scheduler, in MB ("requests: {cpu: ..., memory: 1Gi}")
mem_request_mb() {   # mem_request_mb <values file>
  sed -n 's/^ *requests: *{.*memory: *\([0-9]*\)\([MG]\)i.*/\1 \2/p' "$1" | head -1 | { read -r n u || true; [[ "${u:-M}" == G ]] && echo $((n * 1024)) || echo "${n:-0}"; }
}
mb_to_gb() { awk -v m="$1" 'BEGIN { printf "%.1f", m / 1024 }'; }

app_obj() { echo "${APP_OLD_NAME[$1]:-$1}"; }   # prefix of the app's Service / secret names

canonical_app() { local a=${1,,}; [[ "$a" != olspec ]] || a=ol-spec; echo "${APP_FROM_ALIAS[$a]:-$a}"; }   # termiq -> ol-termiq

# Every Helm release in NAMESPACE, whatever its state (JSON). When they cannot be read, stop: "nothing is installed"
# would be a wrong answer, and a fresh install over an existing one the result.
releases_json() {
  local out e
  if snapped; then printf '%s' "$SNAP_REL"; return 0; fi
  if out=$(helm -n "$NAMESPACE" list -o json 2>/dev/null); then printf '%s' "${out:-[]}"; return 0; fi
  # a namespace that is not there yet: a normal user gets "forbidden" for it
  if ! e=$(oc get project "$NAMESPACE" -o name 2>&1) && grep -qiE 'not ?found|forbidden' <<<"$e"; then printf '[]'; return 0; fi
  e=$(helm -n "$NAMESPACE" list -o json 2>&1 >/dev/null || true)
  ! grep -qi forbidden <<<"$e" || die "your user may not read namespace $NAMESPACE. Ask your cluster administrator for the role 'edit' there (README.md > For the cluster administrator)"
  die "cannot read what is installed in $NAMESPACE: ${e:-no answer from the cluster}"
}
reverse() { local l i; mapfile -t l; for (( i = ${#l[@]} - 1; i >= 0; i-- )); do printf '%s\n' "${l[i]}"; done; }   # macOS has no tac
releases() { local j; j=$(releases_json) || exit 1; jq -r '.[].name' <<<"$j"; }

# A release that is not removed stops the command: what comes next (secrets, volumes, the database) must not go while it runs
helm_remove() {   # helm_remove <release> [timeout] [name shown]
  local out
  out=$(spin "removing ${3:-$1}" helm -n "$NAMESPACE" uninstall "$1" --wait --timeout "${2:-5m}") ||
    die "Helm could not remove ${3:-$1}: $(tail -3 <<<"$out" | tr '\n' ' '). Fix the cause and run the same command again"
  ok "removed ${3:-$1}"
}

# Apps already installed in NAMESPACE (Helm releases under the new or the old name) -> stdout, install order
installed_apps() {
  [[ -n "${NAMESPACE:-}" ]] || return 0
  local rels a; rels=$(releases) || exit 1
  for a in "${APP_ORDER[@]}"; do
    if grep -qx -- "$a" <<<"$rels" || { [[ -n "${APP_ALIAS[$a]:-}" ]] && grep -qx -- "${APP_ALIAS[$a]}" <<<"$rels"; }; then echo "$a"; fi
  done
  return 0
}

# Helm release of an app: its existing release (new or old name), else the new name
app_release() {
  local a=$1 rels; rels=$(releases) || exit 1
  if [[ -n "${APP_ALIAS[$a]:-}" ]] && ! grep -qx -- "$a" <<<"$rels" && grep -qx -- "${APP_ALIAS[$a]}" <<<"$rels"; then
    echo "${APP_ALIAS[$a]}"
  else
    echo "$a"
  fi
}

image_var() { local v=${1^^}; echo "IMAGE_${v//-/_}"; }   # ol-atomiq -> IMAGE_OL_ATOMIQ
# Image of an app: IMAGE_OL_<APP>, or the pre-prefix IMAGE_<APP> (e.g. an older install.conf override wins
# only if it is the one set there)
app_image() {
  local a=$1 v old; v=$(image_var "$a")
  if [[ -n "${APP_ALIAS[$a]:-}" ]]; then old=$(image_var "${APP_ALIAS[$a]}"); [[ -n "${!old:-}" ]] && { echo "${!old}"; return; }; fi
  echo "${!v:-}"
}
in_list()   { local x=$1; shift; local i; for i in "$@"; do [[ "$i" == "$x" ]] && return 0; done; return 1; }

# Resolve the APPS selection: validate names, add dependencies, sort into install order -> SELECTED_APPS
resolve_apps() {
  local want=() a d changed=true
  for a in $APPS; do
    if [[ -n "${APP_FROM_ALIAS[$a]:-}" ]]; then info "'$a' is now '${APP_FROM_ALIAS[$a]}'"; a=${APP_FROM_ALIAS[$a]}; fi
    in_list "$a" "${APP_ORDER[@]}" || die "Unknown app '$a'. Available: ${APP_ORDER[*]}"
    in_list "$a" "${want[@]}" || want+=("$a")
  done
  while $changed; do
    changed=false
    for a in "${want[@]}"; do
      for d in ${APP_DEPS[$a]:-}; do
        if ! in_list "$d" "${want[@]}"; then want+=("$d"); changed=true; [[ "${QUIET_RESOLVE:-false}" == true ]] || info "Adding $(app_name "$d") ($d), needed by $(app_name "$a")"; fi
      done
    done
  done
  SELECTED_APPS=()
  for a in "${APP_ORDER[@]}"; do in_list "$a" "${want[@]}" && SELECTED_APPS+=("$a"); done
  return 0
}

# ---- configuration -------------------------------------------------------------------------------
# set_conf KEY VALUE: change (or add) one line in install.conf
set_conf() {
  local key=$1 val=$2 tmp="$CONF_FILE.tmp.$$"
  [[ -f "$CONF_FILE" ]] || ( umask 077; tr -d '\r' < "$ROOT/install.conf.example" > "$CONF_FILE" )
  ( umask 077; tr -d '\r' < "$CONF_FILE" | V="$key=\"$val\"" awk -v k="$key" '
      index($0, k "=") == 1 && !done { print ENVIRON["V"]; done = 1; next }
      { print }
      END { if (!done) print ENVIRON["V"] }' > "$tmp" )
  mv "$tmp" "$CONF_FILE"
}
safe_text() { [[ "$1" != *[\"\'\$\\\`]* ]]; }   # a value that goes into install.conf, JSON and SQL

load_config() {
  # shellcheck source=/dev/null
  source "$ROOT/images.conf"
  BROUGHT=(); local b; for b in ${!IMAGE_@}; do BROUGHT[$b]=${!b}; done      # before install.conf changes any of them
  CONF_EXISTS=false
  # given for this run (DB_PASSWORD=... ./install.sh): it wins over install.conf, also over an empty line there
  local v; local -A given=()
  for v in DB_PASSWORD KEYCLOAK_CLIENT_SECRET KEYCLOAK_MANAGE; do [[ -z "${!v:-}" ]] || given[$v]=${!v}; done
  if [[ -f "$CONF_FILE" ]]; then
    # shellcheck source=/dev/null
    source <(tr -d '\r' < "$CONF_FILE"); CONF_EXISTS=true
  fi
  for v in "${!given[@]}"; do printf -v "$v" '%s' "${given[$v]}"; done
  : "${NAMESPACE:=}" "${APPS:=__unset__}" "${APPS_DOMAIN:=}" "${HUB_HOST:=}" "${KEYCLOAK_HOST:=}"
  : "${STORAGE_CLASS:=}" "${EXTRA_REDIRECT_URIS:=}" "${IMAGE_PULL_SECRET:=}"
  : "${DB_HOST:=}" "${DB_PORT:=5432}" "${DB_NAME:=postgres}" "${DB_USER:=postgres}" "${DB_PASSWORD:=}" "${DB_SSL:=false}" "${DB_SSL_CA_FILE:=}" "${DB_SSL_TRUST_SERVER:=false}" "${CPU_LIMIT:=}" "${NETWORK_POLICIES:=auto}"
  # Your own Keycloak (lib/keycloak.sh): its address up to and including /auth, and the secret of client hub-client
  : "${KEYCLOAK_URL:=}" "${KEYCLOAK_INTERNAL_URL:=}" "${KEYCLOAK_CLIENT_SECRET:=}" "${KEYCLOAK_CA:=}"
  : "${KEYCLOAK_MANAGE:=auto}" "${UPGRADE_BACKUP:=true}" "${CHECK_ROOM:=true}"
  : "${IMAGE_PULL_POLICY:=Always}" "${IMAGE_REGISTRY:=}"
  [[ -z "$NAMESPACE_OPT" ]] || NAMESPACE=$NAMESPACE_OPT
  if [[ -n "$IMAGE_REGISTRY" ]]; then   # a mirror of public.ecr.aws, for clusters without internet
    IMAGE_REGISTRY=${IMAGE_REGISTRY%/}
    for v in ${!IMAGE_@}; do [[ "${!v}" != public.ecr.aws/* ]] || printf -v "$v" '%s' "$IMAGE_REGISTRY/${!v#public.ecr.aws/}"; done
  fi
  # Who owns RBAC once OL-Integration is attached (README, integration_rbac): auto = from the IMAGE_HUB tag,
  # legacy = OL-Integration's data_<tenant> (Hub 4.0.3 and earlier), hub = the Hub (Hub 4.0.4 and later)
  : "${OL_INTEGRATION_RBAC:=auto}"
  : "${MASTER_LICENSE_FILE:=}" "${TENANT_ORGANIZATION:=OpenLegacy}" "${TENANT_CONTACT:=}" "${TENANT_ID:=}" "${HUB_ADMIN_EMAIL=admin@openlegacy.com}"
  CONF_TENANT_ID=$TENANT_ID   # read_tenant() overwrites TENANT_ID with what it finds in the database
  if [[ -n "$DB_SSL_CA_FILE" && "$DB_SSL_CA_FILE" != /* ]]; then
    DB_SSL_CA_FILE="$(cd "$(dirname "$CONF_FILE")" 2>/dev/null && pwd)/${DB_SSL_CA_FILE#./}"
  fi
  if [[ -n "$KEYCLOAK_CA" && "$KEYCLOAK_CA" != /* ]]; then
    KEYCLOAK_CA="$(cd "$(dirname "$CONF_FILE")" 2>/dev/null && pwd)/${KEYCLOAK_CA#./}"
  fi
  if [[ -n "$MASTER_LICENSE_FILE" && "$MASTER_LICENSE_FILE" != /* ]]; then
    MASTER_LICENSE_FILE="$(cd "$(dirname "$CONF_FILE")" 2>/dev/null && pwd)/${MASTER_LICENSE_FILE#./}"
  fi
  [[ "$TENANT_ORGANIZATION$TENANT_CONTACT" != *'$'* ]] || die "TENANT_ORGANIZATION / TENANT_CONTACT must not contain '\$'"
  in_list "$OL_INTEGRATION_RBAC" auto legacy hub ||
    die "OL_INTEGRATION_RBAC must be auto, legacy (OL-Hub 4.0.3 and earlier) or hub (OL-Hub 4.0.4 and later)"
  in_list "$DB_SSL" true false || die "DB_SSL must be true or false"
  in_list "$DB_SSL_TRUST_SERVER" true false || die "DB_SSL_TRUST_SERVER must be true or false"
  in_list "$UPGRADE_BACKUP" true false || die "UPGRADE_BACKUP must be true or false"
  in_list "$CHECK_ROOM" true false || die "CHECK_ROOM must be true or false"
  in_list "$KEYCLOAK_MANAGE" auto true false || die "KEYCLOAK_MANAGE must be auto, true or false"
  # add/remove pass their own app list; it wins over APPS from install.conf
  [[ -n "${APPS_OVERRIDE+x}" ]] && APPS=$APPS_OVERRIDE
  return 0
}

# The database an install uses is fixed once it exists (secret ol-db): a changed or lost DB_HOST in install.conf must
# not start a second, empty one beside it
installed_database() {
  local h; h=$(secret_value ol-db OL_DB_HOST)
  [[ -n "$h" ]] && exists_deploy ol-hub || return 0
  if [[ -n "$DB_HOST" && "$DB_HOST" != "$h" ]]; then
    die "$NAMESPACE uses database $h, but $(basename "$CONF_FILE") says DB_HOST=$DB_HOST. Moving to another database is not something a re-run can do: put DB_HOST=$h back"
  fi
  DB_HOST=$h; DB_PORT=$(secret_value ol-db OL_DB_PORT); DB_NAME=$(secret_value ol-db OL_DB_NAME); DB_USER=$(secret_value ol-db OL_DB_USER)
}

# Everything that follows from the settings and from what the namespace already holds
finalize_config() {
  [[ -n "$NAMESPACE" ]] || die "NAMESPACE is not set: run ./install.sh in a terminal, or set it in $(basename "$CONF_FILE")"
  [[ "$NAMESPACE" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "NAMESPACE '$NAMESPACE' is not a valid name (small letters, digits and -)"
  if [[ -n "$MASTER_LICENSE_FILE" && ! -f "$MASTER_LICENSE_FILE" ]] && in_list "$CMD" install create-tenant activate-license; then
    die "MASTER_LICENSE_FILE '$MASTER_LICENSE_FILE' not found"
  fi
  # Apps already installed always stay selected: a re-run never switches an installed app off in the Hub
  # (use ./install.sh remove <app> for that)
  snapped || snapshot_on
  releases_json >/dev/null      # stops here, once, when the namespace cannot be read
  mapfile -t INSTALLED_APPS < <(installed_apps)
  [[ "$APPS" != __unset__ ]] || APPS=""
  detect_legacy
  installed_database
  [[ "$LEGACY" != pending ]] || APPS="$APPS ol-integration"   # it takes over the projects and the roles: without it every user, admins too, is a plain member
  APPS="$APPS ${INSTALLED_APPS[*]}"
  resolve_apps

  DB_MODE=bundled
  if [[ -n "$DB_HOST" && "$DB_HOST" != hub-enterprise-postgres ]]; then DB_MODE=external; fi
  if [[ "$LEGACY" != no ]]; then legacy_settings; fi
  if [[ "$DB_MODE" == external ]]; then
    BUNDLED_DB=false
    if [[ "$DB_SSL_TRUST_SERVER" == true ]]; then
      [[ "$DB_SSL" == true ]] || die "DB_SSL_TRUST_SERVER=true needs DB_SSL=true"
      [[ -z "$DB_SSL_CA_FILE" ]] || die "DB_SSL_CA_FILE and DB_SSL_TRUST_SERVER=true are both set: keep one. The CA file is the safer one"
    fi
    if [[ -n "$DB_SSL_CA_FILE" ]]; then
      [[ "$DB_SSL" == true ]] || die "DB_SSL_CA_FILE is set, but DB_SSL is not true"
      in_list "$CMD" install add upgrade || DB_SSL_CA_FILE=""      # the others use what the namespace has
      [[ -z "$DB_SSL_CA_FILE" ]] || ca_file_ok "$DB_SSL_CA_FILE" || die "DB_SSL_CA_FILE: $CA_ERR"
    fi
    [[ -n "$DB_PASSWORD" || -n "$(secret_value ol-db OL_DB_PASSWORD)" || "$DRY_RUN" == true ]] ||
      die "DB_PASSWORD is required with an external DB_HOST (install.conf, or the environment)"
  else
    BUNDLED_DB=true; DB_HOST=hub-enterprise-postgres
    [[ "$DB_SSL" != true ]] || die "DB_SSL=true is for an external database (DB_HOST)"
  fi
  derive_hosts
  derive_keycloak
  in_list "$CMD" status logs credentials check-keycloak menu || snapshot_off      # these only look
}

derive_hosts() {
  if [[ -z "$APPS_DOMAIN" ]]; then
    APPS_DOMAIN=$SNAP_DOMAIN
    [[ -n "$APPS_DOMAIN" ]] || APPS_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null || true)
    # a normal user may not read that: ask for a Route without a host (nothing is created), the cluster fills it in
    [[ -n "$APPS_DOMAIN" ]] || APPS_DOMAIN=$(oc -n "$NAMESPACE" create route edge ol-domain --service=ol-domain --port=80 \
      --dry-run=server -o jsonpath='{.spec.host}' 2>/dev/null | sed -n "s/^ol-domain-$NAMESPACE\\.//p" || true)
    if [[ -z "$APPS_DOMAIN" ]] && interactive; then
      ask APPS_DOMAIN "Domain of the cluster's Routes (your user may not read it), e.g. apps.cluster.example.com" ""
      [[ ! "$APPS_DOMAIN" =~ ^[a-z0-9.-]+$ ]] || set_conf APPS_DOMAIN "$APPS_DOMAIN"
    fi
    [[ "$APPS_DOMAIN" =~ ^[a-z0-9.-]+$ ]] || die "your user may not read the domain of the cluster's Routes. Ask your cluster administrator, and set APPS_DOMAIN=apps.<...> in $(basename "$CONF_FILE")"
  fi
  : "${HUB_HOST:=ol-hub-${NAMESPACE}.${APPS_DOMAIN}}"
  : "${KEYCLOAK_HOST:=keycloak-${NAMESPACE}.${APPS_DOMAIN}}"
  declare -gA APP_HOST=()
  local a
  for a in "${APPS_WITH_ROUTE[@]}"; do APP_HOST[$a]="${a}-${NAMESPACE}.${APPS_DOMAIN}"; done
}

# ---- who answers RBAC with OL-Integration attached ---------------------------------------------------
# legacy - Hub 4.0.3 and earlier: OL-Integration's data_<tenant> schemas are the authority; the Hub refuses to start
#          attached with anything but OL_RBAC_READ_SOURCE / OL_RBAC_WRITE_SOURCE = legacy.
# hub    - Hub 4.0.4 and later (HUB-38, HUB-138): the Hub is the authority. It refuses to start attached unless both
#          sources are hub, OL_GROUP_EVENTS_ENABLED=true and OL_RBAC_APP_KEYS binds ol-integration to the key
#          OL-Integration sends as OL_RBAC_APP_KEY (ensure_integration_app_key). OL-Integration 4.0.5 and later refuse
#          to start without that key.
# OL_INTEGRATION_RBAC=auto reads the version from the IMAGE_HUB tag; a tag without x.y.z counts as a current Hub.
image_version() {   # image_version <image> -> "4 0 4", or nothing
  local tag=${1##*/}
  [[ "$tag" == *:* ]] || return 0
  tag=${tag#*:}
  [[ "$tag" =~ ([0-9]+)\.([0-9]+)\.([0-9]+) ]] && echo "${BASH_REMATCH[1]} ${BASH_REMATCH[2]} ${BASH_REMATCH[3]}"
  return 0
}
rbac_of_version() {   # "4 0 4" -> hub | legacy (empty -> hub)
  [[ -n "$1" ]] || { echo hub; return; }
  local a b c; read -r a b c <<<"$1"
  if (( a > 4 || (a == 4 && (b > 0 || c >= 4)) )); then echo hub; else echo legacy; fi
}
integration_rbac() {
  case "$OL_INTEGRATION_RBAC" in
    legacy|hub) echo "$OL_INTEGRATION_RBAC" ;;
    *) rbac_of_version "$(image_version "$IMAGE_HUB")" ;;
  esac
}
# CoreIQ's own posture. It must also work without OL-Integration, and OL-Hub 4.0.4 and 4.0.5 open the internal
# port CoreIQ registers its resource types on only with OL-Integration attached (4.0.6 and later always do, HUB-182).
# Without that port CoreIQ refuses every catalog and admin call with 503, so there it runs standalone.
# A tag with no x.y.z (latest, a digest, a build hash) leaves it standalone too: a wrong guess for OL-Integration
# stops OL-Hub at boot, so it is loud; a wrong guess here is not. OL_INTEGRATION_RBAC=hub opts in.
# Reads SELECTED_APPS: everything installed after this run, so remove sets it to what stays before asking.
coreiq_rbac() {
  local v a b c
  [[ "$OL_INTEGRATION_RBAC" != legacy ]] || { echo legacy; return 0; }
  v=$(image_version "$IMAGE_HUB")
  if [[ -z "$v" ]]; then
    if [[ "$OL_INTEGRATION_RBAC" == hub ]]; then echo hub; else echo legacy; fi
  elif ! in_list ol-integration "${SELECTED_APPS[@]:-}"; then
    read -r a b c <<<"$v"
    if (( a > 4 || (a == 4 && (b > 0 || c >= 6)) )); then echo hub; else echo legacy; fi
  elif [[ "$OL_INTEGRATION_RBAC" == hub ]]; then echo hub
  else rbac_of_version "$v"; fi
}
report_integration_rbac() {   # one line, and a warning when OL-Integration's image is from the other side of 4.0.4
  local rbac oli how
  rbac=$(integration_rbac)
  if [[ "$OL_INTEGRATION_RBAC" == auto ]]; then how="from IMAGE_HUB ${IMAGE_HUB##*/}"; else how="OL_INTEGRATION_RBAC"; fi
  info "OL-Integration RBAC: $rbac ($how)"
  oli=$(image_version "${IMAGE_OL_INTEGRATION:-}")
  if [[ -n "$oli" && "$(rbac_of_version "$oli")" != "$rbac" ]]; then
    warn "IMAGE_OL_INTEGRATION ${IMAGE_OL_INTEGRATION##*/} expects RBAC $(rbac_of_version "$oli"), but OL-Hub uses $rbac: use an OL-Hub and an OL-Integration of the same release (both 4.0.3 or earlier, or both 4.0.4 or later)"
  fi
  in_list ol-coreiq "${SELECTED_APPS[@]:-}" || return 0
  if [[ "$(coreiq_rbac)" == "$rbac" ]]; then
    [[ "$rbac" == legacy || -n "$(image_version "$IMAGE_HUB")" ]] || in_list ol-integration "${SELECTED_APPS[@]:-}" ||
      warn "OL_INTEGRATION_RBAC=hub without OL-Integration needs OL-Hub 4.0.6 or later: on an earlier one CoreIQ answers 503"
  elif [[ -n "$(image_version "$IMAGE_HUB")" ]]; then
    info "CoreIQ RBAC: standalone (before 4.0.6, OL-Hub answers CoreIQ only with OL-Integration installed)"
  else
    warn "IMAGE_HUB ${IMAGE_HUB##*/} has no x.y.z version, so CoreIQ stays standalone and hub-only RBAC gets no CoreIQ resource types: set OL_INTEGRATION_RBAC=hub to turn it on"
  fi
}
