#!/usr/bin/env bash
# Starts the local web UI (ui/Start-ImageUi.ps1) against the mock Prism Central and drives it
# over HTTP: guards, environments and their readiness, encrypted keys, image setups (zip and
# git), builds (the real build.sh with a fake packer), history, promote and rollback.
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
ntp_servers      = ["ntp1.example.invalid", "ntp2.example.invalid"]
repo_mirror_url  = "https://mirror.example.invalid/rocky"
EOF
SITE='{"nutanix_endpoint":"pc.example.invalid","nutanix_port":9440,"cluster_name":"cluster-01","subnet_name":"build-subnet"}'
BADSITE='{"nutanix_endpoint":"pc.example.invalid","cluster_name":"cluster-99","subnet_name":"build-subnet"}'
L1='{"name":"rocky-l1","description":"CIS level 1","distro":"rocky10","repo_mirror_url":"https://mirror.example.invalid/rocky","image_stream":"rocky10-cis-l{level}","cis_level":1}'
git init -q --bare "$WORK/setups.git"
start_mock '{"categories": [], "images": []}'
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
export PATH="$WORK/bin:$PATH" FAKE_PACKER_VERSION=$latest FAKE_LAST=$WORK/last FAKE_ARGS=$WORK/packer-args \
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

is "import site settings from a var file" "pc.example.invalid cluster-01 2" \
  "$(post POST /api/pcs/import "{\"varFile\":\"$WORK/site.pkrvars.hcl\"}" >/dev/null; body .site.nutanix_endpoint) $(body .site.cluster_name) $(body '.site.ntp_servers | length')"
is "imported mirror is not a site setting, but is reported" "null https://mirror.example.invalid/rocky" "$(body .site.repo_mirror_url) $(body .site.mirror)"
is "site settings are checked" 400 "$(post POST /api/pcs '{"name":"bad","site":{"nutanix_endpoint":"pc example","cluster_name":"c","subnet_name":"s"},"apiKey":"k"}')"

# Image setups
is "setup saved" 200 "$(post POST /api/setups "$L1")"
is "setup file holds no site data" "0 1" \
  "$(grep -c 'nutanix\|cluster\|subnet' "$WORK/uidata/setups/rocky-l1.pkrvars.hcl") $(grep -c '^cis_level        = 1' "$WORK/uidata/setups/rocky-l1.pkrvars.hcl")"
is "setup file holds the distro and its mirror" "1 1" \
  "$(grep -c '^distro           = "rocky10"' "$WORK/uidata/setups/rocky-l1.pkrvars.hcl") $(grep -c '^repo_mirror_url  = "https://mirror.example.invalid/rocky"' "$WORK/uidata/setups/rocky-l1.pkrvars.hcl")"
is "a distro not built yet refused" "400 1" "$(post POST /api/setups '{"name":"ubu","distro":"ubuntu2404"}') $(body .error | grep -c 'not built yet')"
is "an unknown distro refused" 400 "$(post POST /api/setups '{"name":"nope","distro":"plan9"}')"
is "duplicate setup refused" 400 "$(post POST /api/setups "$L1")"
is "disk too small refused" 400 "$(post POST /api/setups '{"name":"tiny","disk_size_gb":20}')"
is "says why" 1 "$(body .error | grep -c 'too small')"
is "parent filesystem must come first" 400 "$(post POST /api/setups '{"name":"order","lv_layout":[{"mount":"/var/log","size_gb":2,"options":"nodev"},{"mount":"/var","size_gb":5,"options":"nodev"}]}')"
is "hooks ticked with no hooks/*.sh refused" "400 1" "$(post POST /api/setups '{"name":"hooked","enable_hooks":true}') $(body .error | grep -c 'no \*.sh files')"
is "second setup (level 2)" 200 "$(post POST /api/setups '{"name":"rocky-l2","cis_level":2,"disk_size_gb":60}')"
get /api/status >/dev/null
is "status lists the distros, unsupported ones marked" "rocky10 true ubuntu2404 false" \
  "$(body '.distros[] | select(.id == "rocky10") | "\(.id) \(.supported)"') $(body '.distros[] | select(.id == "ubuntu2404") | "\(.id) \(.supported)"')"
