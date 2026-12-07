# shellcheck shell=bash
# Shared test helpers: the mock Prism Central and assertions. Source it after setting ROOT
# and S (the stream under test).
WORK=$(mktemp -d)
MOCK_PID=""
cleanup() { [[ -z $MOCK_PID ]] || kill "$MOCK_PID" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT
PASS=0; FAIL=0

# start_mock STATE_JSON: start tests/mock-pc.py with that initial state and point the tools
# at it (NUTANIX_API_BASE, a dummy API key).
start_mock() {
  local port
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  printf '%s' "$1" > "$WORK/state.json"
  python3 "$ROOT/tests/mock-pc.py" "$port" "$WORK/state.json" &
  MOCK_PID=$!
  export NUTANIX_API_BASE=http://127.0.0.1:$port NUTANIX_API_KEY=test-key
  unset NUTANIX_USERNAME NUTANIX_PASSWORD NUTANIX_ENDPOINT
  for _ in $(seq 50); do curl -fs "$NUTANIX_API_BASE/mock/state" >/dev/null && return; sleep 0.1; done
  echo "mock did not start" >&2; exit 1
}
stop_mock() { kill "$MOCK_PID" 2>/dev/null || true; wait "$MOCK_PID" 2>/dev/null || true; MOCK_PID=""; }
fault() { curl -fs -X POST -d "$1" "$NUTANIX_API_BASE/mock/faults" >/dev/null; }

# state NAME [STREAM]: latest | revoked | verified | none (empty if the image is gone)
state() {
  curl -fs "$NUTANIX_API_BASE/mock/state" | jq -r --arg n "$1" --arg s "${2:-$S}" '
    (.categories | map({(.extId): "\(.key)=\(.value)"}) | add // {}) as $c
    | .images[] | select(.name == $n) | [.categoryExtIds[] | $c[.]] as $t
    | if ($t | index("image-channel=\($s)-latest")) then "latest"
      elif ($t | index("image-channel=\($s)-revoked")) then "revoked"
      elif ($t | index("image-stream=\($s)")) then "verified" else "none" end'
}
latest_count() {
  curl -fs "$NUTANIX_API_BASE/mock/state" | jq --arg v "$S-latest" '
    (.categories | map(select(.key == "image-channel" and .value == $v) | .extId)) as $ids
    | [.images[] | select(.categoryExtIds | any(. as $x | $ids | index($x)))] | length'
}

# t NAME EXPECTED_EXIT CMD...: run CMD, compare its exit code. Output lands in $WORK/out, err.
t() {
  local name=$1 want=$2 rc=0; shift 2
  "$@" >"$WORK/out" 2>"$WORK/err" || rc=$?
  if [[ $rc == "$want" ]]; then PASS=$((PASS + 1)); printf '  ok    %s\n' "$name"
  else FAIL=$((FAIL + 1)); printf '  FAIL  %s (exit %s, wanted %s)\n' "$name" "$rc" "$want"; tail -30 "$WORK/err" "$WORK/out" | sed 's/^/        /'; fi
}
# is NAME WANT GOT
is() {
  if [[ $2 == "$3" ]]; then PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"
  else FAIL=$((FAIL + 1)); printf '  FAIL  %s: wanted %s, got %s\n' "$1" "$2" "$3"; fi
}
summary() { echo "$PASS passed, $FAIL failed"; [[ $FAIL -eq 0 ]]; }
