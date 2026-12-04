#!/usr/bin/env bash
# Runs tools/image-channel.sh (and tools/ImageChannel.ps1 when pwsh is installed) against
# tests/mock-pc.py: promotion, rollback, re-runs, and every failure path.
#
#   tests/image-channel.test.sh [bash|pwsh|all]     (default all)
#
# Needs python3, curl and jq. No Prism Central.
set -Eeuo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
which_tools=${1:-all}
WORK=$(mktemp -d)
MOCK_PID=""
cleanup() { [[ -z $MOCK_PID ]] || kill "$MOCK_PID" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT

PASS=0; FAIL=0
S=rocky10-cis-l1

start_mock() {
  local port
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  # 120 unrelated images push the list past one 100-item page.
  python3 - "$WORK/state.json" <<'EOF'
import json, sys
imgs = [{"name": n, "createTime": t} for n, t in [
    ("img-a", "2026-01-01T04:12:00Z"), ("img-b", "2026-02-01T04:12:00Z"),
    ("img-c", "2026-03-01T04:12:00Z"), ("img-d", "2026-04-01T04:12:00Z"),
    ("img-e", "2026-05-01T04:12:00Z"), ("img-f", "2026-06-01T04:12:00Z"),
    ("img-g", "2026-07-01T04:12:00Z"), ("other-x", "2026-08-01T04:12:00Z")]]
imgs += [{"name": "filler-%03d" % i, "createTime": "2025-01-01T00:00:00Z"} for i in range(120)]
json.dump({"categories": [], "images": imgs}, open(sys.argv[1], "w"))
EOF
  python3 "$ROOT/tests/mock-pc.py" "$port" "$WORK/state.json" &
  MOCK_PID=$!
  export NUTANIX_API_BASE=http://127.0.0.1:$port NUTANIX_API_KEY=test-key
  unset NUTANIX_USERNAME NUTANIX_PASSWORD NUTANIX_ENDPOINT
  for _ in $(seq 50); do curl -fs "$NUTANIX_API_BASE/mock/state" >/dev/null && return; sleep 0.1; done
  echo "mock did not start" >&2; exit 1
}
stop_mock() { kill "$MOCK_PID" 2>/dev/null || true; wait "$MOCK_PID" 2>/dev/null || true; MOCK_PID=""; }
fault() { curl -fs -X POST -d "$1" "$NUTANIX_API_BASE/mock/faults" >/dev/null; }

# state NAME [STREAM]: latest | revoked | verified | none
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

# t NAME EXPECTED_EXIT CMD...: run CMD, compare its exit code.
t() {
  local name=$1 want=$2 rc=0; shift 2
  "$@" >"$WORK/out" 2>"$WORK/err" || rc=$?
  if [[ $rc == "$want" ]]; then PASS=$((PASS + 1)); printf '  ok    %s\n' "$name"
  else FAIL=$((FAIL + 1)); printf '  FAIL  %s (exit %s, wanted %s)\n' "$name" "$rc" "$want"; sed 's/^/        /' "$WORK/err" "$WORK/out"; fi
}
# is NAME WANT GOT
is() {
  if [[ $2 == "$3" ]]; then PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"
  else FAIL=$((FAIL + 1)); printf '  FAIL  %s: wanted %s, got %s\n' "$1" "$2" "$3"; fi
}

run_suite() {
  local -a ic=("$@")
  start_mock
  t "invalid stream refused" 1 "${ic[@]}" latest Rocky10
  t "stream ending in -latest refused" 1 "${ic[@]}" latest rocky10-cis-latest
  t "latest before anything exists: exit 2" 2 "${ic[@]}" latest $S
  t "ensure creates categories" 0 "${ic[@]}" ensure $S
  t "ensure again is a no-op" 0 "${ic[@]}" ensure $S
  is "three categories, no duplicates" 3 "$(curl -fs "$NUTANIX_API_BASE/mock/state" | jq '.categories | length')"
  t "latest with no tagged image: exit 2" 2 "${ic[@]}" latest $S

  t "first promote (img-a)" 0 "${ic[@]}" promote $S img-a
  is "img-a latest" latest "$(state img-a)"
  t "lookup finds img-a" 0 "${ic[@]}" latest $S
  is "lookup prints name and extId" img-a "$(cut -f1 "$WORK/out")"
  t "promote again is a no-op" 0 "${ic[@]}" promote $S img-a

  t "promote img-b" 0 "${ic[@]}" promote $S img-b
  is "img-b latest" latest "$(state img-b)"
  is "img-a verified" verified "$(state img-a)"
  t "promote older img-a refused (newer verified exists)" 1 "${ic[@]}" promote $S img-a
  is "img-b still latest" latest "$(state img-b)"
  t "unknown image refused" 1 "${ic[@]}" promote $S no-such-image

  # Proposal step c: adding the tag to the new image fails.
  fault '{"fail_put": "img-c"}'
  t "promote img-c with its PUT failing: exit 1" 1 "${ic[@]}" promote $S img-c
  is "img-b still sole latest" "latest 1" "$(state img-b) $(latest_count)"
  is "img-c untagged" none "$(state img-c)"
  fault '{}'
  t "promote img-c after the fault clears" 0 "${ic[@]}" promote $S img-c
  is "img-c latest" "latest 1" "$(state img-c) $(latest_count)"

  # Removing the tag from the old image fails; the new tag is undone.
  fault '{"fail_put": "img-c"}'
  t "promote img-d with the old image's PUT failing: exit 1" 1 "${ic[@]}" promote $S img-d
  is "img-c still sole latest" "latest 1" "$(state img-c) $(latest_count)"
  is "img-d verified but not latest" verified "$(state img-d)"
  fault '{}'

  # Interrupted: Prism goes away after the first PUT, so even the undo fails.
  fault '{"down_after_puts": 1}'
  t "promote img-d interrupted: exit 1" 1 "${ic[@]}" promote $S img-d
  fault '{}'
  is "two images carry latest" 2 "$(latest_count)"
  t "lookup during the half-done state: exit 3" 3 "${ic[@]}" latest $S
  t "rollback refuses while two are latest: exit 3" 3 "${ic[@]}" rollback $S
  t "re-run the same promote" 0 "${ic[@]}" promote $S img-d
  is "img-d sole latest after re-run" "latest 1" "$(state img-d) $(latest_count)"
  is "img-c verified" verified "$(state img-c)"

  fault '{"etag_race_once": "img-e"}'
  t "promote img-e through an ETag race (412 retried)" 0 "${ic[@]}" promote $S img-e
  fault '{}'
  is "img-e latest" latest "$(state img-e)"

  t "rollback" 0 "${ic[@]}" rollback $S
  is "img-e revoked" revoked "$(state img-e)"
  is "img-d latest again" "latest 1" "$(state img-d) $(latest_count)"
  t "promote revoked img-e refused" 1 "${ic[@]}" promote $S img-e
  t "promote revoked img-e with --force" 0 "${ic[@]}" promote $S img-e --force
  is "img-e latest, no longer revoked" latest "$(state img-e)"
  is "img-d verified" verified "$(state img-d)"

  fault '{"fail_put": "img-e"}'
  t "rollback with revoking failing: exit 1" 1 "${ic[@]}" rollback $S
  fault '{}'
  is "img-e still sole latest" "latest 1" "$(state img-e) $(latest_count)"
  is "img-d not latest" verified "$(state img-d)"

  for want in img-d img-c img-b img-a; do
    t "rollback to $want" 0 "${ic[@]}" rollback $S
    is "$want latest" "latest 1" "$(state $want) $(latest_count)"
  done
  t "rollback with nothing left to fall back to: exit 1" 1 "${ic[@]}" rollback $S
  is "img-a still latest" latest "$(state img-a)"
  t "list" 0 "${ic[@]}" list $S
  is "list shows 1 latest, 4 revoked" "1 4" "$(grep -c '^latest' "$WORK/out") $(grep -c '^revoked' "$WORK/out")"

  t "second stream is independent" 0 "${ic[@]}" promote rocky10-cis-l2 img-f
  is "img-f latest in l2" latest "$(state img-f rocky10-cis-l2)"
  is "img-a still latest in l1" "latest 1" "$(state img-a) $(latest_count)"
  t "image from l2 refused in l1" 1 "${ic[@]}" promote $S img-f

  t "delete an untagged image" 0 "${ic[@]}" delete img-g
  is "img-g gone" "" "$(state img-g)"
  t "delete refuses a verified image" 1 "${ic[@]}" delete img-b
  is "img-b still there" revoked "$(state img-b)"

  NUTANIX_API_KEY="" t "no credentials: exit 1" 1 "${ic[@]}" latest $S
  stop_mock
}

for tool in bash pwsh; do
  [[ $which_tools == all || $which_tools == "$tool" ]] || continue
  case $tool in
    bash) echo "tools/image-channel.sh"; run_suite bash "$ROOT/tools/image-channel.sh" ;;
    pwsh)
      if ! command -v pwsh >/dev/null; then echo "pwsh not installed, PowerShell port not tested"; continue; fi
      echo "tools/ImageChannel.ps1"; run_suite pwsh -NoProfile -File "$ROOT/tools/ImageChannel.ps1" ;;
  esac
done
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
