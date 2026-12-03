# shellcheck shell=bash
# Shared helpers for provisioning and verify scripts. Sourced, never executed.
set -Eeuo pipefail
shopt -s nullglob

ARTIFACT_DIR=${ARTIFACT_DIR:-/var/tmp/build}   # downloaded as output/build/
SCRIPT_NAME=$(basename "${BASH_SOURCE[1]:-$0}")

log() { printf '%s [%s] %s\n' "$(date -u +%FT%TZ)" "$SCRIPT_NAME" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

_on_err() {
  local rc=$? line=$1 cmd=$2
  log "FAILED rc=$rc at line $line: $cmd"
  mkdir -p "$ARTIFACT_DIR" 2>/dev/null && \
    printf '%s failed rc=%s line=%s cmd=%s\n' "$SCRIPT_NAME" "$rc" "$line" "$cmd" >> "$ARTIFACT_DIR/build-status" || true
  # set -E runs this trap inside $(...) too, where exit leaves only the subshell: a line like
  # echo "x=$(failing)" still succeeds and the script carries on to exit 0. Stop the script.
  ((BASH_SUBSHELL == 0)) || kill -USR1 "$$"
  exit "$rc"
}
trap '_on_err "$LINENO" "$BASH_COMMAND"' ERR
trap 'exit 1' USR1

require_root() { [[ $EUID -eq 0 ]] || die "must run as root"; }

mark_done() {
  mkdir -p "$ARTIFACT_DIR"
  printf '%s ok %s\n' "$SCRIPT_NAME" "$(date -u +%FT%TZ)" >> "$ARTIFACT_DIR/build-status"
}
