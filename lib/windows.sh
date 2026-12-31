#!/usr/bin/env bash
# Git Bash on Windows. oc, helm, jq, openssl and curl are Windows programs there: they do not know the folder /tmp,
# some end their lines with CR LF, and Git Bash rewrites what looks like a path in their arguments. Everything that
# is different there is in this file. On Linux, macOS and WSL it changes nothing.

native_path() { printf '%s' "$1"; }        # a path the way the programs of this computer read it
is_full_path() { [[ "$1" == /* ]]; }

case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) ;; *) return 0 ;; esac

command -v cygpath >/dev/null 2>&1 || { echo "Run this in Git Bash (Git for Windows)" >&2; exit 1; }
native_path() { cygpath -m -- "$1"; }      # C:\Users\me\x and /c/Users/me/x -> C:/Users/me/x
is_full_path() { [[ "$1" == /* || "$1" == [A-Za-z]:/* ]]; }
pwd() { builtin pwd -W; }                  # C:/..., so that every path made from it works everywhere

ROOT=$(native_path "$ROOT"); CONF_FILE="$ROOT/install.conf"; GEN="$ROOT/generated"; GLOBAL="$GEN/global-values.yaml"
TMPDIR=$(native_path "${TMPDIR:-/tmp}"); export TMPDIR      # mktemp

# Arguments stay as they are: /opt/keycloak is a path in a pod, not on this computer. The same for this password
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' MSYS2_ENV_CONV_EXCL='OLHUB_FILE_PW'

# Without this a CR gets into what is read, also into the passwords the installer makes.
# Only for what is installed, so that need() still says what is missing
if command -v jq >/dev/null 2>&1; then jq() { command jq -b "$@"; }; fi
if command -v openssl >/dev/null 2>&1; then openssl() { command openssl "$@" | tr -d '\r'; return "${PIPESTATUS[0]}"; }; fi
if command -v curl >/dev/null 2>&1; then
  curl() {   # Windows' own TLS refuses a private CA that publishes no revocation list. Like a browser, go on then
    local a args=()
    for a in "$@"; do [[ "$a" != /dev/null ]] || a=NUL; args+=("$a"); done
    command curl --ssl-revoke-best-effort "${args[@]}"
  }
fi