is "status lists setups with their streams" "rocky-l1 rocky10-cis-l1 rocky10-cis-l2" "$(body '.setups[0].name') $(body '.setups[0].stream') $(body '.setups[1].stream')"
is "rename a setup" 200 "$(post PUT /api/setups/rocky-l2 '{"name":"rocky-level2","cis_level":2,"disk_size_gb":60}')"
is "renamed file moved" "no yes" "$([[ -f $WORK/uidata/setups/rocky-l2.pkrvars.hcl ]] && echo yes || echo no) $([[ -f $WORK/uidata/setups/rocky-level2.pkrvars.hcl ]] && echo yes)"

curl -s -o "$WORK/setups.zip" -w '%{http_code}' "$U/api/setups-export?names=rocky-l1,rocky-level2" > "$WORK/code"
is "export zip" "200 2" "$(cat "$WORK/code") $(python3 -c 'import sys,zipfile; print(len(zipfile.ZipFile(sys.argv[1]).namelist()))' "$WORK/setups.zip")"
is "delete a setup" 200 "$(post DELETE /api/setups/rocky-level2 '{}')"
is "import it back from the zip" "200 rocky-l1,rocky-level2" "$(post POST /api/setups-import "{\"zip\":\"$(base64 -w0 "$WORK/setups.zip")\"}") $(body '.names | join(",")')"
python3 - "$WORK/bad.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("leaky.pkrvars.hcl", 'image_stream = "rocky10-cis-l{level}"\nnutanix_endpoint = "pc.example.invalid"\n')
PY
is "zip with site data refused" 400 "$(post POST /api/setups-import "{\"zip\":\"$(base64 -w0 "$WORK/bad.zip")\"}")"
is "and nothing imported" no "$([[ -f $WORK/uidata/setups/leaky.pkrvars.hcl ]] && echo yes || echo no)"

is "set the setup repository" 200 "$(post PUT /api/setup-repo "{\"url\":\"file://$WORK/setups.git\",\"branch\":\"main\",\"folder\":\"images\"}")"
is "send a setup to git" 200 "$(post POST /api/setups/rocky-l1/git '{}')"
is "only that file is in the repository" "images/rocky-l1.pkrvars.hcl" "$(git --git-dir="$WORK/setups.git" ls-tree -r --name-only main)"
is "sending it unchanged is a no-op" "200 1" "$(post POST /api/setups/rocky-l1/git '{}') $(body .message | grep -c 'up to date')"
post DELETE /api/setups/rocky-l1 '{}' >/dev/null
is "pull setups from git" "200 rocky-l1" "$(post POST /api/setups-pull '{}') $(body '.names | join(",")')"

# Environments and readiness
is "add an environment with a bad cluster" 200 "$(post POST /api/pcs "{\"name\":\"PC A\",\"site\":$BADSITE,\"apiKey\":\"test-key\"}")"
is "its id, checked on save: not ready" "pc-a notready" "$(body .id) $(body .readiness.state)"
is "build refused while not ready" 400 "$(post POST /api/builds '{"pcId":"pc-a","setup":"rocky-l1"}')"
is "says so" 1 "$(body .error | grep -c 'not ready')"
is "fix the cluster" 200 "$(post PUT /api/pcs/pc-a "{\"name\":\"PC A\",\"site\":$SITE,\"apiKey\":\"\"}")"
is "now ready, setups' categories created" "ready 2" \
  "$(body .readiness.state) $(curl -fs "$NUTANIX_API_BASE/mock/state" | jq '[.categories[] | select(.key == "image-stream")] | length')"
