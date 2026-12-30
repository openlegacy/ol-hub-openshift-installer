#!/usr/bin/env bash
# The menu: what ./install.sh shows in a terminal. Every choice runs the same command a user could type
# (./install.sh <command>), in its own process, then comes back here. Same menu as the docker-compose installer.

MENU_KEYS=(); MENU_LABELS=()
menu_add() { MENU_KEYS+=("$1"); MENU_LABELS+=("$2"); }
menu_wait() { local x; ask_read x "Press Enter to return to the menu " || exit 0; }

menu_run() {   # one of this script's commands, then wait for Enter
  echo
  bash "$ROOT/install.sh" -c "$CONF_FILE" ${NAMESPACE_OPT:+-n "$NAMESPACE_OPT"} "$@" || true
  echo
  menu_wait
}

# Pick one component by number (restart / logs) -> MENU_PICK, "" for everything
menu_pick_component() {   # menu_pick_component "<title>"
  local all=(everything) c i choice
  mapfile -t -O 1 all < <(components)
  echo "$1"
  for i in "${!all[@]}"; do
    c=${all[$i]}
    if [[ "$c" == everything ]]; then printf '  %2d) everything\n' $((i + 1)); else printf '  %2d) %-16s %s\n' $((i + 1)) "$c" "$(app_name "$c")"; fi
  done
  ask_read choice "Choose a number: " || return 1
  choice=$(first_number "$choice")
  [[ -n "$choice" ]] && (( 10#$choice >= 1 && 10#$choice <= ${#all[@]} )) || return 1
  MENU_PICK=${all[$((10#$choice - 1))]}
  [[ "$MENU_PICK" != everything ]] || MENU_PICK=""
}

menu_add_apps() {
  local a rows=""
  for a in $(installable_apps); do in_list "$a" "${INSTALLED_APPS[@]}" || rows="$rows $a"; done
  [[ -n "$rows" ]] || { echo "Every app is installed already."; menu_wait; return 0; }
  echo; echo "     Apps that are not installed yet. Mark the ones to add."
  pick_apps add added "$rows" ""
  if [[ -z "$PICKED" ]]; then echo "     No app marked - nothing changes."; menu_wait; return 0; fi
  # shellcheck disable=SC2086
  menu_run add $PICKED
}
menu_remove_apps() {
  local purge=()
  (( ${#INSTALLED_APPS[@]} )) || { echo "No apps are installed."; menu_wait; return 0; }
  echo; echo "     The installed apps. Mark the ones to remove."
  pick_apps remove removed "${INSTALLED_APPS[*]}" ""
  if [[ -z "$PICKED" ]]; then echo "     No app marked - nothing changes."; menu_wait; return 0; fi
  echo
  if yes_no "     Also DELETE their data (cannot be undone)?" n; then purge=(--purge); fi
  # shellcheck disable=SC2086
  menu_run remove "${purge[@]}" $PICKED
}
menu_ask_file() {   # menu_ask_file "<question>" "<default>" -> MENU_FILE
  ask_read MENU_FILE "$1${2:+ [$2]}: " || return 1
  MENU_FILE=${MENU_FILE#[\"\']}; MENU_FILE=${MENU_FILE%[\"\']}; MENU_FILE=${MENU_FILE:-$2}
  [[ -n "$MENU_FILE" ]]
}

do_menu() {
  local installed running half logged_in choice key i line1 line2
  trap 'echo' INT     # Ctrl+C stops what runs (e.g. watching the logs), not the menu
  set_title "OL-Hub on OpenShift"
  tools_present
  while :; do
    load_config
    installed=false; running=false; half=false; LEGACY=no; INSTALLED_APPS=(); line2=""; logged_in=false
    printf '  Looking at the cluster...'
    if oc whoami >/dev/null 2>&1; then
      logged_in=true
      if [[ -n "$NAMESPACE" ]]; then
        snapshot_on
        detect_legacy
        if exists_deploy ol-hub; then
          if [[ "$LEGACY" == pending ]]; then half=true; else installed=true; fi
          finalize_config >/dev/null
          deploy_ready ol-hub && running=true
        fi
      fi
      line2="Cluster $(oc whoami --show-server 2>/dev/null | sed 's|^https://||')${NAMESPACE:+, namespace $NAMESPACE}"
    fi
    printf '\r\033[K'
    if [[ "$logged_in" == false ]]; then line1="${C_YELLOW}Not logged in to a cluster.${C_RESET} In this terminal: oc login <cluster>"
    elif [[ "$half" == true ]]; then line1="${C_YELLOW}The upgrade from 3.x is not finished${C_RESET} (\"Status\" says what is missing)"
    elif [[ "$LEGACY" == pending ]]; then line1="${C_YELLOW}Version 3.x is installed${C_RESET}: \"Upgrade\" brings it to $(image_tag "$IMAGE_HUB")"
    elif [[ "$installed" == false ]]; then line1="Not installed yet."
    elif [[ "$running" == true ]]; then line1="Running: https://$HUB_HOST"
    else line1="Installed, ${C_YELLOW}not running${C_RESET} (\"Status\" says why; \"Start everything\" after a stop)"; fi
    ol_banner "$line1" "$line2"

    MENU_KEYS=(); MENU_LABELS=()
    if [[ "$half" == true ]]; then
      menu_add install  "Continue the upgrade to $(image_tag "$IMAGE_HUB")"
      menu_add status   "Status - what is running?"
      menu_add creds    "Passwords and addresses"
      menu_add logs     "Watch the logs"
    elif [[ "$LEGACY" == pending ]]; then menu_add install "Upgrade to $(image_tag "$IMAGE_HUB") (shows the plan first)"
    elif [[ "$installed" == false ]]; then
      menu_add install  "Install OL-Hub"
      menu_add images   "List the images (for a cluster without internet)"
    else
      menu_add status   "Status - is everything running?"
      menu_add creds    "Passwords and addresses"
      menu_add open     "Open OL-Hub in the browser"
      menu_add add      "Add apps"
      menu_add remove   "Remove apps"
      if [[ "$running" == true ]]; then menu_add stop "Stop everything"; else menu_add start "Start everything"; fi
      menu_add restart  "Restart (everything or one part)"
      menu_add logs     "Watch the logs"
      menu_add install  "Install again: apply changed settings, upgrade or repair"
      menu_add license  "Add or replace the licence"
      menu_add keycloak "Check the sign-in settings (Keycloak)"
      menu_add images   "List the images (for a cluster without internet)"
      menu_add uninst   "Uninstall (keep the data)"
      [[ "$LEGACY" != no ]] || menu_add purge "Uninstall and DELETE all data (start over from the beginning)"
    fi
    menu_add help "Help: every command"
    for i in "${!MENU_KEYS[@]}"; do printf '  %2d) %s\n' $((i + 1)) "${MENU_LABELS[$i]}"; done
    printf '   0) Exit\n\n'

    ask_read choice "What do you want to do? Type a number: " || exit 0
    choice=$(first_number "$choice")
    [[ -n "$choice" ]] || { echo "Please type one of the numbers."; continue; }
    (( 10#$choice != 0 )) || exit 0
    (( 10#$choice <= ${#MENU_KEYS[@]} )) || { echo "There is no number $choice."; continue; }
    key=${MENU_KEYS[$((10#$choice - 1))]}
    case $key in
      install)  menu_run install ;;
      status)   menu_run status ;;
      creds)    menu_run credentials ;;
      open)     open_url "https://$HUB_HOST"; sleep 1 ;;
      add)      menu_add_apps ;;
      remove)   menu_remove_apps ;;
      start)    menu_run start ;;
      stop)     menu_run stop ;;
      restart)  if menu_pick_component "Restart what?"; then menu_run restart ${MENU_PICK:+"$MENU_PICK"}; else echo "Not a number from the list."; fi ;;
      logs)     if menu_pick_component "Logs of what?"; then info "Ctrl+C stops watching and brings you back here"; menu_run logs ${MENU_PICK:+"$MENU_PICK"}
                else echo "Not a number from the list."; fi ;;
      license)  if menu_ask_file "Licence file" "$([[ ! -f "$ROOT/master-license.jwt" ]] || echo master-license.jwt)"; then menu_run activate-license "$MENU_FILE"; fi ;;
      keycloak) menu_run check-keycloak ;;
      images)   menu_run list-images ;;
      uninst)   menu_run uninstall ;;
      purge)    menu_run uninstall --purge ;;
      help)     show_help; menu_wait ;;
    esac
  done
}
