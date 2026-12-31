#!/usr/bin/env bash
# OpenLegacy Hub on OpenShift - installer and day-to-day tool.
# ./install.sh help  lists every command (see show_help below).
#
# Install order: secrets -> postgres 17 (+ schema keycloak) -> keycloak (realm ol-hub) -> hub (migration) -> tenant row ->
#                sign-in settings (admin user ol-hub + its tenant role) -> licence -> optional apps -> hub again with
#                the apps switched on. An external database (DB_HOST) or Keycloak (KEYCLOAK_URL) takes the place of ours.
# Upgrade of a 3.x install in the same namespace: lib/legacy.sh.
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
(( BASH_VERSINFO[0] >= 4 )) || { echo "bash 4 or newer is required (macOS: brew install bash)" >&2; exit 1; }
set -euo pipefail

CALLER_DIR=$PWD
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CONF_FILE="$ROOT/install.conf"; GEN="$ROOT/generated"; GLOBAL="$GEN/global-values.yaml"
ASSUME_YES=false; DRY_RUN=false; PURGE=false; CMD=""; CMD_ARGS=(); NAMESPACE_OPT=""
HELM_TIMEOUT=${HELM_TIMEOUT:-15m}
SELECTED_APPS=(); INSTALLED_APPS=(); BUNDLED_DB=true

for __f in windows ui common cluster secrets db keycloak tenant legacy carry credentials picklist menu; do
  # shellcheck source=/dev/null
  source "$ROOT/lib/$__f.sh"
done; unset __f

show_help() {
  cat <<TXT
${C_BOLD}OL-Hub on OpenShift${C_RESET} - install and run OL-Hub in one namespace of a cluster.

${C_BOLD}Usage:${C_RESET}  ./install.sh [command] [options]        (first log in: oc login <cluster>)

${C_BOLD}Start here${C_RESET}
  (no command)        A menu of everything below; choose by number.

${C_BOLD}Install${C_RESET}
  install             Install. Run again to apply changed settings, upgrade or repair.
                      The first time it asks a few questions and saves the answers in install.conf.
                      In a namespace with OL-Hub 3.x it upgrades that OL-Hub and keeps its data.
  add APP...          Add apps, e.g.:  add ol-next ol-coreiq
  remove APP...       Remove apps (data kept). With --purge their data is deleted too.
  activate-license F  Add or replace the master licence, e.g.:  activate-license master-license.jwt

${C_BOLD}Every day${C_RESET}
  status              Is everything running and answering? Licence, addresses.
  credentials         Passwords and addresses; save them in an encrypted file.
  stop | start        Stop everything (data kept) / start it again.
  restart [PART]      Restart everything, or one part, e.g.:  restart ol-hub
  logs [PART]         Watch the logs (Ctrl+C stops), e.g.:  logs ol-hub

${C_BOLD}Your own Keycloak or PostgreSQL${C_RESET}  (KEYCLOAK_URL, DB_HOST in install.conf)
  check-keycloak      Does Keycloak have every setting OL-Hub needs? Changes nothing. Also before an upgrade.
  keycloak-realm      Write the realm file to import into your own Keycloak.
  sync-keycloak       Re-apply the sign-in settings of the Keycloak this installer runs.

${C_BOLD}Other${C_RESET}
  rollback-3x FILE    After an upgrade from 3.x: go back, with the backup the upgrade made.
  list-images         The images and tags this install uses. Or only for: list-images <app>...
  mirror-images       Copy them into your own registry, IMAGE_REGISTRY (cluster without internet).
  set-secret APP K=V  Set one key of an app's secret and restart the app.
  uninstall           Remove OL-Hub and the apps. The data is kept; install brings it back.
  uninstall --purge   Remove everything (ALL data and passwords in the namespace) and start over.
  help                This list.

${C_BOLD}Options${C_RESET}
  -y                  Answer "yes" to every question (for scripts; needs install.conf).
  -c FILE             Use another settings file instead of install.conf.
  -n NAMESPACE        Use this namespace instead of the one in install.conf.
  --dry-run           With install / add / remove: only write the manifests to generated/.
  --purge             With remove / uninstall: delete the data too.

Apps: $(installable_apps)
TXT
}

while (( $# )); do
  case $1 in
    -c) [[ -n "${2:-}" ]] || die "-c needs a file"; CONF_FILE=$(abs_path "$2") || die "-c $2: no such folder"; shift ;;
    -n) [[ -n "${2:-}" ]] || die "-n needs a namespace"; NAMESPACE_OPT=$2; shift ;;
    -y|--yes) ASSUME_YES=true ;;
    --dry-run) DRY_RUN=true ;;
    --purge) PURGE=true ;;
    -h|--help) CMD=help ;;
    -*) die "Unknown option '$1' (./install.sh help)" ;;
    *) if [[ -z "$CMD" ]]; then CMD=$1; else CMD_ARGS+=("$1"); fi ;;
  esac
  shift
done
[[ "$CMD" != upgrade ]] || CMD=install
NS_OPT=${NAMESPACE_OPT:+ -n $NAMESPACE_OPT}      # for the commands that messages name

STEP=0; STEPS=0
step() { STEP=$((STEP + 1)); section "$STEP/$STEPS $*"; }

# require_api <api-group> <resource> <message when missing>: the resource is served, through API discovery.
# Retried, and its error shown: discovery fails as a whole for a moment when any aggregated API (metrics-server,
# KEDA, ...) is restarting, and read with its error hidden that was indistinguishable from the resource missing.
require_api() {
  local group=$1 res=$2 missing=$3 i out=""
  for i in 1 2 3 4 5; do
    # a partial discovery failure still lists the groups that answered, so the resource can be there with an error
    out=$(oc api-resources --api-group="$group" -o name 2>&1) || true
    grep -q "^$res\." <<<"$out" && return 0
    (( i < 5 )) && sleep 3
  done
  out=$(grep -v "\.$group\$" <<<"$out" | tail -n 3 | tr '\n' ' ')
  if [[ -n "${out// /}" ]]; then
    die "Cannot tell whether the cluster serves $res.$group: API discovery failed 5 times: $out"
  fi
  die "$missing"
}

tools_present() {
  need oc "Download it from your cluster's web console: ? > Command line tools"
  need helm "https://helm.sh/docs/intro/install (version 4)"
  local c; need jq "Linux: from your package manager. macOS: brew install jq. Windows: winget install jqlang.jq, then open a new Git Bash"
  for c in openssl base64 curl awk gzip; do need "$c"; done
  helm version --short 2>/dev/null | grep -qE '^v?([4-9]|[1-9][0-9])\.' || die "helm 4 or newer is required (this is $(helm version --short 2>/dev/null || echo unknown))"
}

preflight() {
  tools_present
  if [[ "$DRY_RUN" == true ]] && ! oc whoami >/dev/null 2>&1; then
    warn "dry run without a cluster login: set APPS_DOMAIN in the config"; return 0
  fi
  oc whoami >/dev/null 2>&1 || die "Not logged in to a cluster (or the login expired): oc login <cluster>, then run this again"
  in_list "$CMD" install menu uninstall rollback-3x || return 0
  require_api route.openshift.io routes "This is not an OpenShift cluster (no route.openshift.io)"
}

# For the commands that work on an existing install
load_installed() {
  preflight
  load_config
  finalize_config
  if [[ "$LEGACY" == pending ]]; then
    case $CMD in check-keycloak|status) return 0 ;; esac
    if exists_deploy ol-hub; then      # the upgrade stopped after OL-Hub 4.x was installed: looking is allowed, changing is not
      case $CMD in logs|credentials) return 0 ;; esac
      die "the upgrade of $NAMESPACE from 3.x is not finished: ./install.sh install$NS_OPT continues it"
    fi
    die "$NAMESPACE holds OL-Hub 3.x: ./install.sh install$NS_OPT upgrades it first"
  fi
  exists_deploy ol-hub || [[ "$DRY_RUN" == true ]] || die "No OL-Hub in namespace $NAMESPACE - ./install.sh installs it"
}

