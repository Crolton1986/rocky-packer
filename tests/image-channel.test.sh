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
S=rocky10-cis-l1
# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"
# 120 unrelated images push the list past one 100-item page.
SEED=$(python3 -c '
import json
imgs = [{"name": n, "createTime": t} for n, t in [
    ("img-a", "2026-01-01T04:12:00Z"), ("img-b", "2026-02-01T04:12:00Z"),
    ("img-c", "2026-03-01T04:12:00Z"), ("img-d", "2026-04-01T04:12:00Z"),
    ("img-e", "2026-05-01T04:12:00Z"), ("img-f", "2026-06-01T04:12:00Z"),
    ("img-g", "2026-07-01T04:12:00Z"), ("other-x", "2026-08-01T04:12:00Z")]]
imgs += [{"name": "filler-%03d" % i, "createTime": "2025-01-01T00:00:00Z"} for i in range(120)]
print(json.dumps({"categories": [], "images": imgs}))')

run_suite() {
  local -a ic=("$@")
  start_mock "$SEED"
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
  is "img-d untagged again" none "$(state img-d)"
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

# check_suite TOOL...: the readiness check. TOOL takes the var file then the command.
check_suite() {
  local -a ic=("$@")
  local vf=$WORK/site.pkrvars.hcl
  printf 'nutanix_endpoint = "pc.example.invalid"\ncluster_name     = "cluster-01"\nsubnet_name      = "build-subnet"\n' > "$vf"
  start_mock '{"categories": [], "images": []}'
  t "check: ready, creates the stream's categories" 0 "${ic[@]}" "$vf" check $S
  is "check: categories created" "3 1" "$(curl -fs "$NUTANIX_API_BASE/mock/state" | jq '.categories | length') $(grep -c 'created 3' "$WORK/out")"
  t "check again: nothing to create" 0 "${ic[@]}" "$vf" check $S
  is "check again: categories exist" 1 "$(grep -c 'categories exist' "$WORK/out")"
  t "check --json" 0 "${ic[@]}" "$vf" check --json $S
  is "check --json: no fail, two skips" "0 2" "$(jq '[.[] | select(.status == "fail")] | length' "$WORK/out") $(jq '[.[] | select(.status == "skip")] | length' "$WORK/out")"
  t "check without streams" 0 "${ic[@]}" "$vf" check
  t "check: invalid stream refused" 1 "${ic[@]}" "$vf" check Rocky10

  printf 'cluster_name = "cluster-01"\n' > "$WORK/partial.hcl"
  t "check: missing subnet_name" 1 "${ic[@]}" "$WORK/partial.hcl" check
  is "check: names what is missing" 1 "$(grep -c 'not set: subnet_name' "$WORK/out")"
  sed 's/cluster-01/cluster-99/' "$vf" > "$WORK/badcluster.hcl"
  t "check: unknown cluster" 1 "${ic[@]}" "$WORK/badcluster.hcl" check
  is "check: says which cluster" 1 "$(grep -c "no cluster named 'cluster-99'" "$WORK/out")"
  fault '{"auth": 401}'
  t "check: bad key (401)" 1 "${ic[@]}" "$vf" check
  is "check: says credentials" 1 "$(grep -c 'rejected the API key' "$WORK/out")"
  fault '{"auth": 403}'
  t "check: no view rights (403)" 1 "${ic[@]}" "$vf" check
  is "check: says permission" 1 "$(grep -c 'may not view' "$WORK/out")"
  fault '{"no_api": "subnets"}'
  t "check: subnets API missing (404)" 1 "${ic[@]}" "$vf" check
  is "check: names the API" 1 "$(grep -c 'v4 subnets API' "$WORK/out")"
  fault '{"no_category_create": true}'
  t "check: may not create categories" 1 "${ic[@]}" "$vf" check rocky10-cis-l2
  is "check: says Create Category" 1 "$(grep -c 'needs Create Category' "$WORK/out")"
  fault '{}'
  stop_mock

  # Duplicate subnet names: fine across clusters, a failure on the build cluster.
  start_mock '{"clusters": [{"extId": "c1", "name": "cluster-01"}, {"extId": "c2", "name": "cluster-02"}],
    "subnets": [{"name": "build-subnet", "clusterReference": "c1"}, {"name": "build-subnet", "clusterReference": "c2"}]}'
  t "check: same subnet name on another cluster is fine" 0 "${ic[@]}" "$vf" check
  stop_mock
  start_mock '{"subnets": [{"name": "build-subnet"}, {"name": "build-subnet"}]}'
  t "check: duplicate subnet fails" 1 "${ic[@]}" "$vf" check
  is "check: says rename" 1 "$(grep -c 'rename one' "$WORK/out")"
  stop_mock

  # Two images carrying latest (an interrupted promote) fail the check.
  start_mock '{"categories": [{"extId": "s", "key": "image-stream", "value": "'$S'"}, {"extId": "l", "key": "image-channel", "value": "'$S'-latest"}, {"extId": "r", "key": "image-channel", "value": "'$S'-revoked"}],
    "images": [{"name": "img-a", "categoryExtIds": ["s", "l"]}, {"name": "img-b", "categoryExtIds": ["s", "l"]}]}'
  t "check: two latest fails" 1 "${ic[@]}" "$vf" check $S
  is "check: says re-run" 1 "$(grep -c '2 images carry' "$WORK/out")"
  stop_mock

  local closed
  closed=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  printf 'nutanix_endpoint = "127.0.0.1"\nnutanix_port = %s\ncluster_name = "c"\nsubnet_name = "s"\n' "$closed" > "$WORK/unreach.hcl"
  NUTANIX_API_BASE="" t "check: unreachable Prism Central" 1 "${ic[@]}" "$WORK/unreach.hcl" check
  is "check: says connection refused" 1 "$(grep -c 'connection refused' "$WORK/out")"
}

for tool in bash pwsh; do
  [[ $which_tools == all || $which_tools == "$tool" ]] || continue
  case $tool in
    bash) echo "tools/image-channel.sh"; run_suite bash "$ROOT/tools/image-channel.sh"
          check_suite bash "$ROOT/tools/image-channel.sh" --var-file ;;
    pwsh)
      if ! command -v pwsh >/dev/null; then echo "pwsh not installed, PowerShell port not tested"; continue; fi
      echo "tools/ImageChannel.ps1"; run_suite pwsh -NoProfile -File "$ROOT/tools/ImageChannel.ps1"
      check_suite pwsh -NoProfile -File "$ROOT/tools/ImageChannel.ps1" -VarFile ;;
  esac
done
summary
