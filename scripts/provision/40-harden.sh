#!/bin/bash
# CIS hardening with the SCAP Security Guide the distro ships (AppStream on EL).
# SSG_DATASTREAMS, CIS_PROFILE and SCAP_TAILORING come from distros/<distro>.json.
# HARDEN_MODE=remediate (default) applies the tailored profile.
# HARDEN_MODE=report scans again after the reboot and writes ARF + HTML for the manifest.
# Skipped rules live in the tailoring file; docs/DEVIATIONS.md explains each one.
# shellcheck source=../lib/common.sh
source "${BUILD_DIR:?}/scripts/lib/common.sh"
require_root

mode=${HARDEN_MODE:-remediate}
level=${CIS_LEVEL:-1}
[[ $level == 1 || $level == 2 ]] || die "CIS_LEVEL must be 1 or 2"
base_profile=${CIS_PROFILE:?}   # Rocky 10: cis_server_l1, or cis for CIS Level 2 - Server
profile=xccdf_org.ssgproject.content_profile_${base_profile}_image
tailoring=$BUILD_DIR/${SCAP_TAILORING:?}
[[ -r $tailoring ]] || die "missing $tailoring"

ds=""
for f in ${SSG_DATASTREAMS:?}; do
  [[ -r /usr/share/xml/scap/ssg/content/$f ]] && { ds=/usr/share/xml/scap/ssg/content/$f; break; }
done
[[ -n $ds ]] || die "none of the SSG data streams $SSG_DATASTREAMS found; is scap-security-guide installed?"
oscap info --profiles "$ds" | grep -q "content_profile_${base_profile}:" || \
  die "profile $base_profile not in $ds (SSG $(rpm -q scap-security-guide))"
log "SSG $(rpm -q --qf '%{VERSION}-%{RELEASE}' scap-security-guide), data stream $(basename "$ds"), profile $profile"

mkdir -p "$ARTIFACT_DIR"
# oscap exit codes: 0 all pass, 2 some rules failed, 1 tool error.
run_oscap() {
  local rc=0
  oscap xccdf eval --tailoring-file "$tailoring" --profile "$profile" "$@" "$ds" \
    > "$ARTIFACT_DIR/oscap-$mode.log" 2>&1 || rc=$?
  [[ $rc -eq 0 || $rc -eq 2 ]] || { tail -20 "$ARTIFACT_DIR/oscap-$mode.log" >&2; die "oscap error rc=$rc"; }
  return 0
}

case $mode in
  remediate)
    run_oscap --remediate --results "$ARTIFACT_DIR/oscap-remediate-results.xml"
    ;;
  report)
    run_oscap --results-arf "$ARTIFACT_DIR/oscap-arf.xml" --report "$ARTIFACT_DIR/oscap-report.html"
    {
      echo "profile=$profile"
      echo "ssg=$(rpm -q scap-security-guide)"
      for r in pass fail error notchecked notapplicable; do
        echo "$r=$(grep -c "^Result.*[[:space:]]$r\$" "$ARTIFACT_DIR/oscap-report.log" || true)"
      done
    } > "$ARTIFACT_DIR/oscap-summary.txt"
    grep -B2 -E '^Result.*fail$' "$ARTIFACT_DIR/oscap-report.log" | grep '^Rule' | \
      awk '{print $2}' > "$ARTIFACT_DIR/oscap-failed-rules.txt" || true
    log "scan summary: $(tr '\n' ' ' < "$ARTIFACT_DIR/oscap-summary.txt")"
    ;;
  *) die "HARDEN_MODE must be remediate or report" ;;
esac
mark_done