is "environment file written, no key or mirror in it" "1 0 0" "$(grep -c 'cluster-01' "$WORK/uidata/env/pc-a.pkrvars.hcl") $(grep -c test-key "$WORK/uidata/env/pc-a.pkrvars.hcl") $(grep -c repo_mirror_url "$WORK/uidata/env/pc-a.pkrvars.hcl")"
is "ready mark in its output folder" 1 "$(find "$WORK/output/pc-a/.ready" -name '*.json' | wc -l | tr -d ' ')"
is "duplicate name refused" 400 "$(post POST /api/pcs "{\"name\":\"PC A\",\"site\":$SITE,\"apiKey\":\"x\"}")"
is "key stored encrypted, not in plain text" "yes 0" \
  "$([[ -f $WORK/uidata/keys.json ]] && echo yes) $(grep -c test-key "$WORK/uidata/keys.json" "$WORK/uidata/config.json" | awk -F: '{s+=$2} END {print s}')"
get /api/status >/dev/null
is "status lists it with its endpoint, key and readiness" "pc.example.invalid true ready" "$(body '.pcs[0].endpoint') $(body '.pcs[0].hasKey') $(body '.pcs[0].readiness.state')"
is "check again" "200 ready" "$(post POST /api/pcs/pc-a/check '{}') $(body .readiness.state)"
is "no streams yet" "200 0" "$(get /api/pcs/pc-a/images) $(body '[.streams[] | select(.images | length > 0)] | length')"

is "start a build" 200 "$(post POST /api/builds '{"pcId":"pc-a","setup":"rocky-l1"}')"
run1=$(body .runId)
is "second build refused while one runs" 400 "$(post POST /api/builds '{"pcId":"pc-a","setup":"rocky-l1"}')"
wait_build && is "build finished" yes yes || is "build finished" yes no
first=$(cat "$WORK/last")
get /api/pcs/pc-a/runs >/dev/null
is "run listed as passed" "$run1 passed yes" "$(body '.items[0].run_id') $(body '.items[0].result') $(body '.items[0].promoted')"
is "run detail has checks" "200 2" "$(get "/api/pcs/pc-a/runs/$run1") $(body '.checks | length')"
is "log readable" 200 "$(get "/api/pcs/pc-a/runs/$run1/log?offset=0")"
is "log has the promotion" 1 "$(body .text | grep -c "is now $S-latest" || true)"
is "build used the UI's ready mark" 1 "$(body .text | grep -c "Prism Central ready (checked" || true)"
is "image is latest in the UI" "$S latest $first" \
  "$(get /api/pcs/pc-a/images >/dev/null; body '.streams[0].stream') $(body '.streams[0].images[0].state') $(body '.streams[0].images[0].name')"
is "and in Prism" latest "$(state "$first")"
is "path outside the runs folder not served" 404 "$(get '/api/pcs/pc-a/runs/..%2F..%2Fetc')"
is "bad run id refused" 400 "$(get '/api/pcs/pc-a/runs/bad%20id')"

is "build passed the environment and setup files" 2 "$(grep -c 'pkrvars.hcl' "$WORK/packer-args")"
is "second build" 200 "$(post POST /api/builds '{"pcId":"pc-a","setup":"rocky-l1"}')"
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

is "save without a new key keeps the saved one" "200 ready" "$(post PUT /api/pcs/pc-a "{\"name\":\"PC A\",\"site\":$SITE,\"apiKey\":\"\"}") $(body .readiness.state)"
is "a new key means a new check (old mark no longer applies)" "200 2" \
  "$(post PUT /api/pcs/pc-a "{\"name\":\"PC A\",\"site\":$SITE,\"apiKey\":\"other-key\"}") $(find "$WORK/output/pc-a/.ready" -name '*.json' | wc -l | tr -d ' ')"
is "remove it" 200 "$(post DELETE /api/pcs/pc-a '{}')"
get /api/status >/dev/null
is "gone" 0 "$(body '.pcs | length')"
if [[ $FAIL -ne 0 ]]; then echo "--- UI log"; tail -40 "$WORK/ui.log"; fi
summary
