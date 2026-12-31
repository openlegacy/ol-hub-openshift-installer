#!/usr/bin/env bash
# The app list the user marks: one row per app, [x] = marked. Used by the install questions and by the menu's
# "Add apps" / "Remove apps". Same list and keys as the docker-compose installer.
#
#      [x] = will be installed
#    > [x] OL Integration
#      [ ] DataIQ batch     needs DataIQ
#      ...
#      7 apps will be installed
#
# Keys: Up/Down move, Space or X marks or unmarks, A marks all, N marks none, Enter accepts the list.
# An app that is not a choice (pick_apps, 5th argument) is shown without the brackets, with the reason, and stays marked.
# A terminal that cannot move the cursor (TERM=dumb) gets the same list with numbers to type instead.

PICK_FIXED=""; PICK_FIXED_NOTE=""

needed_by() {   # NEEDED_BY = the apps that need app $1
  local a; NEEDED_BY=""
  for a in "${APP_ORDER[@]}"; do
    # shellcheck disable=SC2086
    if in_list "$1" ${APP_DEPS[$a]:-}; then NEEDED_BY="$NEEDED_BY $a"; fi
  done
}

# Mark or unmark one app and keep the list consistent:
#   add mode    marking an app marks the apps it needs; unmarking one unmarks the apps that need it
#   remove mode the opposite: removing an app removes the apps that need it; keeping one keeps what it needs
# shellcheck disable=SC2086
pick_set() {   # pick_set <app> on|off
  local todo=$1 a d next keep
  while [[ -n "${todo// /}" ]]; do
    next=""
    for a in $todo; do
      in_list "$a" $PICK_ROWS || continue
      if [[ "$2" == on ]]; then
        in_list "$a" $PICKED && continue
        PICKED="$PICKED $a"
        if [[ "$PICK_MODE" == add ]]; then next="$next ${APP_DEPS[$a]:-}"; else needed_by "$a"; next="$next $NEEDED_BY"; fi
      else
        in_list "$a" $PICKED || continue
        [[ "$a" != "$PICK_FIXED" ]] || continue
        keep=""
        for d in $PICKED; do [[ "$d" == "$a" ]] || keep="$keep $d"; done
        PICKED=$keep
        if [[ "$PICK_MODE" == add ]]; then needed_by "$a"; next="$next $NEEDED_BY"; else next="$next ${APP_DEPS[$a]:-}"; fi
      fi
    done
    todo=$next
  done
  next=""
  for a in $PICK_ROWS; do if in_list "$a" $PICKED; then next="$next $a"; fi; done
  PICKED=${next# }
}

pick_count_line() {   # -> PICK_COUNT
  local -a n; read -ra n <<<"$PICKED"
  case ${#n[@]} in
    0) if [[ "$PICK_VERB" == installed ]]; then PICK_COUNT="No apps marked: only OL-Hub will be installed"
       else PICK_COUNT="No apps marked: nothing will be $PICK_VERB"; fi ;;
    1) PICK_COUNT="1 app will be $PICK_VERB" ;;
    *) PICK_COUNT="${#n[@]} apps will be $PICK_VERB" ;;
  esac
}

# shellcheck disable=SC2086
pick_mark() {   # pick_mark <app> -> mark
  mark="[ ]"; if in_list "$1" $PICKED; then mark="[x]"; fi
  [[ "$1" != "$PICK_FIXED" ]] || mark=" x "
}

pick_draw() {   # pick_draw first|again|final
  local i mark
  [[ "$1" == first ]] || printf '\033[%dA' "$PICK_LINES"
  for i in "${!PICK_APP[@]}"; do
    pick_mark "${PICK_APP[$i]}"
    if [[ "$1" != final && $i -eq $PICK_CUR ]]; then
      printf '\r\033[K     %s>%s %s %s%-16s%s %s\n' "$C_ORANGE$C_BOLD" "$C_RESET" "$mark" "$C_BOLD" "${PICK_NAME[$i]}" "$C_RESET" "${PICK_NOTE[$i]}"
    else
      printf '\r\033[K       %s %-16s %s\n' "$mark" "${PICK_NAME[$i]}" "${PICK_NOTE[$i]}"
    fi
  done
  pick_count_line
  printf '\r\033[K     %s\n' "$PICK_COUNT"
}

