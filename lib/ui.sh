#!/usr/bin/env bash
# What the user sees: messages, colours, the spinner, questions. The same look and answers as the
# docker-compose installer (ol-hub-docker-installer, lib/common.sh) - keep the two in step.

C_RESET=$'\033[0m'; C_BLUE=$'\033[1;36m'; C_GREEN=$'\033[0;32m'; C_YELLOW=$'\033[1;33m'; C_RED=$'\033[0;31m'
C_BOLD=$'\033[1m'
# OpenLegacy orange (#E96B0F): exact where the terminal says it has 24-bit colour, else the nearest of 256
case "${COLORTERM:-}" in
  truecolor|24bit) C_ORANGE=$'\033[38;2;233;107;15m' ;;
  *)               C_ORANGE=$'\033[38;5;166m' ;;
esac
[[ -t 1 ]] || { C_RESET=; C_BLUE=; C_GREEN=; C_YELLOW=; C_RED=; C_BOLD=; C_ORANGE=; }

set_title() { [[ -t 1 ]] && printf '\033]0;%s\007' "$1"; return 0; }

# The OL Hub mark - an orange cube - with the title and two status lines
ol_banner() {   # ol_banner "<status>" ["<second status line>"]
  local o=$C_ORANGE r=$C_RESET
  printf '\n%s      ____%s\n' "$o" "$r"
  printf '%s     /\\   \\%s      %sOL-Hub%s\n' "$o" "$r" "$C_BOLD" "$r"
  printf '%s    /  \\___\\%s     OpenShift installer\n' "$o" "$r"
  printf '%s    \\  /   /%s     %s\n' "$o" "$r" "$1"
  printf '%s     \\/___/%s      %s\n\n' "$o" "$r" "${2:-}"
}

