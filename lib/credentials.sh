#!/usr/bin/env bash
# Credentials: show them (the user picks which), save them in an encrypted file, open that file again.
#
# The encrypted file is ol-hub-credentials.enc: AES-256 with a key derived from the user's password (PBKDF2,
# 200000 rounds), base64 text - the same as the docker-compose installer's. Without this script it opens with:
#   openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -a -in ol-hub-credentials.enc
# The secrets in the namespace stay the source of every password; the file is a copy to keep somewhere safe.

CRED_FILE="$ROOT/ol-hub-credentials.enc"
CRED_HEADER="OpenLegacy Hub - credentials"
ENC_ARGS=(-aes-256-cbc -pbkdf2 -iter 200000 -a)
CRED_KINDS=(hub keycloak coreiq atomiq api database)

# One block per kind of credential; prints nothing when it does not apply
cred_block() {   # cred_block <hub|keycloak|coreiq|atomiq|api|database>
  local pw
  case $1 in
    hub)
      echo "OpenLegacy Hub - sign in here. Every app in the Hub uses this same sign-in."
      echo "    address   https://$HUB_HOST"
      pw=$(secret_value ol-hub-admin-user password)
      if [[ "$KC_MODE" == existing || -z "$pw" ]]; then echo "    user      the users and passwords you had before the upgrade"
      else
        echo "    user      $HUB_ADMIN_USER"
        echo "    password  $pw"
        [[ "$KC_MODE" != external ]] || echo "              (if you imported generated/$REALM_FILE_NAME; else as set in your Keycloak)"
      fi ;;
    keycloak)
      echo "Keycloak admin console - for administrators only (users, sign-in settings)."
      echo "    address   $KC_PUBLIC/admin"
      case $KC_MODE in
        external) echo "    user      your own Keycloak: ask its administrator" ;;
        existing) echo "    user      $(secret_value hub-enterprise-keycloak KEYCLOAK_ADMIN)"
                  echo "    password  $(secret_value hub-enterprise-keycloak KEYCLOAK_ADMIN_PASSWORD)" ;;
        *)        echo "    user      $(secret_value ol-keycloak-admin username)"
                  echo "    password  $(secret_value ol-keycloak-admin password)" ;;
      esac ;;
    coreiq)
      in_list ol-coreiq "${SELECTED_APPS[@]}" || return 0
      echo "CoreIQ admin panel - sign in to the Hub first; the panel asks for this passkey."
      echo "    address   https://$HUB_HOST/ol-coreiq/admin"
      echo "    passkey   $(secret_value coreiq-secrets ADMIN_PASSKEY)" ;;
    atomiq)
      in_list ol-atomiq "${SELECTED_APPS[@]}" || return 0
      echo "AtomIQ admin passkey - for AtomIQ's admin functions (sign in to the Hub first)."
      echo "    address   https://$HUB_HOST/ol-atomiq"
      echo "    passkey   $(secret_value atomiq-secrets ADMIN_PASSKEY)" ;;
    api)
      in_list ol-code "${SELECTED_APPS[@]}" || in_list ol-terminal "${SELECTED_APPS[@]}" || in_list ol-coreiq "${SELECTED_APPS[@]}" || return 0
      echo "App API admin accounts (technical) - not for the browser. Each app has its own admin account for"
      echo "its admin API (/api/v1/admin/...); the installer generates a different password for each."
      if in_list ol-code "${SELECTED_APPS[@]}"; then
        pw=$(secret_value ol-code-secrets OL_ADMIN)
        printf '    %-12s user %-10s password %s\n' "OL Code" "${pw:-openlegacy}" "$(secret_value ol-code-secrets OL_PASSWORD)"; fi
      if in_list ol-terminal "${SELECTED_APPS[@]}"; then
        printf '    %-12s user %-10s password %s\n' "OL Terminal" "$(secret_value ol-terminal-secrets OL_ADMIN)" "$(secret_value ol-terminal-secrets OL_PASSWORD)"; fi
      if in_list ol-coreiq "${SELECTED_APPS[@]}"; then
        printf '    %-12s user %-10s password %s\n' "CoreIQ" "$(secret_value coreiq-secrets OL_ADMIN)" "$(secret_value coreiq-secrets OL_PASSWORD)"; fi ;;
    database)
      [[ "$BUNDLED_DB" == true ]] || return 0
      echo "PostgreSQL database - only reachable inside the cluster (Service hub-enterprise-postgres:5432)."
      echo "    database  $DB_NAME"
      echo "    user      $DB_USER"
      echo "    password  $(secret_value ol-db OL_DB_PASSWORD)" ;;
  esac
}
cred_label() {
  case $1 in
    hub)      echo "OpenLegacy Hub - sign in here (all apps use this sign-in)" ;;
    keycloak) echo "Keycloak admin console (administrators)" ;;
    coreiq)   echo "CoreIQ admin panel passkey" ;;
    atomiq)   echo "AtomIQ admin passkey" ;;
    api)      echo "App API admin accounts (technical)" ;;
    database) echo "PostgreSQL database" ;;
  esac
}
cred_all() {
  local k out
  for k in "${CRED_KINDS[@]}"; do
    out=$(cred_block "$k")
    [[ -z "$out" ]] || printf '%s\n\n' "$out"
  done
}