# Read one key -> KEY: up, down, toggle, all, none, done or other
pick_key() {
  local c n
  KEY=other
  IFS= read -rsn1 -d '' c || { KEY=done; return 0; }
  case $c in
    $'\n'|$'\r') KEY=done ;;
    # the letter keys also work with the keyboard in Hebrew
    ' '|x|X|ס) KEY=toggle ;;
    a|A|ש) KEY=all ;;
    n|N|מ) KEY=none ;;
    k|K|ל) KEY=up ;;
    j|J|ח) KEY=down ;;
    $'\033')
      IFS= read -rsn1 -d '' -t 1 c || return 0
      case $c in
        '['|O)
          while IFS= read -rsn1 -d '' -t 1 c; do
            printf -v n '%d' "'$c"
            if (( n >= 64 && n <= 126 )); then
              case $c in A) KEY=up ;; B) KEY=down ;; esac
              break
            fi
          done ;;
        ']'|P|_|'^')
          while IFS= read -rsn1 -d '' -t 1 c; do
            case $c in $'\a') break ;; $'\033') IFS= read -rsn1 -d '' -t 1 c || true; break ;; esac
          done ;;
      esac ;;
  esac
}

# shellcheck disable=SC2086
pick_toggle() { if in_list "$1" $PICKED; then pick_set "$1" off; else pick_set "$1" on; fi; }

# shellcheck disable=SC2086
pick_by_number() {
  local i mark ans
  while :; do
    for i in "${!PICK_APP[@]}"; do
      pick_mark "${PICK_APP[$i]}"
      printf '     %2d %s %-16s %s\n' $((i + 1)) "$mark" "${PICK_NAME[$i]}" "${PICK_NOTE[$i]}"
    done
    pick_count_line
    printf '     %s\n' "$PICK_COUNT"
    ask_read ans "     Type a number to mark or unmark that app, or press Enter when the list is right: " || return 0
    [[ -n "$ans" ]] || return 0
    ans=$(first_number "$ans")
    [[ -n "$ans" ]] || { echo "     Please type the number in front of the app."; continue; }
    if (( ans < 1 || ans > ${#PICK_APP[@]} )); then echo "     There is no number $ans."; continue; fi
    if [[ "${PICK_APP[$((ans - 1))]}" == "$PICK_FIXED" ]]; then echo "     ${PICK_NAME[$((ans - 1))]} is $PICK_FIXED_NOTE."; continue; fi
    pick_toggle "${PICK_APP[$((ans - 1))]}"
    echo
  done
}

# pick_apps add|remove <verb> "<apps to list>" "<apps marked at the start>" [<app that is not a choice> <why>] -> PICKED
#   verb: installed | added | removed  (the legend says: [x] = will be <verb>)
pick_apps() {
  PICK_MODE=$1; PICK_VERB=$2; PICK_ROWS=$3; PICKED=""; PICK_FIXED=${5:-}; PICK_FIXED_NOTE=${6:-}
  local a up=Up down=Down done_text="done"
  PICK_APP=(); PICK_NAME=(); PICK_NOTE=()
  for a in $PICK_ROWS; do
    PICK_APP+=("$a"); PICK_NAME+=("$(app_name "$a")")
    if [[ "$a" == "$PICK_FIXED" ]]; then PICK_NOTE+=("$PICK_FIXED_NOTE")
    elif [[ -n "${APP_DEPS[$a]:-}" ]]; then PICK_NOTE+=("needs $(app_names "${APP_DEPS[$a]}")"); else PICK_NOTE+=(""); fi
  done
  (( ${#PICK_APP[@]} )) || { echo "     (no apps to choose)"; return 0; }
  for a in $4 $PICK_FIXED; do pick_set "$a" on; done
  PICK_LINES=$(( ${#PICK_APP[@]} + 1 )); PICK_CUR=0

  printf '     [x] = will be %s\n' "$PICK_VERB"
  if [[ "${TERM:-dumb}" == dumb || "${OLHUB_NUMBERED_LIST:-}" == 1 ]]; then echo; pick_by_number; return 0; fi
  case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) up="↑"; down="↓" ;; esac
  [[ "$PICK_VERB" != removed ]] || done_text="remove the marked apps"
  printf '     %s %s move    Space or X mark / unmark    A all    N none    Enter %s\n\n' "$up" "$down" "$done_text"
  printf '\033[?1004l'
  flush_input
  pick_draw first
  while :; do
    pick_key
    case $KEY in
      up)     PICK_CUR=$(( (PICK_CUR + ${#PICK_APP[@]} - 1) % ${#PICK_APP[@]} )) ;;
      down)   PICK_CUR=$(( (PICK_CUR + 1) % ${#PICK_APP[@]} )) ;;
      toggle) pick_toggle "${PICK_APP[$PICK_CUR]}" ;;
      all)    for a in $PICK_ROWS; do pick_set "$a" on; done ;;
      none)   for a in $PICK_ROWS; do pick_set "$a" off; done ;;
      done)   pick_draw final; return 0 ;;
      *)      continue ;;
    esac
    pick_draw again
  done
}
