#!/bin/bash
# Record what is in the image. Downloaded to output/build/ before generalize.
# shellcheck source=../lib/common.sh
source "${BUILD_DIR:?}/scripts/lib/common.sh"
require_root

out=$ARTIFACT_DIR
rpm -qa --qf '%{NAME}\t%{EPOCHNUM}:%{VERSION}-%{RELEASE}\t%{ARCH}\n' | sort > "$out/packages.tsv"
# shellcheck source=/dev/null
. /etc/os-release
{
  echo "image_name=${IMAGE_NAME:-}"
  echo "built_utc=$(date -u +%FT%TZ)"
  echo "os=$PRETTY_NAME"
  # The GenericCloud image has kernel-core, not the kernel meta-package. This runs after the
  # last reboot, so the running kernel is the one the image boots.
  echo "kernel=$(uname -r)"
  echo "base_image_url=${BASE_IMAGE_URL:-}"
  echo "base_image_sha256=${BASE_IMAGE_SHA256:-}"
  echo "cis_level=${CIS_LEVEL:-}"
  echo "openscap=$(rpm -q openscap-scanner)"
  echo "scap_security_guide=$(rpm -q scap-security-guide)"
  echo "cloud_init=$(rpm -q cloud-init)"
  echo "package_count=$(wc -l < "$out/packages.tsv")"
  echo "selinux=$(getenforce)"
  [[ -r $out/oscap-summary.txt ]] && sed 's/^/oscap_/' "$out/oscap-summary.txt"
} > "$out/manifest.txt"
rm -f "$out/oscap-remediate-results.xml"   # large and superseded by the post-reboot ARF
( cd "$out" && sha256sum -- * > SHA256SUMS.tmp && mv SHA256SUMS.tmp SHA256SUMS )
chown -R "${SUDO_USER:-root}" "$out"
mark_done