# The first time, in a terminal: ask, and save the answers in install.conf when all are given
first_run_questions() {
  [[ "$CONF_EXISTS" == false ]] || return 0
  interactive || { [[ "$APPS" != __unset__ ]] || APPS=""; return 0; }
  section "A few questions"
  echo "  Your answers are saved in $(basename "$CONF_FILE"); you can change them there later."

  q_heading "1. Namespace"
  echo "     The OpenShift project everything goes into. It is created if it does not exist."
  echo "     To upgrade OL-Hub 3.x, type the namespace it runs in."
  echo
  while :; do
    ask NAMESPACE "     Namespace" "${NAMESPACE:-ol-hub}"
    [[ "$NAMESPACE" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] && (( ${#NAMESPACE} <= 63 )) && break
    echo "     Small letters, digits and - only."; NAMESPACE=""
  done
  detect_legacy
  local own_db=false own_kc=false n=2
  if [[ "$LEGACY" == no ]]; then
    q_heading "2. Master licence"
    ask_license
    n=3
  else
    echo "     Found OL-Hub 3.x here ($(legacy_version)): it will be upgraded. Its data, licence and sign-in stay."
  fi

  q_heading "$n. Apps"
  echo "     OL-Hub is always installed. Mark the apps to install; you can add or remove"
  echo "     apps later."
  echo
  local pre=ol-integration
  [[ "$APPS" == __unset__ ]] || pre=$APPS
  if [[ "$LEGACY" == pending ]]; then
    echo "     OL Integration is always part of the upgrade: it takes over the projects"
    echo "     and the users' roles of 3.x."
    echo
    pick_apps add installed "$(installable_apps)" "$pre" ol-integration "always part of the upgrade"
  else pick_apps add installed "$(installable_apps)" "$pre"; fi
  APPS=$PICKED

  if [[ "$LEGACY" == no ]]; then
    q_heading "4. Organization"
    echo "     Your company name (it names the tenant)."
    echo
    while :; do
      ask TENANT_ORGANIZATION "     Organization" "$TENANT_ORGANIZATION"
      safe_text "$TENANT_ORGANIZATION" && break
      echo "     Please without quotes, \$, \\ or \`."; TENANT_ORGANIZATION=OpenLegacy
    done

    q_heading "5. Database and sign-in"
    echo "     The installer runs PostgreSQL and Keycloak in the namespace. You can use your own instead."
    echo
    if yes_no "     Use your own PostgreSQL?" n; then own_db=true; ask_database; fi
    if yes_no "     Use your own Keycloak?" n; then own_kc=true; ask_keycloak; fi
  fi

  # install.conf is written only now, when every question is answered: a run stopped half-way leaves none behind,
  # so the next run asks all the questions again. Passwords are not written: they go to secrets in the namespace.
  set_conf NAMESPACE "$NAMESPACE"
  set_conf APPS "$APPS"
  if [[ "$LEGACY" == no ]]; then
    set_conf TENANT_ORGANIZATION "$TENANT_ORGANIZATION"
    [[ -z "$MASTER_LICENSE_FILE" ]] || set_conf MASTER_LICENSE_FILE ./master-license.jwt
  fi
  if $own_db; then
    set_conf DB_HOST "$DB_HOST"; set_conf DB_PORT "$DB_PORT"; set_conf DB_NAME "$DB_NAME"; set_conf DB_USER "$DB_USER"; set_conf DB_SSL "$DB_SSL"; [[ -z "$DB_SSL_CA_FILE" ]] || set_conf DB_SSL_CA_FILE "$DB_SSL_CA_FILE"
    [[ "$DB_SSL_TRUST_SERVER" != true ]] || set_conf DB_SSL_TRUST_SERVER true
  fi
  if $own_kc; then set_conf KEYCLOAK_URL "$KEYCLOAK_URL"; fi
  CONF_EXISTS=true
  echo
  ok "Answers saved to $(basename "$CONF_FILE")"
}

ask_database() {
  echo "     An empty database, and the user that owns it (CREATE DATABASE ... OWNER ...)."
  while :; do ask DB_HOST "     Host name" "$DB_HOST"; [[ "$DB_HOST" =~ ^[A-Za-z0-9._-]+$ ]] && break; echo "     A host name or IP address, without a port."; DB_HOST=""; done
  while :; do ask DB_PORT "     Port" "$DB_PORT"; [[ "$DB_PORT" =~ ^[0-9]+$ ]] && break; echo "     A number, please."; DB_PORT=5432; done
  ask DB_NAME "     Database" "$DB_NAME"
  ask DB_USER "     User" "$DB_USER"
  safe_text "$DB_NAME$DB_USER" || die "The database and user names must not contain quotes, \$, \\ or \`"
  while :; do ask_secret DB_PASSWORD "     Password (not shown): "; [[ -z "$DB_PASSWORD" ]] || break; echo "     The password is needed."; done
  if yes_no "     Encrypt the connections (TLS)?" y; then DB_SSL=true; else DB_SSL=false; return 0; fi
  echo "     Is the server's certificate from a private or cloud provider's CA (Amazon RDS, your company)? OL-Hub"
  echo "     needs that CA certificate then, as a .pem file. Enter = no, it is from a public authority."
  echo "     Self-signed, or no CA file at hand? Type: trust   The installer then trusts the certificate the server shows."
  while :; do
    ask DB_SSL_CA_FILE "     CA certificate file" "$DB_SSL_CA_FILE"
    [[ -n "$DB_SSL_CA_FILE" ]] || break
    if [[ "$DB_SSL_CA_FILE" == trust ]]; then DB_SSL_CA_FILE=""; DB_SSL_TRUST_SERVER=true; break; fi
    DB_SSL_CA_FILE=$(abs_path "$DB_SSL_CA_FILE" || true)
    ca_file_ok "$DB_SSL_CA_FILE" && break
    echo "     $CA_ERR"; DB_SSL_CA_FILE=""
  done
}

ask_keycloak() {
  local there
  echo "     Its address up to /auth, for example https://sso.example.com/auth"
  while :; do
    ask KEYCLOAK_URL "     Address" "$KEYCLOAK_URL"; KEYCLOAK_URL=${KEYCLOAK_URL%/}
    keycloak_url_ok "$KEYCLOAK_URL" && break
    echo "     $KC_URL_ERR"; KEYCLOAK_URL=""
  done
  case $(curl -sk --max-time 15 -o /dev/null -w '%{http_code}' "$KEYCLOAK_URL/realms/ol-hub" 2>/dev/null || true) in
    200) there=true;  echo "     Realm ol-hub is there." ;;
    404) there=false ;;
    *)   there=false; echo "     It does not answer from this computer right now."
         if yes_no "     Does realm ol-hub exist there already?" n; then there=true; fi ;;
  esac
  if $there; then
    while :; do ask_secret KEYCLOAK_CLIENT_SECRET "     Secret of its client hub-client (not shown): "; [[ -z "$KEYCLOAK_CLIENT_SECRET" ]] || break; echo "     It is in Clients > hub-client > Credentials."; done
  else
    echo "     Realm ol-hub, which OL-Hub needs, is not there yet: the installer writes a file for you to import."
  fi
}

write_global_values() {
  local iurl="" batch=false
  mkdir -p "$GEN"
  if in_list ol-integration "${SELECTED_APPS[@]:-}"; then iurl=http://ol-integration/backend; fi
  if in_list ol-dataiq-batch "${SELECTED_APPS[@]:-}"; then batch=true; fi
  report_integration_rbac
  local hosts='{}' a ih ip=443 ca=""
  if [[ "$DB_SSL" == true ]]; then ca=$(db_ca); [[ -z "$ca" ]] || ca=$(openssl dgst -sha256 <<<"$ca" | sed 's/.*= *//' | cut -c1-16); fi
  for a in "${!APP_HOST[@]}"; do hosts=$(jq --arg k "$a" --arg v "${APP_HOST[$a]}" '. + {($k):$v}' <<<"$hosts"); done
  ih=${KC_INTERNAL_ORIGIN#https://}
  if [[ "$ih" == *:* ]]; then ip=${ih##*:}; ih=${ih%%:*}; fi
  [[ "$ih" != hub-enterprise-keycloak ]] || ih="hub-enterprise-keycloak.$NAMESPACE.svc.cluster.local"
  jq -n --arg ns "$NAMESPACE" --arg dom "$APPS_DOMAIN" --arg hub "$HUB_HOST" --arg kc "$KEYCLOAK_HOST" \
    --arg ko "$KC_ORIGIN" --arg ki "$KC_INTERNAL_ORIGIN" --arg kih "$ih" --arg kip "$ip" \
    --argjson hosts "$hosts" --arg dbh "$DB_HOST" --arg dbp "$DB_PORT" --arg dbn "$DB_NAME" --argjson dbs "$DB_SSL" --arg dbca "$ca" \
    --arg cpu "$(cpu_limit)" --arg img "$IMAGE_HUB" \
    --arg sc "$STORAGE_CLASS" --arg ps "$IMAGE_PULL_SECRET" --arg rbac "$(integration_rbac)" \
    --arg crbac "$(coreiq_rbac)" --arg iurl "$iurl" --argjson batch "$batch" '{global:{
      namespace:$ns, appsDomain:$dom, hubHost:$hub, keycloakHost:$kc, appHosts:$hosts,
      hubInternal:"http://ol-hub",
      keycloakOrigin:$ko, keycloakPublic:($ko+"/auth"), issuer:($ko+"/auth/realms/ol-hub"),
      keycloakInternalOrigin:$ki, keycloakInternal:($ki+"/auth"), keycloakInternalHost:$kih, keycloakInternalPort:$kip,
      db:{host:$dbh, port:$dbp, name:$dbn, ssl:$dbs, caHash:$dbca, caConfigMap:(if $dbca=="" then "" else "ol-db-ca" end)},
      dbSecret:"ol-db", hubSecret:"ol-hub-secrets", keycloakAdminSecret:"ol-keycloak-admin",
      cpuLimit:$cpu, hubImage:$img, storageClass:$sc, imagePullSecret:$ps, integrationRbac:$rbac, coreiqRbac:$crbac, integrationUrl:$iurl, dataiqBatch:$batch}}' > "$GLOBAL"
}

# A run that was cut off (connection lost, killed) can leave a release "pending", and Helm then refuses every later
# upgrade. The record of that unfinished revision is removed; the objects stay and the next upgrade takes them over.
helm_unstick() {   # helm_unstick <release>
  local st rev
  read -r st rev < <(releases_json | jq -r --arg r "$1" '.[] | select(.name == $r) | "\(.status) \(.revision)"') || return 0
  [[ "$st" == pending-* ]] || return 0
  warn "release $1 was left '$st' by a run that was cut off - continuing from there"
  oc -n "$NAMESPACE" delete secret "sh.helm.release.v1.$1.v$rev" >/dev/null
}

helm_up() {   # helm_up <release> <chart> [helm args...]
  local rel=$1 chart=$2 label name out pid rc=0 start=$SECONDS why="" told=false; shift 2
  if [[ "$DRY_RUN" == true ]]; then
    helm template "$rel" "$chart" -n "$NAMESPACE" -f "$GLOBAL" "$@" > "$GEN/rendered-$rel.yaml"
    info "rendered generated/rendered-$rel.yaml"; return 0
  fi
  case $rel in hub|keycloak|postgres) label=$(component_deploy "$rel") ;; *) label=$(canonical_app "$rel") ;; esac
  case $rel in hub) name=$(app_name ol-hub) ;; *) name=$(app_name "$label") ;; esac
  case $rel in keycloak|postgres) name=$(app_name "$rel") ;; esac
  helm_unstick "$rel"
  out=$(mktemp "$GEN/.helm.XXXXXX")
  spin_on || info "$name: installing"
  # --force-conflicts: Helm 4 applies server-side, so a manual `oc set image/env` would otherwise own
  # that field and block every later upgrade. The installer's values win.
  helm upgrade --install "$rel" "$chart" -n "$NAMESPACE" -f "$GLOBAL" --force-conflicts --wait --timeout "$HELM_TIMEOUT" "$@" > "$out" 2>&1 < /dev/null &
  pid=$!
  local tick=0 swapped=false
  while kill -0 "$pid" 2>/dev/null; do
    if (( tick % 25 == 24 )); then
      why=$(if [[ "$rel" == hub ]]; then hub_problem; else pod_problem "$label"; fi 2>/dev/null || true)
      if [[ "$rel" == hub && "$swapped" == false && "$why" == "not scheduled"* ]] && (( SECONDS - start > 45 )) && deploy_ready ol-hub; then
        swapped=true; status_clear
        stop_old_first && info "the cluster has no room for two Hubs at once: the old one stops before the new one starts"
      fi
      # a quota does not solve itself: say so at once
      if { (( SECONDS - start > 120 )) || [[ "$why" == "the database job"*"exceeded quota"* ]]; } && [[ "$told" == false && "$why" != starting && -n "$why" ]]; then
        status_clear; warn "$name does not start yet: $why"; told=true
      fi
    fi
    tick=$((tick + 1))
    status_line "$name  $((SECONDS - start))s${why:+  $why}"
    sleep 0.2
  done
  wait "$pid" || rc=$?
  status_clear
  if (( rc )); then
    grep -v '^$' "$out" | tail -4 | cut -c1-400 | sed 's/^/  helm: /' >&2; rm -f "$out"
    if [[ "$rel" == hub ]]; then
      why=$(hub_problem); [[ "$why" != "the database job"* ]] || label=ol-hub-migrate
    else why=$(pod_problem "$label"); fi
    warn "$name: $why"
    pod_last_words "$label" >&2
    die "$name was not installed (more: oc -n $NAMESPACE get events --sort-by=.lastTimestamp)"
  fi
  rm -f "$out"
  ok "$name ($((SECONDS - start))s)"
}