log()     { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*"; }
info()    { log "${C_BLUE}INFO${C_RESET}  $*"; }
ok()      { log "${C_GREEN}OK${C_RESET}    $*"; }
warn()    { log "${C_YELLOW}WARN${C_RESET}  $*" >&2; }
die()     { log "${C_RED}ERROR${C_RESET} $*" >&2; exit 1; }
section() { printf '\n%s== %s ==%s\n' "$C_BLUE" "$*" "$C_RESET"; }
stop_here() { info "Stopped - nothing was changed"; exit 0; }   # the user said no: not an error

interactive() { [[ -t 0 && -t 1 && "${ASSUME_YES:-false}" != true ]]; }
need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is required but not installed.${2:+ $2}"; }

# ---- spinner ---------------------------------------------------------------------------------------------
case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
  *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) SPIN_CHARS=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) ;;
  *) SPIN_CHARS=('|' '/' '-' '\') ;;
esac
SPIN_I=0
spin_on() { [[ -t 2 && -n "$C_RESET" ]]; }   # a terminal on stderr: the spinner never goes into captured output
status_line() {
  spin_on || return 0
  local text=$* width=${COLUMNS:-0}
  (( width > 20 )) || width=$(tput cols 2>/dev/null || echo 80)
  SPIN_I=$(( (SPIN_I + 1) % ${#SPIN_CHARS[@]} ))
  # one line only: a longer one would wrap and leave a trail
  printf '\r  %s%s%s %s\033[K' "$C_BLUE" "${SPIN_CHARS[$SPIN_I]}" "$C_RESET" "${text:0:$((width - 6))}" >&2
}
status_clear() { spin_on && printf '\r\033[K' >&2; return 0; }

# Run a command (or function) with a spinner; its output is shown when it ends, its exit code returned.
# On a terminal it runs in a subshell: variables it sets are lost.
spin() {   # spin "<message>" <command> [args...]
  local msg=$1; shift
  if ! spin_on; then "$@" 2>&1; return; fi
  local tmp pid rc=0 start=$SECONDS
  mkdir -p "$GEN"; tmp=$(mktemp "$GEN/.spin.XXXXXX")
  ( "$@" ) > "$tmp" 2>&1 < /dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do status_line "$msg  $((SECONDS - start))s"; sleep 0.2; done
  wait "$pid" || rc=$?
  status_clear
  cat "$tmp"; rm -f "$tmp"
  return "$rc"
}

# ---- questions -------------------------------------------------------------------------------------------
lower() { printf '%s' "${1,,}"; }
trim()  { local s=$1; s=${s#"${s%%[![:space:]]*}"}; s=${s%"${s##*[![:space:]]}"}; printf '%s' "$s"; }

# Throw away keys and terminal replies that arrived before the question
flush_input() {
  [[ -t 0 ]] || return 0
  local junk
  while read -r -s -t 0.15 -n 1000 junk 2>/dev/null; do :; done
  return 0
}
clean_answer() { printf '%s' "$1" | sed $'s/\033\\[[0-9;?]*[A-Za-z~]//g; s/\033[]PX^_][^\a\033]*\a\\{0,1\\}//g' | tr -d '\000-\037\177'; }

# Keys pressed while the installer works are not shown; questions show the typing while they wait. The terminal
# is set back as it was when the script ends.
TTY_SAVED=""
keys_quiet() { [[ -t 0 ]] || return 0; TTY_SAVED=$(stty -g 2>/dev/null) || { TTY_SAVED=""; return 0; }; stty -echo 2>/dev/null || true; }
keys_echo()  { [[ -z "$TTY_SAVED" ]] || stty echo 2>/dev/null || true; }
keys_hide()  { [[ -z "$TTY_SAVED" ]] || stty -echo 2>/dev/null || true; }
tty_restore() { [[ -z "$TTY_SAVED" ]] || stty "$TTY_SAVED" 2>/dev/null || true; }

ask_read() {   # ask_read VAR "prompt" -> 1 at end of input
  local __v=$1 __a="" __rc=0
  [[ ! -t 1 ]] || printf '\033[?1004l'   # no focus reports typed into the answer
  flush_input
  keys_echo
  read -r -p "$2" __a || __rc=1
  keys_hide
  __a=$(trim "$(clean_answer "$__a")")
  printf -v "$__v" '%s' "$__a"
  return $__rc
}
ask_secret() {   # ask_secret VAR "prompt": what is typed is not shown
  local __v=$1 __a=""
  flush_input
  read -r -s -p "$2" __a || true
  echo
  printf -v "$__v" '%s' "$__a"
}
first_number() { local w; for w in $(printf '%s' "$1" | tr -c '0-9' ' '); do printf '%s' "$w"; return 0; done; }

# y or n from an answer, "" when unclear. With the keyboard still in Hebrew the Y and N keys type ט and מ.
yes_no_word() {
  local w y=false n=false s=$1
  s=${s//כן/ y }; s=${s//לא/ n }; s=${s//ט/ y }; s=${s//מ/ n }
  for w in $(lower "$s" | tr -c 'a-z0-9' ' '); do
    case $w in y|yes) y=true ;; n|no) n=true ;; esac
  done
  if $y && ! $n; then printf y; elif $n && ! $y; then printf n; fi
}
other_alphabet() { printf '%s' "$1" | LC_ALL=C grep -q '[^ -~]'; }

ask() {   # ask VAR "question" "default"  (no terminal or -y: the default)
  local __var=$1 __q=$2 __def=${3:-} __ans=
  if interactive; then ask_read __ans "$__q${__def:+ [$__def]}: " || true; fi
  printf -v "$__var" '%s' "${__ans:-$__def}"
}

confirm() {   # confirm "question" -> 0 on yes (no terminal or -y: yes)
  interactive || return 0
  yes_no "$1" n
}

yes_no() {   # yes_no "question" y|n -> 0 on yes; asks again until the answer is clear
  local q=$1 def=$2 hint a typed
  [[ "$def" == y ]] && hint="[Y/n]" || hint="[y/N]"
  while :; do
    ask_read a "$q $hint: " || { [[ -n "$a" ]] || a=$def; }
    typed=$a
    if [[ -z "$a" ]]; then a=$def; else a=$(yes_no_word "$a"); fi
    case $a in y) return 0 ;; n) return 1 ;; esac
    if other_alphabet "$typed"; then
      echo "     Please answer y (yes) or n (no) - the keyboard is typing another language: switch it to English."
    else
      echo "     Please answer y (yes) or n (no)."
    fi
  done
}

q_heading() { printf '\n  %s%s%s\n' "$C_BOLD" "$1" "$C_RESET"; }

# A path as the user typed it (relative to the folder they ran the installer from) -> absolute path
abs_path() {   # returns 1 when its folder does not exist
  local p=$1 d
  p=$(native_path "${p/#\~\//$HOME/}")
  is_full_path "$p" || p="${CALLER_DIR:-$ROOT}/$p"
  d=$(cd "$(dirname "$p")" 2>/dev/null && pwd) || { printf '%s' "$1"; return 1; }
  printf '%s/%s' "$d" "$(basename "$p")"
}

open_url() {
  case "$(uname -s)" in
    Darwin) open "$1" >/dev/null 2>&1 && return 0 ;;
    MINGW*|MSYS*|CYGWIN*) cmd.exe /c start "" "$1" >/dev/null 2>&1 && return 0 ;;
    Linux)
      if grep -qi microsoft /proc/version 2>/dev/null; then (cd /mnt/c 2>/dev/null; cmd.exe /c start "" "$1" >/dev/null 2>&1) && return 0
      elif command -v xdg-open >/dev/null 2>&1; then xdg-open "$1" >/dev/null 2>&1 & return 0; fi ;;
  esac
  info "Open $1 in your browser"
}
