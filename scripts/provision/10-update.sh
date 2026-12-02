#!/bin/bash
# Fully patch the image and install what the later steps need.
# shellcheck source=../lib/common.sh
source "${BUILD_DIR:?}/scripts/lib/common.sh"
require_root

dnf -y -q upgrade --refresh
dnf -y -q install \
  chrony firewalld openssh-server cloud-init cloud-utils-growpart \
  lvm2 rsync audit openscap-scanner scap-security-guide
dnf -y -q remove 'cockpit*' >/dev/null 2>&1 || true

# The image name carries the minor; fail if the upgrade crossed into a newer one.
# shellcheck source=/dev/null
. /etc/os-release
[[ $VERSION_ID == "${ROCKY_MINOR:?}" ]] || \
  die "base image is ${ROCKY_MINOR} but dnf upgraded to ${VERSION_ID}; a newer base image is out, rebuild"

mark_done