# An existing volume keeps its size (it may have been enlarged) and storage class: neither can go back
pvc_args() {   # pvc_args <pvc> <value for the size> <value for the class>
  local p; p=$(oc -n "$NAMESPACE" get pvc "$1" -o json 2>/dev/null) || return 0
  printf '%s\n' --set-string "$2=$(jq -r .spec.resources.requests.storage <<<"$p")"
  [[ -z "$STORAGE_CLASS" ]] || printf '%s\n' --set-string "$3=$(jq -r '.spec.storageClassName // ""' <<<"$p")"
}


# --set apps.<x>=true for every selected app that is Ready, or that the Hub already has switched on. An app
# goes on only once it is Ready (its first install), but one that is on stays on while it is down: otherwise
# any Hub upgrade - another app's add, a re-run - would drop its routes until someone re-ran the install.
hub_apps_args() {
  local args=() a on=""
  [[ "$DRY_RUN" == true ]] || on=$(hub_switches_now || true)
  for a in "${SELECTED_APPS[@]}"; do
    in_list "$a" "${APPS_IN_HUB[@]}" || continue
    # an app not upgraded since the ol- prefix still runs under its old Deployment name
    if [[ "$DRY_RUN" == true ]] || deploy_ready "$a" || deploy_ready "$(app_obj "$a")"; then args+=(--set "apps.$a=true")
    elif grep -qx -- "$a" <<<"$on"; then
      warn "$a is not Ready - left switched on in OL-Hub, as it was"; args+=(--set "apps.$a=true")
    elif ! exists_deploy "$a"; then :     # not installed yet: switched on after it is
    else warn "$a is not Ready - left switched off in OL-Hub (re-run when it is)"; fi
  done
  (( ${#args[@]} == 0 )) || printf '%s\n' "${args[@]}"
}

# The Hub's switches as they are now: the apps switched on, sorted (none before the Hub is installed)
hub_switches_now() { hub_values | jq -r '(.apps // {}) | to_entries[] | select(.value==true) | .key' | sort; }

# The image a component's Helm release runs now (its values), empty when it has none
running_image() {   # running_image <component>
  local rel=$1; [[ "$1" == hub || "$1" == keycloak ]] || rel=$(app_release "$1")
  helm -n "$NAMESPACE" get values "$rel" -o json 2>/dev/null | jq -r '.image // empty' 2>/dev/null || true
}

set_component_image() {   # set_component_image <component> <image>: IMAGE_KEYCLOAK / IMAGE_HUB / IMAGE_OL_<APP> (the old IMAGE_<APP> unset)
  local c=$1 v
  if [[ "$c" == hub ]]; then IMAGE_HUB=$2; return 0; fi
  if [[ "$c" == keycloak ]]; then IMAGE_KEYCLOAK=$2; return 0; fi
  v=$(image_var "$c"); printf -v "$v" '%s' "$2"
  if [[ -n "${APP_ALIAS[$c]:-}" ]]; then v=$(image_var "${APP_ALIAS[$c]}"); unset "$v"; fi
}

# Keycloak, the Hub and every installed app keep the image they run (add / remove: images.conf is not re-applied)
pin_images() {
  local c img
  for c in keycloak hub "${INSTALLED_APPS[@]}"; do
    img=$(running_image "$c")
    [[ -n "$img" ]] && set_component_image "$c" "$img"
  done
  return 0
}

# Databases are migrated forward only, and Keycloak refuses to go back: never start an older version on the same data
check_no_downgrade() {
  local c now new a1 b1 c1 a2 b2 c2
  for c in hub keycloak; do
    [[ "$c" != keycloak || "$KC_MODE" == bundled ]] || continue
    now=$(running_image "$c"); [[ -n "$now" ]] || continue
    if [[ "$c" == hub ]]; then new=$IMAGE_HUB; else new=$IMAGE_KEYCLOAK; fi
    read -r a1 b1 c1 <<<"$(image_version "$now")"; read -r a2 b2 c2 <<<"$(image_version "$new")"
    [[ -n "${a1:-}" && -n "${a2:-}" ]] || continue
    if (( a2 * 1000000 + b2 * 1000 + c2 < a1 * 1000000 + b1 * 1000 + c1 )); then
      die "$NAMESPACE runs $(image_tag "$now"), and this installer would put the older $(image_tag "$new") on the same database. Use a newer installer, or set $([[ $c == hub ]] && echo IMAGE_HUB || echo IMAGE_KEYCLOAK)=$now in $(basename "$CONF_FILE")"
    fi
  done
}

stop_old_first() {   # not in the chart: a server-side apply cannot take the rollingUpdate defaults away
  [[ "$(oc -n "$NAMESPACE" get deploy ol-hub -o jsonpath='{.spec.strategy.type}' 2>/dev/null)" != Recreate ]] || return 1
  oc -n "$NAMESPACE" patch deploy ol-hub --type=merge -p '{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null}}}' >/dev/null
}
helm_hub() {   # OL-Hub with the apps that are on; extra helm args
  local hub_args=() own_route=true
  mapfile -t hub_args < <(hub_apps_args)
  if [[ "$DRY_RUN" != true ]] && exists_deploy ol-hub && hub_needs_recreate; then
    stop_old_first && info "the quota has no room for two Hubs at once: the old one stops before the new one starts"
  fi
  [[ -z "$LEGACY_ROUTE" ]] || own_route=false      # the Route of the 3.x release leads to it already
  helm_up hub "$ROOT/charts/ol-hub" --set-string "image=$IMAGE_HUB" --set-string "imagePullPolicy=$IMAGE_PULL_POLICY" \
    --set "legacyService.enabled=$LEGACY_ALIAS" --set "route.enabled=$own_route" "${hub_args[@]}" "$@"
}
hub_switch() {   # only when an app is switched on or off, or the image differs
  if [[ "$DRY_RUN" != true && "$(hub_apps_args 2>/dev/null | sed -n 's/^apps\.\(.*\)=true$/\1/p' | sort)" == "$(hub_switches_now)" \
        && "$(running_image hub)" == "$IMAGE_HUB" ]] && deploy_ready ol-hub; then
    ok "OL-Hub shows them already"; return 0
  fi
  helm_hub --set migration.enabled=false
}

# What OL-Hub's pods are started from (no secret values in it: they are references)
hub_pod_template() { oc -n "$NAMESPACE" get deploy ol-hub -o json | jq -cS .spec.template; }

install_app() {
  local a=$1 img rel; img=$(app_image "$a")
  [[ -n "$img" ]] || die "$(image_var "$a") is not set (images.conf / install.conf)"
  rel=$(app_release "$a")   # an install made before the ol- prefix keeps its release name
  [[ "$rel" == "$a" ]] || info "$a: keeping existing Helm release '$rel'"
  local old pvc="$a-data"; old=$(app_obj "$a")
  if [[ "$old" != "$a" && "$DRY_RUN" != true ]]; then
    # install from before the ol- prefix: keep its volume, and stop the old Deployment first (it holds the
    # RWO volume; Helm deletes it once the release has the new one)
    oc -n "$NAMESPACE" get pvc "$old-data" >/dev/null 2>&1 && pvc="$old-data"
    if oc -n "$NAMESPACE" get deploy "$old" >/dev/null 2>&1; then
      info "$a: Deployment '$old' is renamed to '$a' (Service, secrets and volume keep their names)"
      oc -n "$NAMESPACE" scale deploy "$old" --replicas=0 >/dev/null
      oc -n "$NAMESPACE" wait pod -l "app=$old" --for=delete --timeout=180s >/dev/null 2>&1 || true
    fi
  fi
  # an install from before the app had its volume: its files move onto the volume (lib/carry.sh)
  if carry_needed "$a"; then carry_out "$a"; fi
  local vol=(); mapfile -t vol < <(pvc_args "$pvc" persistence.size global.storageClass)
  helm_up "$rel" "$ROOT/charts/ol-app" -f "$ROOT/apps/$a.yaml" \
    --set-string "image=$img" --set-string "imagePullPolicy=$IMAGE_PULL_POLICY" --set-string "persistence.claimName=$pvc" "${vol[@]}"
  [[ "$DRY_RUN" == true ]] || carry_in "$a"
}

show_plan() {
  section "Plan"
  info "Cluster:    $(oc whoami --show-server 2>/dev/null || echo '(dry run)')  as $(oc whoami 2>/dev/null || echo '-')"
  info "Namespace:  $NAMESPACE$(oc get namespace "$NAMESPACE" >/dev/null 2>&1 || echo ' (will be created)')"
  info "OL-Hub:     https://$HUB_HOST"
  info "Version:    $(version_note hub "$IMAGE_HUB")"
  case $KC_MODE in
    external) info "Keycloak:   $KC_PUBLIC (your own, nothing is changed there)" ;;
    existing) info "Keycloak:   $KC_PUBLIC (from 3.x, $([[ "$KC_MANAGED" == true ]] && echo 'KEYCLOAK_MANAGE=true: missing settings are added' || echo 'stays as it is'))" ;;
    *)        info "Keycloak:   $KC_PUBLIC (in the namespace)"; info "            version $(version_note keycloak "$IMAGE_KEYCLOAK")" ;;
  esac
  if [[ "$BUNDLED_DB" == true ]]; then info "Database:   PostgreSQL in the namespace$([[ "$LEGACY_POSTGRES" != true ]] || echo ' (from 3.x, stays as it is)')"
  else info "Database:   $DB_HOST:$DB_PORT/$DB_NAME (your own$([[ "$DB_SSL" != true ]] || echo ', encrypted')$([[ "$DB_SSL_TRUST_SERVER" != true ]] || echo ', trusts the certificate the server shows'))"; fi
  if [[ -n "$MASTER_LICENSE_FILE" ]]; then read_license
  elif [[ "$LEGACY" != no ]]; then info "Licence:    the one OL-Hub has"
  elif ! exists_deploy ol-hub; then info "Licence:    none yet - give it later in OL-Hub, or with ./install.sh activate-license <file>"; fi
  if [[ "$LEGACY" == pending ]]; then legacy_plan; fi
  if [[ "$DRY_RUN" != true ]]; then
    local miss
    if oc get namespace "$NAMESPACE" >/dev/null 2>&1; then
      miss=$(missing_permissions) || die "your user may not do this in namespace $NAMESPACE: $miss. Ask your cluster administrator for the role 'edit' there"
    elif [[ "$(oc auth can-i create projectrequests 2>/dev/null)$(oc auth can-i create namespaces 2>/dev/null)" != *yes* ]]; then
      die "namespace $NAMESPACE does not exist and your user may not create it. Ask your cluster administrator for the namespace, with the role 'edit' for you"
    fi
    check_storage_class
    if oc get namespace "$NAMESPACE" >/dev/null 2>&1; then spin "asking the cluster whether it accepts the install" check_cluster_rules || exit 1; fi
  fi
  echo
  app_checklist "${SELECTED_APPS[*]}"
  in_list ol-integration "${INSTALLED_APPS[@]:-}" || ! in_list ol-integration "${SELECTED_APPS[@]:-}" || dataiq_connections_note ol-integration
  echo
}

