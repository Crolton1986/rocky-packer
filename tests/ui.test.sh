#!/usr/bin/env bash
# Starts the local web UI (ui/Start-ImageUi.ps1) against the mock Prism Central and drives it
# over HTTP: guards, Prism Central settings, encrypted keys, builds (the real build.sh with a
# fake packer), history, promote and rollback.
#
#   tests/ui.test.sh
#
# Needs pwsh 7.4+ with Pode, python3, curl, jq, and the same internet access as
# tests/wrapper.test.sh. Skips (exit 0) when pwsh or Pode is missing.
set -Eeuo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
S=rocky10-cis-l1
if ! command -v pwsh >/dev/null || ! pwsh -NoProfile -c 'if (-not (Get-Module -ListAvailable Pode)) { exit 1 }'; then
  echo "pwsh or Pode not installed, UI not tested"; exit 0
fi
# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"
UI_PID=""
trap '[[ -z $UI_PID ]] || kill "$UI_PID" 2>/dev/null || true; cleanup' EXIT

mkdir -p "$WORK/bin"
cp "$ROOT/tests/fake-packer" "$WORK/bin/packer"
latest=$(curl -fsS https://checkpoint-api.hashicorp.com/v1/check/packer | jq -r .current_version)
head -c 48 /dev/urandom | base64 > "$WORK/master.key"
cat > "$WORK/site.pkrvars.hcl" <<'EOF'
nutanix_endpoint = "pc.example.invalid"
cluster_name     = "cluster-01"
subnet_name      = "build-subnet"
EOF
start_mock '{"categories": [], "images": []}'
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
export PATH="$WORK/bin:$PATH" FAKE_PACKER_VERSION=$latest FAKE_LAST=$WORK/last \
  IMAGEUI_DATA=$WORK/uidata IMAGEUI_OUTPUT=$WORK/output IMAGEUI_MASTER_KEY_FILE=$WORK/master.key IMAGEUI_PORT=$port
unset NUTANIX_API_KEY   # the UI must use the key it saved, not one from its environment
pwsh -NoProfile -File "$ROOT/ui/Start-ImageUi.ps1" >"$WORK/ui.log" 2>&1 &
UI_PID=$!
U=http://localhost:$port
for _ in $(seq 100); do curl -fs "$U/api/status" >/dev/null 2>&1 && break; sleep 0.2; done

# get PATH / post METHOD PATH JSON: body to $WORK/body, HTTP code on stdout.
get() { curl -s -o "$WORK/body" -w '%{http_code}' "$U$1"; }
post() { curl -s -o "$WORK/body" -w '%{http_code}' -X "$1" -H 'X-Image-Ui: 1' -H 'Content-Type: application/json' -d "$3" "$U$2"; }
body() { jq -r "$1" "$WORK/body"; }
wait_build() {
  for _ in $(seq 120); do
    get /api/status >/dev/null
    [[ $(body .build.running) == false ]] && return 0
    sleep 1
  done
  return 1
}

echo "ui/Start-ImageUi.ps1"
is "page loads" 200 "$(get /)"
is "write without X-Image-Ui header refused" 403 "$(curl -s -o /dev/null -w '%{http_code}' -X POST -d '{}' "$U/api/pcs")"
is "foreign Host header refused" 403 "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: evil.example' "$U/api/status")"

is "var file must exist" 400 "$(post POST /api/pcs "{\"name\":\"pc-a\",\"varFile\":\"$WORK/nope.hcl\",\"apiKey\":\"test-key\"}")"
is "add a Prism Central" 200 "$(post POST /api/pcs "{\"name\":\"PC A\",\"varFile\":\"$WORK/site.pkrvars.hcl\",\"apiKey\":\"test-key\"}")"
is "its id" pc-a "$(body .id)"
is "duplicate name refused" 400 "$(post POST /api/pcs "{\"name\":\"PC A\",\"varFile\":\"$WORK/site.pkrvars.hcl\",\"apiKey\":\"x\"}")"
is "key stored encrypted, not in plain text" "yes 0" \
  "$([[ -f $WORK/uidata/keys.json ]] && echo yes) $(grep -c test-key "$WORK/uidata/keys.json" "$WORK/uidata/config.json" | awk -F: '{s+=$2} END {print s}')"
get /api/status >/dev/null
is "status lists it with its endpoint and key" "pc.example.invalid true" "$(body '.pcs[0].endpoint') $(body '.pcs[0].hasKey')"
is "connection test" 200 "$(post POST /api/pcs/pc-a/test '{}')"
is "no streams yet" "200 0" "$(get /api/pcs/pc-a/images) $(body '.streams | length')"

is "start a build" 200 "$(post POST /api/builds '{"pcId":"pc-a","cisLevel":1}')"
run1=$(body .runId)
is "second build refused while one runs" 400 "$(post POST /api/builds '{"pcId":"pc-a","cisLevel":1}')"
wait_build && is "build finished" yes yes || is "build finished" yes no
first=$(cat "$WORK/last")
get /api/pcs/pc-a/runs >/dev/null
is "run listed as passed" "$run1 passed yes" "$(body '.items[0].run_id') $(body '.items[0].result') $(body '.items[0].promoted')"
is "run detail has checks" "200 2" "$(get "/api/pcs/pc-a/runs/$run1") $(body '.checks | length')"
is "log readable" 200 "$(get "/api/pcs/pc-a/runs/$run1/log?offset=0")"
is "log has the promotion" 1 "$(body .text | grep -c "is now $S-latest" || true)"
is "image is latest in the UI" "$S latest $first" \
  "$(get /api/pcs/pc-a/images >/dev/null; body '.streams[0].stream') $(body '.streams[0].images[0].state') $(body '.streams[0].images[0].name')"
is "and in Prism" latest "$(state "$first")"
is "path outside the runs folder not served" 404 "$(get '/api/pcs/pc-a/runs/..%2F..%2Fetc')"
is "bad run id refused" 400 "$(get '/api/pcs/pc-a/runs/bad%20id')"

is "second build" 200 "$(post POST /api/builds '{"pcId":"pc-a","cisLevel":1}')"
wait_build || true
second=$(cat "$WORK/last")
is "second image latest" "latest verified" "$(state "$second") $(state "$first")"

is "rollback" 200 "$(post POST /api/pcs/pc-a/rollback "{\"stream\":\"$S\"}")"
is "rollback result" "$first $second" "$(body .result.Latest) $(body .result.Revoked)"
is "promote revoked again (forced)" 200 "$(post POST /api/pcs/pc-a/promote "{\"stream\":\"$S\",\"name\":\"$second\",\"force\":true}")"
is "second latest again" latest "$(state "$second")"
is "promote of an older image refused" 400 "$(post POST /api/pcs/pc-a/promote "{\"stream\":\"$S\",\"name\":\"$first\"}")"
is "refusal explains why" 1 "$(body .error | grep -c 'newer verified image')"

get /api/audit >/dev/null
is "history records builds, rollback, promote" "yes yes yes" \
  "$(body '[.items[].event] | index("build") != null | if . then "yes" else "no" end') $(body '[.items[].event] | index("rollback") != null | if . then "yes" else "no" end') $(body '[.items[].event] | index("promote") != null | if . then "yes" else "no" end')"
sleep 6   # the build watcher writes "finished" entries every 5 seconds
get /api/audit >/dev/null
is "finished builds audited" 2 "$(body '[.items[] | select(.detail | test("passed"))] | length')"

is "change the key only" 200 "$(post PUT /api/pcs/pc-a "{\"name\":\"PC A\",\"varFile\":\"$WORK/site.pkrvars.hcl\",\"apiKey\":\"\"}")"
is "still connects with the kept key" 200 "$(post POST /api/pcs/pc-a/test '{}')"
is "remove it" 200 "$(post DELETE /api/pcs/pc-a '{}')"
get /api/status >/dev/null
is "gone" 0 "$(body '.pcs | length')"
if [[ $FAIL -ne 0 ]]; then echo "--- UI log"; tail -40 "$WORK/ui.log"; fi
summary
