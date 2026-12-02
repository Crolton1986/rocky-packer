#!/bin/bash
# After the reboot the new LVs sit on top of the old directories on the root LV.
# Free that space and fix SELinux labels on the mount points.
# shellcheck source=../lib/common.sh
source "${BUILD_DIR:?}/scripts/lib/common.sh"
require_root

root_src=$(findmnt -no SOURCE /)
bind=/mnt/image-rootfs
mkdir -p "$bind"
mount --bind / "$bind"
trap 'umount "$bind" 2>/dev/null || true' EXIT

for spec in ${LV_LAYOUT:?}; do
  mnt=${spec%%:*}
  src=$(findmnt -no SOURCE "$mnt" || true)
  [[ -n $src && $src != "$root_src" ]] || die "$mnt is not mounted from its own LV after reboot"
  # Only top-level trees hold shadowed data on the root fs.
  [[ $(findmnt -no SOURCE "$(dirname "$mnt")") == "$root_src" ]] || continue
  log "removing shadowed copy of $mnt on the root LV"
  find "$bind$mnt" -mindepth 1 -xdev -delete
done

restorecon -R /home /var >/dev/null
mark_done