# Ask for a new password (twice) and write every credential to the encrypted file. Enter = skip.
save_cred_file() {
  local pw pw2
  echo "  The file is protected with a password you choose now. Keep that password safe:"
  echo "  without it the file cannot be opened."
  while :; do
    ask_secret pw "  Password for the file (at least 8 characters, Enter = skip): "
    if [[ -z "$pw" ]]; then info "Not saved. Later: ./install.sh credentials, then \"Save\"."; return 0; fi
    if (( ${#pw} < 8 )); then echo "  At least 8 characters, please."; continue; fi
    ask_secret pw2 "  The same password again: "
    [[ "$pw" == "$pw2" ]] && break
    echo "  The two passwords are different. Again, please."
  done
  if { printf '%s (%s, saved %s)\n\n' "$CRED_HEADER" "$NAMESPACE" "$(date '+%Y-%m-%d %H:%M')"; cred_all; } \
     | ( umask 077; OLHUB_FILE_PW=$pw openssl enc "${ENC_ARGS[@]}" -pass env:OLHUB_FILE_PW > "$CRED_FILE.tmp" 2>/dev/null ) && [[ -s "$CRED_FILE.tmp" ]]; then
    mv "$CRED_FILE.tmp" "$CRED_FILE"
    ok "saved: $(basename "$CRED_FILE") in this folder (encrypted)"
  else
    rm -f "$CRED_FILE.tmp"; warn "openssl could not encrypt the file"
  fi
}

# Ask for the file's password and show what is inside
open_cred_file() {
  local pw plain
  [[ -f "$CRED_FILE" ]] || { warn "There is no encrypted file yet (choose \"Save\" first)."; return 0; }
  ask_secret pw "  Password of $(basename "$CRED_FILE"): "
  plain=$(OLHUB_FILE_PW=$pw openssl enc -d "${ENC_ARGS[@]}" -pass env:OLHUB_FILE_PW -in "$CRED_FILE" 2>/dev/null | tr -d '\000' || true)
  case $plain in
    "$CRED_HEADER"*) echo; printf '%s\n' "$plain" | sed 's/^/  /' ;;
    *) warn "Wrong password (or the file is damaged)." ;;
  esac
}

# The user picks what to see by number. Without a terminal: the addresses, and where the passwords are.
credentials_menu() {
  local keys=() k i choice n
  if ! interactive; then
    info "Hub:       https://$HUB_HOST"
    info "Keycloak:  $KC_PUBLIC/admin"
    info "Passwords are shown only in a terminal: ./install.sh credentials. They are in the secrets of namespace $NAMESPACE"
    return 0
  fi
  for k in "${CRED_KINDS[@]}"; do [[ -z "$(cred_block "$k")" ]] || keys+=("$k"); done
  keys+=(all save)
  [[ ! -f "$CRED_FILE" ]] || keys+=(open)
  while :; do
    section "Passwords and addresses"
    echo "Which credentials do you want to see?"
    i=1
    for k in "${keys[@]}"; do
      case $k in
        all)  printf '  %2d) %s\n' $i "All of the above" ;;
        save) if [[ -f "$CRED_FILE" ]]; then printf '  %2d) %s\n' $i "Update the encrypted file ($(basename "$CRED_FILE"))"
              else printf '  %2d) %s\n' $i "Save all of them in an encrypted file"; fi ;;
        open) printf '  %2d) %s\n' $i "Open the encrypted file ($(basename "$CRED_FILE"))" ;;
        *)    printf '  %2d) %s\n' $i "$(cred_label "$k")" ;;
      esac
      i=$((i + 1))
    done
    printf '   0) Back\n'
    ask_read choice "Choose a number: " || return 0
    choice=$(first_number "$choice")
    [[ -n "$choice" ]] || { echo "Please type one of the numbers."; continue; }
    (( 10#$choice != 0 )) || return 0
    (( 10#$choice <= ${#keys[@]} )) || { echo "There is no number $choice."; continue; }
    k=${keys[$((10#$choice - 1))]}
    echo
    case $k in
      all)  cred_all | sed 's/^/  /' ;;
      save) save_cred_file
            if [[ -f "$CRED_FILE" ]] && ! in_list open "${keys[@]}"; then keys+=(open); fi ;;
      open) open_cred_file ;;
      *)    cred_block "$k" | sed 's/^/  /' ;;
    esac
    echo
    ask_read n "Press Enter to continue " || return 0
  done
}
