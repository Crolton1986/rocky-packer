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
  # An early-boot unit can mount rpc_pipefs on /var/lib/nfs/rpc_pipefs of the root LV before the
  # new /var LV covers it. That hidden mount is not visible under $bind, and find cannot delete
  # a mountpoint (EBUSY). Delete what can be deleted, then require that only directories remain.
  find "$bind$mnt" -mindepth 1 -xdev -delete 2>/dev/null || true
  left=$(find "$bind$mnt" -mindepth 1 -xdev ! -type d | head -5)
  [[ -z $left ]] || die "could not remove shadowed files under $mnt: $left"
  log "$mnt: shadowed files removed ($(find "$bind$mnt" -mindepth 1 -xdev -type d | wc -l) empty mountpoint dirs remain)"
done

restorecon -R /home /var >/dev/null
mark_done