ensure_namespace() {
  oc get namespace "$NAMESPACE" >/dev/null 2>&1 && return 0
  # a normal user may only ask for a project; an administrator may create the namespace
  oc create namespace "$NAMESPACE" >/dev/null 2>&1 || oc new-project "$NAMESPACE" --skip-config-write >/dev/null || die "could not create namespace $NAMESPACE"
  ok "namespace $NAMESPACE created"
}

# Settings that used to be asked for one by one
ask_missing_settings() {
  interactive || return 0
  [[ -n "$NAMESPACE" ]] || ask NAMESPACE "Namespace" ol-hub
  if [[ -n "$DB_HOST" && -z "$DB_PASSWORD" && -z "$(secret_value ol-db OL_DB_PASSWORD)" ]]; then
    ask_secret DB_PASSWORD "Password of database user $DB_USER on $DB_HOST (not shown): "
  fi
}

check_new_images() {   # check_new_images <app>...: OL-Hub, what runs next to it, and these apps
  local a imgs=("$IMAGE_HUB")
  [[ "$BUNDLED_DB" != true || "$LEGACY_POSTGRES" == true ]] || imgs+=("$IMAGE_POSTGRES")
  [[ "$KC_MODE" != bundled ]] || imgs+=("$IMAGE_KEYCLOAK")
  for a in "$@"; do imgs+=("$(app_image "$a")"); done
  check_images "${imgs[@]}"
}

do_install() {
  (( ${#CMD_ARGS[@]} == 0 )) || die "install takes no arguments ('${CMD_ARGS[*]}'). To add apps: ./install.sh add ${CMD_ARGS[*]}"
  set_title "Installing OL-Hub"
  preflight
  load_config
  first_run_questions
  ask_missing_settings
  finalize_config
  check_no_downgrade
  show_plan
  confirm "Proceed?" || stop_here
  local upgrading=false
  [[ "$LEGACY" != pending ]] || upgrading=true
  STEPS=6; [[ "$upgrading" != true ]] || STEPS=7

  step "Secrets"
  if [[ "$DRY_RUN" != true ]]; then
    if ! oc get namespace "$NAMESPACE" >/dev/null 2>&1; then ensure_namespace; spin "asking the cluster whether it accepts the install" check_cluster_rules || exit 1; fi
    ensure_all_secrets
  fi
  write_global_values
  [[ "$DRY_RUN" == true ]] || network_policies
  [[ "$DRY_RUN" == true || "$upgrading" == true ]] || { CHECKED_IMAGES=true; spin "getting the images" check_new_images "${SELECTED_APPS[@]}" || exit 1; }

  step "PostgreSQL"
  if [[ "$BUNDLED_DB" != true ]]; then
    if [[ "$DRY_RUN" != true ]]; then
      db_check_external
      if [[ "$DB_ACCESS_CHANGED" == true ]]; then restart_parts "the new database settings"; fi
    fi
  elif [[ "$LEGACY_POSTGRES" == true ]]; then
    info "the PostgreSQL of the 3.x install stays as it is"
    [[ "$DRY_RUN" == true ]] || deploy_ready hub-enterprise-postgres || die "PostgreSQL is not running: $(pod_problem hub-enterprise-postgres)"
  else
    local vol=(); mapfile -t vol < <(pvc_args hub-enterprise-postgres storage.size storage.storageClass)
    helm_up postgres "$ROOT/charts/ol-postgres" --set-string "image=$IMAGE_POSTGRES" \
      --set-string "storage.storageClass=$STORAGE_CLASS" "${vol[@]}"
  fi

  if [[ "$upgrading" == true && "$DRY_RUN" == true ]]; then
    info "checking Keycloak (nothing is changed there)"; keycloak_check || warn "the upgrade would stop here until this is fixed"; fi
  if [[ "$upgrading" == true && "$DRY_RUN" != true ]]; then
    if [[ "$KC_MODE" == external ]]; then keycloak_external; fi      # while the old OL-Hub still runs
    if [[ "$CHECK_ROOM" == true ]] && deploy_ready hub-enterprise; then      # only while there is a running OL-Hub to lose
      CHECKED_ROOM=true; spin "asking the cluster whether its nodes have room" check_room || exit 1; fi
    CHECKED_IMAGES=true; spin "getting the new images" check_new_images "${SELECTED_APPS[@]}" || exit 1
    step "The old OL-Hub: stop, back up, copy its files"
    legacy_stop_hub
    spin "backing up the database" legacy_backup || exit 1
    spin "copying the files of the old OL-Hub" legacy_copy_files || exit 1
  fi

  step "Keycloak"
  case $KC_MODE in
    external) if [[ "$upgrading" == true ]]; then info "your own Keycloak stays as it is"
              elif [[ "$DRY_RUN" != true ]]; then keycloak_external; fi ;;
    existing) info "the Keycloak of the 3.x install stays as it is" ;;
    *) [[ "$DRY_RUN" == true ]] || db_prepare
       helm_up keycloak "$ROOT/charts/ol-keycloak" --set-string "image=$IMAGE_KEYCLOAK" ;;
  esac

  step "OL-Hub"
  # migration hook first (schemas); apps already Ready stay switched on, new ones in the last step
  if [[ "$LEGACY" != no && "$DRY_RUN" != true ]]; then legacy_files_in_use; legacy_adopt_service; LEGACY_MIGRATING=true; fi
  helm_hub
  if [[ "$DRY_RUN" != true ]]; then
    seed_tenant        # before any app: OL-Integration seeds its admin for every ACTIVE tenant at boot
    keycloak_apply     # redirect URIs (incl. the app routes about to be created), admin user; or only a check
    [[ "$(integration_rbac)" == hub ]] && activate_license   # legacy RBAC: only once OL-Integration runs
  fi

  step "Apps"
  local a
  for a in "${SELECTED_APPS[@]}"; do install_app "$a"; done
  (( ${#SELECTED_APPS[@]} )) || info "none selected"

  step "Show the apps in OL-Hub"
  hub_switch
  if [[ "$DRY_RUN" == true ]]; then ok "dry run complete - manifests in generated/"; return 0; fi
  [[ "$(integration_rbac)" == hub ]] || activate_license
  [[ "$upgrading" != true ]] || legacy_mark_done
  psql_pod_down
  summary
  finish_offers
}

summary() {
  local a pw
  section "Done"
  printf '\n  Open %shttps://%s%s and sign in' "$C_BOLD" "$HUB_HOST" "$C_RESET"
  if [[ "$LEGACY" != no ]]; then printf ' with the users you had before.\n'
  else printf ':\n      user      %s\n      password  %s\n' "$HUB_ADMIN_USER" "$(interactive && echo "$(secret_value ol-hub-admin-user password)" || echo '(./install.sh credentials)')"; fi
  printf '\n  Keycloak admin console:  %s/admin\n' "$KC_PUBLIC"
  if (( ${#SELECTED_APPS[@]} )); then
    printf '\n  The apps (after you sign in to OL-Hub):\n'
    for a in "${SELECTED_APPS[@]}"; do
      case $a in
        ol-dataiq-batch) printf '    %-15s https://%s  (DataIQ'"'"'s "View job" links)\n' "DataIQ batch" "${APP_HOST[$a]}" ;;
        ol-agent-runtime|ol-integration) printf '    %-15s part of OL-Hub\n' "$(app_name "$a")" ;;
        ol-code|ol-terminal) printf '    %-15s https://%s/%s  (on its own: https://%s)\n' "$(app_name "$a")" "$HUB_HOST" "$a" "${APP_HOST[$a]}" ;;
        *)               printf '    %-15s https://%s/%s\n' "$(app_name "$a")" "$HUB_HOST" "$a" ;;
      esac
    done
  fi
  if [[ "$KC_MANAGED" != true ]] && (( ${#KC_MISSING[@]} )); then
    printf '\n  %sKeycloak needs %s setting(s)%s that the installer does not change by itself:\n' "$C_YELLOW" "${#KC_MISSING[@]}" "$C_RESET"
    for a in "${KC_MISSING[@]}"; do printf '    - %s\n      fix: %s\n' "${a%%|*}" "${a#*|}"; done
    if [[ "$KC_MODE" == existing ]]; then printf '    Or let the installer add them (it asks first):  ./install.sh sync-keycloak\n'; fi
  fi
  printf '\n  Check:  ./install.sh status      Passwords:  ./install.sh credentials\n\n'
}

finish_offers() {
  interactive || return 0
  if [[ "$LEGACY" == no && ! -f "$CRED_FILE" ]]; then
    printf '  %sSave the passwords%s: every password and address goes into one encrypted file,\n' "$C_BOLD" "$C_RESET"
    echo "  $(basename "$CRED_FILE") in this folder."
    save_cred_file
    echo
  fi
  if yes_no "  Open OL-Hub in your browser now?" y; then open_url "https://$HUB_HOST"; fi
}

# CoreIQ asks OL-Hub for grants or runs standalone, and on OL-Hub 4.0.4 and 4.0.5 that depends on OL-Integration
# (coreiq_rbac): adding or removing OL-Integration re-renders a CoreIQ that is installed already.
coreiq_follow_integration() {
  local now want
  in_list ol-coreiq "${SELECTED_APPS[@]:-}" && in_list ol-coreiq "${INSTALLED_APPS[@]:-}" || return 0
  want=$(coreiq_rbac)
  now=$(helm -n "$NAMESPACE" get values "$(app_release ol-coreiq)" -o json | jq -r '.global.coreiqRbac // "legacy"') || die "Cannot read the settings CoreIQ runs with"
  [[ "$now" != "$want" ]] || return 0
  if [[ "$want" == hub ]]; then info "CoreIQ now asks OL-Hub for roles and grants: its admin area also needs the coreiq:admin role"
  else warn "CoreIQ runs standalone from now on: grants made in OL-Hub no longer limit who can use its catalogs"; fi
  install_app ol-coreiq
}

# DataIQ reads its connections from OL-Integration when that is installed, and from its own store when it is not
dataiq_connections_note() {   # dataiq_connections_note <apps that are added or removed>
  in_list ol-integration "$@" && in_list ol-dataiq "${SELECTED_APPS[@]:-}" && in_list ol-dataiq "${INSTALLED_APPS[@]:-}" || return 0
  if in_list ol-integration "${SELECTED_APPS[@]}"; then
    warn "DataIQ will show the connections of OL Integration. Connections made in DataIQ before are kept, but not shown: create the ones you still need again"
  else warn "DataIQ will keep its connections itself. The connections of OL Integration are not shown in it any more"; fi
}

# TermIQ and DataIQ get the address of OL-Integration, and DataIQ that of its batch part, only while those are
# installed: adding or removing one re-renders the installed apps that use it.
apps_follow() {   # apps_follow <apps that are added or removed>
  local a users=()
  if in_list ol-integration "$@"; then users+=(ol-termiq ol-dataiq); elif in_list ol-dataiq-batch "$@"; then users+=(ol-dataiq); fi
  for a in "${users[@]}"; do
    in_list "$a" "${SELECTED_APPS[@]:-}" && in_list "$a" "${INSTALLED_APPS[@]:-}" || continue
    install_app "$a"
  done
}

# Add apps to an existing install: secrets, the apps (+ dependencies), redirect URIs, Hub switches.
# Postgres / Keycloak / the Hub are not reinstalled.
do_add() {
  (( ${#CMD_ARGS[@]} )) || die "Which app? ./install.sh add <app> [<app>...]   (apps: $(installable_apps))"
  APPS_OVERRIDE="${CMD_ARGS[*]}"
  load_installed
  # The Hub switch below re-renders the Hub: keep the image it runs, not images.conf's (a downgrade meets an
  # already-migrated database). The new apps still come from images.conf.
  pin_images
  local new=() a
  for a in "${SELECTED_APPS[@]}"; do in_list "$a" "${INSTALLED_APPS[@]}" || new+=("$a"); done
  (( ${#new[@]} )) || { info "already installed: $(app_names "${CMD_ARGS[*]}")"; return 0; }
  section "Add"
  info "Namespace:  $NAMESPACE"
  info "New:        $(app_names "${new[*]}")"
  info "Installed:  $(app_names "${INSTALLED_APPS[*]}")"
  dataiq_connections_note "${new[@]}"
  [[ "$DRY_RUN" == true ]] || spin "asking the cluster whether it accepts the install" check_cluster_rules || exit 1
  confirm "Proceed?" || stop_here
  [[ "$DRY_RUN" == true ]] || { CHECKED_IMAGES=true; spin "getting the images" check_images $(for a in "${new[@]}"; do app_image "$a"; done) || exit 1; }
  STEPS=4
  step "Secrets"
  [[ "$DRY_RUN" == true ]] || ensure_all_secrets      # creates only the new apps' secrets
  write_global_values
  [[ "$DRY_RUN" == true ]] || network_policies
  step "Sign-in addresses"
  [[ "$DRY_RUN" == true ]] || keycloak_apply          # redirect URIs for new app routes
  step "Apps"
  for a in "${new[@]}"; do install_app "$a"; done
  step "Show the apps in OL-Hub"
  hub_switch
  if in_list ol-integration "${new[@]}"; then coreiq_follow_integration; fi   # after the switch: OL-Hub answers it only now
  apps_follow "${new[@]}"
  [[ "$DRY_RUN" != true ]] || return 0
  if [[ "$CONF_EXISTS" == true ]]; then set_conf APPS "${SELECTED_APPS[*]}"; fi
  psql_pod_down
  summary
}

# Remove apps: switch them off in the Hub first (so the shell stops offering them), then uninstall.
# The app's PVC and secrets are kept (re-adding it reuses them); --purge deletes them as well.
do_remove() {
  (( ${#CMD_ARGS[@]} )) || die "Which app? ./install.sh remove <app> [<app>...]"
  APPS_OVERRIDE=""
  load_installed
  pin_images   # the OL-Hub switch keeps the OL-Hub image it runs, not images.conf's (as in add)
  local a d keep=() i rel
  for i in "${!CMD_ARGS[@]}"; do CMD_ARGS[i]=$(canonical_app "${CMD_ARGS[$i]}"); done
  for a in "${CMD_ARGS[@]}"; do in_list "$a" "${INSTALLED_APPS[@]}" || die "'$a' is not installed in $NAMESPACE (installed: ${INSTALLED_APPS[*]:-none})"; done
  # DataIQ takes its batch part along: that is of no use without it
  if in_list ol-dataiq "${CMD_ARGS[@]}" && in_list ol-dataiq-batch "${INSTALLED_APPS[@]}" && ! in_list ol-dataiq-batch "${CMD_ARGS[@]}"; then CMD_ARGS+=(ol-dataiq-batch); fi
  for a in "${INSTALLED_APPS[@]}"; do in_list "$a" "${CMD_ARGS[@]}" || keep+=("$a"); done
  for a in "${keep[@]}"; do
    for d in ${APP_DEPS[$a]:-}; do
      ! in_list "$d" "${CMD_ARGS[@]}" || die "$(app_name "$a") needs $(app_name "$d"): remove '$a' too, or keep '$d'"
    done
  done
  section "Remove"
  info "Namespace:  $NAMESPACE"
  info "Removing:   $(app_names "${CMD_ARGS[*]}")$([[ "$PURGE" != true ]] || echo " and ALL their data")"
  info "Keeping:    $(app_names "${keep[*]}")"
  SELECTED_APPS=("${keep[@]}")
  dataiq_connections_note "${CMD_ARGS[@]}"
  confirm "Proceed?" || stop_here
  write_global_values
  section "Take the apps out of OL-Hub"
  # before the switch: OL-Hub stops answering CoreIQ with it
  if in_list ol-integration "${CMD_ARGS[@]}"; then coreiq_follow_integration; fi
  apps_follow "${CMD_ARGS[@]}"
  local hub_before=""
  if [[ "$DRY_RUN" != true ]] && in_list ol-coreiq "${CMD_ARGS[@]}"; then
    hub_before=$(hub_pod_template)
    drop_coreiq_app_key   # before the switch: the OL-Hub pods it starts read the shorter list
  fi
  hub_switch
  [[ "$DRY_RUN" != true ]] || return 0
  # OL-Hub reads the list only at start, and the switch starts no new pod when CoreIQ was already off in OL-Hub
  if [[ "$hub_before" == *OL_RBAC_APP_KEYS* && "$(hub_pod_template)" == "$hub_before" ]]; then
    oc -n "$NAMESPACE" rollout restart deploy/ol-hub >/dev/null
    oc -n "$NAMESPACE" rollout status deploy/ol-hub --timeout="$HELM_TIMEOUT" >/dev/null || die "OL-Hub did not come back after its restart"
    ok "restarted deploy/ol-hub"
  fi
  section "Remove the apps"
  for a in "${CMD_ARGS[@]}"; do
    rel=$(app_release "$a")
    helm_remove "$rel" 5m "$(app_name "$a")"
    [[ "$PURGE" != true ]] || purge_app "$a"
  done
  if [[ "$CONF_EXISTS" == true ]]; then set_conf APPS "${keep[*]}"; fi
  [[ "$PURGE" == true ]] || info "the data is kept: ./install.sh add brings the app back with it"
}

purge_app() {
  local a=$1 pvcs
  mapfile -t pvcs < <(printf "%s-data\n" "$a" "$(app_obj "$a")" | sort -u)
  oc -n "$NAMESPACE" delete pvc "${pvcs[@]}" --ignore-not-found >/dev/null
  oc -n "$NAMESPACE" delete secret "$(app_obj "$a")-secrets" --ignore-not-found >/dev/null
  ok "$(app_name "$a"): volume and secrets deleted"
}

# ---- day to day -------------------------------------------------------------------------------------------
# The parts that run in the namespace, in start order (names as in: restart ol-hub, logs keycloak)
components() {
  local c
  if ! snapped; then local SNAP_NS SNAP_SECRETS SNAP_DEPLOY SNAP_ROUTES SNAP_REL SNAP_HUB SNAP_DOMAIN; snapshot_on; fi
  for c in postgres keycloak ol-hub "${INSTALLED_APPS[@]}"; do
    ! exists_deploy "$(component_object "$c")" || echo "$c"
  done
}
component_object() {   # an app not upgraded since the ol- prefix still runs under its old Deployment name
  local d; d=$(component_deploy "$1")
  if [[ -n "${APP_OLD_NAME[$1]:-}" ]] && ! exists_deploy "$d" && exists_deploy "${APP_OLD_NAME[$1]}"; then d=${APP_OLD_NAME[$1]}; fi
  echo "$d"
}
restart_parts() {   # restart_parts <why>: what runs reads its secrets only at start
  local c
  while IFS= read -r c; do
    [[ -n "$c" && "$c" != postgres ]] || continue
    oc -n "$NAMESPACE" rollout restart "deploy/$(component_object "$c")" >/dev/null && info "restarted $(app_name "$c") for $1"
  done < <(components)
}
pick_component() {   # pick_component <what the user typed> -> its Deployment
  local c=$1
  case $c in hub) c=ol-hub ;; postgresql|db) c=postgres ;; esac
  in_list "$c" postgres keycloak ol-hub || c=$(canonical_app "$c")
  # shellcheck disable=SC2046
  in_list "$c" $(components) || die "There is no '$1' here. Parts: $(components | tr '\n' ' ')"
  component_object "$c"
}
wait_ready() {   # wait_ready <deployment> <name>
  local i why
  for (( i = 0; i < 600; i++ )); do
    ! deploy_ready "$1" || { status_clear; ok "$2"; return 0; }
    (( i % 5 != 0 )) || why=$(pod_problem "$1")
    status_line "$2  ${why:-}"; sleep 1
  done
  status_clear; warn "$2 does not answer yet: $(pod_problem "$1")"; return 1
}

do_stop() {
  load_installed
  confirm "Stop OL-Hub in $NAMESPACE? Nobody can use it until you start it again. The data is kept." || stop_here
  local c all; mapfile -t all < <(components | reverse)
  for c in "${all[@]}"; do
    oc -n "$NAMESPACE" scale deploy "$(component_object "$c")" --replicas=0 >/dev/null && ok "$(app_name "$c") stopped"
  done
}
do_start() {
  load_installed
  local c d rc=0 all; mapfile -t all < <(components)
  for c in "${all[@]}"; do
    d=$(component_object "$c")
    [[ "$(oc -n "$NAMESPACE" get deploy "$d" -o jsonpath='{.spec.replicas}')" != 0 ]] || oc -n "$NAMESPACE" scale deploy "$d" --replicas=1 >/dev/null
    wait_ready "$d" "$(app_name "$c")" || rc=1
  done
  (( rc == 0 )) || die "not everything started (./install.sh status)"
  info "OL-Hub: https://$HUB_HOST"
}
do_restart() {
  load_installed
  local d c all rc=0
  if (( ${#CMD_ARGS[@]} )); then
    d=$(pick_component "${CMD_ARGS[0]}") || exit 1
    oc -n "$NAMESPACE" rollout restart "deploy/$d" >/dev/null
    spin "restarting ${CMD_ARGS[0]}" oc -n "$NAMESPACE" rollout status "deploy/$d" --timeout=600s >/dev/null || die "${CMD_ARGS[0]} does not answer yet: $(pod_problem "$d")"
    ok "${CMD_ARGS[0]} restarted"; return 0
  fi
  confirm "Restart everything in $NAMESPACE? OL-Hub does not answer for a few minutes." || stop_here
  mapfile -t all < <(components)
  for c in "${all[@]}"; do
    d=$(component_object "$c")
    oc -n "$NAMESPACE" rollout restart "deploy/$d" >/dev/null
    if spin "restarting $(app_name "$c")" oc -n "$NAMESPACE" rollout status "deploy/$d" --timeout=600s >/dev/null; then ok "$(app_name "$c") restarted"
    else warn "$(app_name "$c") does not answer yet: $(pod_problem "$d")"; rc=1; fi
  done
  return $rc
}
do_logs() {
  load_installed
  local d c p
  if (( ${#CMD_ARGS[@]} )); then
    d=$(pick_component "${CMD_ARGS[0]}") || exit 1
    p=$(running_pod "$d"); [[ -n "$p" ]] || { pod_last_words "$d"; die "${CMD_ARGS[0]} is not running: $(pod_problem "$d")"; }
    oc -n "$NAMESPACE" logs "$p" --tail=200 -f; return
  fi
  while IFS= read -r c; do
    p=$(running_pod "$(component_object "$c")"); [[ -n "$p" ]] || continue
    oc -n "$NAMESPACE" logs "$p" --tail=20 -f 2>&1 | sed -u "s/^/$c | /" &
  done < <(components)
  wait
}

hub_remote_path() {
  case $1 in
    ol-termiq) echo /remotes/termiq ;;   ol-dataiq) echo /remotes/dataiq ;;
    ol-next) echo /remotes/ol-next ;;    ol-spec) echo /remotes/olspec ;;    ol-code) echo /remotes/olcode ;;
    ol-coreiq) echo /remotes/ol-coreiq ;; ol-atomiq) echo /remotes/ol-atomiq ;;
  esac
}
http_code() { curl -sk --max-time 15 -o /dev/null -w '%{http_code}' "$1" 2>/dev/null || true; }

do_status() {
  load_installed
  if [[ "$LEGACY" == pending ]] && ! exists_deploy ol-hub; then legacy_status; return; fi
  local c d bad=0 on p row img all
  section "Running (namespace $NAMESPACE)"
  mapfile -t all < <(components)
  for c in "${all[@]}"; do
    if [[ "$c" == keycloak && "$KC_MODE" == external ]]; then printf '  %-16s your own: %s   (the one 3.x installed here is not used)\n' "$c" "$KC_PUBLIC"; continue; fi
    d=$(component_object "$c"); img=$(deploy_field "$d" image)
    if deploy_ready "$d"; then printf '  %-16s %sOK%s    %s\n' "$c" "$C_GREEN" "$C_RESET" "$(image_tag "$img")"
    elif [[ "$(deploy_field "$d" replicas)" == 0 ]]; then
      printf '  %-16s %sstopped%s (./install.sh start)\n' "$c" "$C_YELLOW" "$C_RESET"; bad=1
    else printf '  %-16s %sFAIL%s  %s\n' "$c" "$C_RED" "$C_RESET" "$(pod_problem "$d")"; bad=1; fi
  done
  [[ "$BUNDLED_DB" == true ]] || printf '  %-16s your own: %s:%s/%s\n' postgres "$DB_HOST" "$DB_PORT" "$DB_NAME"

  section "Answering at its address"
  status_url() { local code; code=$(http_code "$2"); if [[ "$code" == 2* ]]; then printf '  %-16s %sOK%s    %s\n' "$1" "$C_GREEN" "$C_RESET" "$2"; else printf '  %-16s %sFAIL%s  %s (HTTP %s)\n' "$1" "$C_RED" "$C_RESET" "$2" "$code"; bad=1; fi; }
  status_url ol-hub "https://$HUB_HOST/health"
  status_url keycloak "$KC_PUBLIC/realms/ol-hub"
  on=$(hub_switches_now)
  while IFS= read -r c; do
    p=$(hub_remote_path "$c")
    [[ -z "$p" ]] || status_url "$c" "https://$HUB_HOST$p/remoteEntry.json"
  done <<<"$on"
  for c in "${INSTALLED_APPS[@]}"; do
    if [[ "$c" == ol-terminal ]]; then status_url "$c" "https://${APP_HOST[$c]}/"; fi
    if in_list "$c" "${APPS_IN_HUB[@]}" && ! grep -qx -- "$c" <<<"$on"; then
      printf '  %-16s %snot shown in OL-Hub%s (./install.sh install switches it on)\n' "$c" "$C_YELLOW" "$C_RESET"; bad=1; fi
  done

  section "Database, tenant and licence"
  read_tenant; [[ -z "$TENANT_ID" ]] || TENANT_PREF=$TENANT_ID
  row=$(tenant_license)
  if [[ "$BUNDLED_DB" != true && "$DB_SSL" == true ]] && psql_pod_up; then
    db_certificate_state; p=$(db_certificate_problem)
    [[ -z "$p" ]] || { printf '  %sFAIL%s: %s\n' "$C_RED" "$C_RESET" "$p"; bad=1; }
  fi
  if [[ -z "$row" ]]; then printf '  %sno tenant%s, or the database does not answer (./install.sh create-tenant)\n' "$C_YELLOW" "$C_RESET"; bad=1
  elif [[ "${row%%|*}" == none ]]; then printf '  %s: %sno licence%s (./install.sh activate-license <file>)\n' "${TENANT_ORG:-$TENANT_ID}" "$C_YELLOW" "$C_RESET"; bad=1
  else printf '  %s: licence valid until %s\n' "${TENANT_ORG:-$TENANT_ID}" "${row#*|}"; fi
  psql_pod_down

  section "Addresses"
  printf '  OL-Hub:    https://%s\n  Keycloak:  %s/admin\n' "$HUB_HOST" "$KC_PUBLIC"
  if [[ "$LEGACY" == pending ]]; then warn "The upgrade from 3.x is not finished: ./install.sh install$NS_OPT continues it"; bad=1; fi
  if [[ "$LEGACY" == done ]]; then info "Upgraded from 3.x. Keep the Helm release '$LEGACY_RELEASE': it holds $(legacy_holds)"; fi
  return $bad
}

do_activate_license() {
  local file=${CMD_ARGS[0]:-}
  if [[ -n "$file" ]]; then file=$(abs_path "$file") || die "File not found: ${CMD_ARGS[0]}"; check_license "$file" || die "$LIC_ERR"; fi
  load_installed
  [[ -z "$file" ]] || keep_license_file "$file"
  [[ -n "$MASTER_LICENSE_FILE" ]] || die "Which file? ./install.sh activate-license <file.jwt>"
  read_tenant; [[ -z "$TENANT_ID" ]] || TENANT_PREF=$TENANT_ID
  activate_license
}

# The images of this install, one per line: PostgreSQL (with your own too: its tools check and back up), Keycloak unless it is
# your own, OL-Hub, and the apps named on the command line, else the ones in install.conf, else all that have an image
needed_images() {
  local a img list=("$IMAGE_POSTGRES")
  if (( ${#CMD_ARGS[@]} )); then APPS="${CMD_ARGS[*]}"; fi
  if [[ "$APPS" == __unset__ ]]; then SELECTED_APPS=("${APP_ORDER[@]}"); else QUIET_RESOLVE=true resolve_apps >&2; fi
  [[ -n "$KEYCLOAK_URL" ]] || list+=("$IMAGE_KEYCLOAK")
  list+=("$IMAGE_HUB")
  for a in "${SELECTED_APPS[@]}"; do img=$(app_image "$a"); [[ -z "$img" ]] || list+=("$img"); done
  printf '%s\n' "${list[@]}"
}
image_source() { if [[ -n "$IMAGE_REGISTRY" && "$1" == "$IMAGE_REGISTRY"/* ]]; then echo "public.ecr.aws/${1#"$IMAGE_REGISTRY"/}"; else echo "$1"; fi; }

# "source target" lines: input for  oc image mirror -f <file>  (IMAGE_REGISTRY = the target registry)
do_list_images() {
  load_config
  local img src
  while IFS= read -r img; do
    src=$(image_source "$img")
    if [[ "$src" == "$img" ]]; then echo "$img"; else echo "$src ${img%@sha256:*}"; fi       # a digest is pushed as it is: the target has no tag
  done < <(needed_images)
  [[ ! -t 1 ]] || cat <<TXT

  For a cluster without internet: set IMAGE_REGISTRY=<your registry>/<path> in $(basename "$CONF_FILE"), then copy them there with
    ./install.sh mirror-images
TXT
}

# public.ecr.aws/<repo>:<tag> -> the same image as <repo>@<digest of linux/amd64>. For a tag that covers many platforms, oc asks
# for every one of them at once, and public.ecr.aws refuses that ("toomanyrequests"): this asks once. Empty = could not look.
linux_image() {
  local repo=${1#public.ecr.aws/} tag tok list d
  tag=${repo##*:}; repo=${repo%:*}
  tok=$(curl -fsS --max-time 30 "https://public.ecr.aws/token/?scope=repository:$repo:pull" 2>/dev/null | jq -r '.token // empty' 2>/dev/null) || return 0
  [[ -n "$tok" ]] || return 0
  list=$(printf 'Authorization: Bearer %s' "$tok" | curl -fsS --max-time 30 -H @- \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "https://public.ecr.aws/v2/$repo/manifests/$tag" 2>/dev/null) || return 0
  if ! jq -e '.manifests' <<<"$list" >/dev/null 2>&1; then echo "$1"; return 0; fi      # one platform only
  d=$(jq -r '[.manifests[] | select(.platform.os == "linux" and .platform.architecture == "amd64") | .digest][0] // empty' <<<"$list")
  [[ -z "$d" ]] || echo "public.ecr.aws/$repo@$d"
}

# Copy the images into IMAGE_REGISTRY under the same name and tag. One by one and with a pause after a refusal: public.ecr.aws
# limits how fast an anonymous user may ask, and oc gives up at the first "toomanyrequests".
do_mirror_images() {
  need oc; need curl; need jq; load_config
  [[ -n "$IMAGE_REGISTRY" ]] || die "Which registry? Set IMAGE_REGISTRY=<your registry>/<path> in $(basename "$CONF_FILE") first"
  local img src from out try bad=() n=0 all=() opt
  mapfile -t all < <(needed_images)
  (( ${#all[@]} )) || exit 1
  section "Copy ${#all[@]} images to $IMAGE_REGISTRY"
  for img in "${all[@]}"; do
    src=$(image_source "$img"); n=$((n + 1))
    if [[ "$src" == "$img" ]]; then info "$n/${#all[@]} $img: not from public.ecr.aws, not copied"; continue; fi
    if [[ "$DRY_RUN" == true ]]; then info "$n/${#all[@]} $src -> $img"; continue; fi
    opt=(); [[ "$img" != *@sha256:* ]] || opt=(--keep-manifest-list=true)      # a digest stays the same only for the whole list
    from=$src
    for try in 1 2 3 4 5 6 7 8; do
      if [[ "$from" != *@sha256:* ]]; then from=$(linux_image "$src"); from=${from:-$src}; fi
      if out=$(spin "$n/${#all[@]} ${img##*/}" oc image mirror --max-per-registry=2 "${opt[@]}" "$from=${img%@sha256:*}"); then ok "$n/${#all[@]} $img"; out=""; break; fi
      if grep -qiE "unauthorized|authentication required|denied|no basic auth" <<<"$out"; then
        die "${IMAGE_REGISTRY%%/*} refuses the copy. Log in with a user that may write there, then run this again:  podman login ${IMAGE_REGISTRY%%/*}   (or docker login). It said: $(grep -iE "unauthorized|authentication required|denied|no basic auth" <<<"$out" | head -1 | cut -c1-300)"; fi
      grep -qiE "toomanyrequests|timeout|timed out|EOF|connection re|TLS handshake|50[0-9]" <<<"$out" || break
      (( try == 8 )) || sleep $((try * 5))
    done
    [[ -z "$out" ]] || { warn "$n/${#all[@]} $src: $(grep -i error <<<"$out" | head -1 | cut -c1-300)"; bad+=("${src##*/}")
      [[ "$img" != *@sha256:* ]] || info "     an image given by sha256 is copied for all its platforms. If this goes on:  skopeo copy --all docker://$src docker://${img%@sha256:*}:copy"; }
  done
  (( ${#bad[@]} == 0 )) || die "${#bad[@]} of ${#all[@]} not copied: ${bad[*]}. Run this again, or leave that app out. What is already there is not copied twice"
  [[ "$DRY_RUN" == true ]] || ok "all images are in $IMAGE_REGISTRY"
}

do_uninstall() {
  preflight; load_config; finalize_config
  [[ "$LEGACY" != pending ]] || helm -n "$NAMESPACE" status hub >/dev/null 2>&1 ||
    die "$NAMESPACE holds OL-Hub 3.x, which this installer did not install. Nothing was removed"
  local r rels ours=() a
  rels=$(releases) || exit 1
  # only the releases of this installer: other Helm releases in the namespace are not touched
  for r in $(printf '%s\n' "${APP_ORDER[@]}" "${APP_ALIAS[@]}" | reverse) hub keycloak postgres; do ! grep -qx -- "$r" <<<"$rels" || ours+=("$r"); done
  (( ${#ours[@]} )) || [[ "$PURGE" == true ]] || { info "Nothing of OL-Hub is installed in $NAMESPACE"; return 0; }
  section "Uninstall"
  info "Namespace:  $NAMESPACE on $(oc whoami --show-server)"
  info "Releases:   ${ours[*]:-<none>}"
  if [[ "$PURGE" == true ]]; then
    [[ "$LEGACY" == no ]] || die "--purge is not possible here: PostgreSQL / Keycloak still belong to the 3.x release '$LEGACY_RELEASE'. Uninstall without --purge, then decide about that release yourself"
    warn "This deletes ALL OpenLegacy data in namespace $NAMESPACE: $([[ "$BUNDLED_DB" != true ]] || echo "the database, ")every app's files, the keys and passwords."
    [[ "$BUNDLED_DB" == true ]] || warn "Your own database $DB_HOST/$DB_NAME is not touched. Its data cannot be read without the keys deleted here."
    warn "This cannot be undone."
    if [[ "$ASSUME_YES" != true ]]; then
      interactive || die "--purge needs a terminal to confirm (or -y)"
      ask_read a "Type the name of the namespace to delete everything: " || true
      [[ "$a" == "$NAMESPACE" ]] || stop_here
    fi
  else
    info "The data (volumes) and the secrets are kept: ./install.sh brings it all back."
    [[ "$LEGACY" == no ]] || info "PostgreSQL / Keycloak of the 3.x release stay. To go back to 3.x instead: ./install.sh rollback-3x <backup>"
    confirm "Remove OL-Hub and the apps?" || stop_here
    # the next install takes the Service and the data of 3.x over again
    [[ "$LEGACY" == no ]] || oc -n "$NAMESPACE" annotate secret ol-hub-secrets "$LEGACY_DONE-" >/dev/null 2>&1 || true
  fi
  for r in "${ours[@]}"; do helm_remove "$r"; done
  oc -n "$NAMESPACE" delete networkpolicy ol-hub-internal ol-hub-from-router --ignore-not-found >/dev/null 2>&1 || true
  if [[ "$PURGE" == true ]]; then
    oc -n "$NAMESPACE" delete configmap "$DB_CA_CONFIGMAP" --ignore-not-found >/dev/null 2>&1 || true
    local pvcs=(hub-enterprise-postgres) secs=(ol-db ol-hub-secrets ol-hub-admin-user ol-keycloak-admin)
    for a in "${APP_ORDER[@]}"; do pvcs+=("$a-data" "$(app_obj "$a")-data"); secs+=("$a-secrets" "$(app_obj "$a")-secrets"); done
    oc -n "$NAMESPACE" delete pvc "${pvcs[@]}" --ignore-not-found --timeout=120s >/dev/null && ok "volumes deleted"
    oc -n "$NAMESPACE" delete secret "${secs[@]}" --ignore-not-found >/dev/null && ok "secrets deleted"
    info "Namespace $NAMESPACE is kept, and so are the files in this folder: install.conf, the licence, generated/ and ol-hub-credentials.enc. They hold old passwords: delete them yourself when you do not need them"
  fi
}

LEGACY_MIGRATING=false; LICENSE_PENDING=false
on_exit() {
  local rc=$? j
  trap - EXIT; trap '' HUP TERM PIPE; set +e      # what follows must finish, also when nobody reads its output
  tty_restore
  for j in $(jobs -p); do kill "$j" 2>/dev/null; done   # helm marks its release as failed, so a re-run can go on
  wait 2>/dev/null
  if [[ -n "${NAMESPACE:-}" ]]; then
    rollback_undo
    psql_pod_down
    [[ "${CHECKED_ROOM:-false}" != true ]] || room_pods_down
    [[ "${CHECKED_IMAGES:-false}" != true ]] || oc -n "$NAMESPACE" delete pod "ol-check-images-$$" --wait=false --ignore-not-found >/dev/null 2>&1
  fi
  (( rc != 0 )) || exit 0
  case $CMD in install|add|remove|activate-license|create-tenant) ;; *) exit $rc ;; esac
  (( STEP > 0 )) || exit $rc     # nothing was started yet: the message above says it all
  if (( rc == 130 )); then printf '\n%sStopped (Ctrl+C).%s\n' "$C_YELLOW" "$C_RESET" >&2
  elif (( rc == 129 || rc == 143 )); then printf '\n%sStopped from outside (terminal closed, or ended by a signal).%s\n' "$C_YELLOW" "$C_RESET" >&2
  else printf '\n%sStep %s of %s stopped with an error.%s\n' "$C_RED" "$STEP" "$STEPS" "$C_RESET" >&2; fi
  if [[ "$LEGACY" == pending && "$DRY_RUN" != true ]]; then
    if [[ "$LEGACY_MIGRATING" == false && "$LEGACY_STOPPED" == true ]]; then
      oc -n "$NAMESPACE" scale deploy hub-enterprise --replicas="$LEGACY_REPLICAS" >/dev/null 2>&1 &&
        printf 'The database was not changed yet: the 3.x OL-Hub is started again.\n' >&2
    elif [[ "$LEGACY_MIGRATING" == true ]]; then
      legacy_where_it_stopped >&2
    fi
  fi
  printf 'Re-running ./install.sh is safe.  Help: ./install.sh status%s   ./install.sh logs <part>%s   README.md > Troubleshooting\n' "$NS_OPT" "$NS_OPT" >&2
  exit $rc
}

if [[ -z "$CMD" ]]; then if interactive && [[ "$DRY_RUN" != true ]]; then CMD=menu; else CMD=install; fi; fi
case $CMD in help) show_help; exit 0 ;; menu) keys_quiet; trap tty_restore EXIT; do_menu; exit 0 ;; esac
keys_quiet
trap on_exit EXIT
trap 'exit 130' INT; trap 'exit 129' HUP; trap 'exit 143' TERM      # a closed terminal or SSH session is a HUP
case $CMD in
  install)          do_install ;;
  add)              do_add ;;
  remove)           do_remove ;;
  status)           do_status ;;
  credentials)      load_installed; credentials_menu ;;
  start)            do_start ;;
  stop)             do_stop ;;
  restart)          do_restart ;;
  logs)             do_logs ;;
  activate-license) do_activate_license ;;
  check-keycloak)   load_installed; do_check_keycloak ;;
  sync-keycloak)    load_installed; do_sync_keycloak ;;
  keycloak-realm)   preflight; load_config; ask_missing_settings; finalize_config
                    ensure_namespace; ensure_all_secrets; write_realm_file; [[ "$KC_MODE" != external ]] || realm_import_help ;;
  create-tenant)    load_installed; create_tenant ;;
  set-secret)       (( ${#CMD_ARGS[@]} == 2 )) && [[ "${CMD_ARGS[1]}" == *=* ]] || die "usage: ./install.sh set-secret <app> KEY=VALUE"
                    load_installed; set_app_secret "${CMD_ARGS[0]}" "${CMD_ARGS[1]}" ;;
  list-images)      do_list_images ;;
  mirror-images)    do_mirror_images ;;
  rollback-3x)      (( ${#CMD_ARGS[@]} == 1 )) || die "Which backup? ./install.sh rollback-3x generated/backup-3x-<namespace>-<date>.sql.gz"
                    CMD_ARGS[0]=$(abs_path "${CMD_ARGS[0]}") && [[ -f "${CMD_ARGS[0]}" ]] || die "File not found: ${CMD_ARGS[0]}"
                    preflight; load_config; finalize_config
                    [[ "$LEGACY" != no ]] || die "$NAMESPACE has no 3.x release to go back to"
                    rollback_3x "${CMD_ARGS[0]}" ;;
  uninstall)        do_uninstall ;;
  *)                die "Unknown command '$CMD' (./install.sh help)" ;;
esac
