#!/bin/bash
# Grow the root PV into the enlarged disk and create the separate filesystems CIS asks
# for. Data is copied now; the copy goes live on the next reboot. 21-lvm-cleanup.sh
# removes the shadowed originals afterwards.
# LV_LAYOUT: space separated "mount:size_gb:options", parents before children.
# shellcheck source=../lib/common.sh
source "${BUILD_DIR:?}/scripts/lib/common.sh"
require_root

STAGE=/mnt/image-stage
root_src=$(findmnt -no SOURCE /)
vg=$(lvs --noheadings -o vg_name "$root_src" | xargs)
[[ -n $vg ]] || die "root is not on LVM ($root_src); use the GenericCloud-LVM base image"
pv=$(pvs --noheadings -o pv_name -S "vg_name=$vg" | xargs)
disk=/dev/$(lsblk -no pkname "$pv" | head -1)
partnum=$(cat "/sys/class/block/$(basename "$(readlink -f "$pv")")/partition")
log "root VG=$vg PV=$pv disk=$disk part=$partnum"

rc=0; growpart "$disk" "$partnum" || rc=$?
[[ $rc -eq 0 || $rc -eq 1 ]] || die "growpart failed rc=$rc"   # 1 = already full size
pvresize "$pv"

lv_name() { local m=${1#/}; echo "${m//\//_}"; }   # /var/log/audit -> var_log_audit

# Check the whole layout fits before creating anything, so a small disk fails with a clear
# message instead of after half the LVs exist.
need=0
for spec in ${LV_LAYOUT:?}; do
  IFS=: read -r mnt size _ <<<"$spec"
  [[ $mnt == /* && $size =~ ^[0-9]+$ ]] || die "bad LV_LAYOUT entry: $spec"
  lvs "$vg/$(lv_name "$mnt")" >/dev/null 2>&1 || need=$((need + size))
done
free_mib=$(vgs --noheadings --units m --nosuffix -o vg_free "$vg" | xargs); free_mib=${free_mib%%.*}
if ((need * 1024 > free_mib)); then
  die "lv_layout needs ${need} GiB but VG $vg has only $((free_mib / 1024)) GiB free after growing the disk. Raise disk_size_gb (root is about 10 GiB, so use at least $((need + 11))) or shrink lv_layout."
fi
log "lv_layout needs ${need} GiB, VG $vg has $((free_mib / 1024)) GiB free"

declare -a mounts=()
for spec in ${LV_LAYOUT:?}; do
  IFS=: read -r mnt size opts <<<"$spec"
  [[ $mnt == /* && $size =~ ^[0-9]+$ ]] || die "bad LV_LAYOUT entry: $spec"
  name=$(lv_name "$mnt")
  if findmnt -rno TARGET "$mnt" >/dev/null && [[ $(findmnt -no SOURCE "$mnt") != "$root_src" ]]; then
    log "$mnt is already a separate filesystem, skipping"; continue
  fi
  if ! lvs "$vg/$name" >/dev/null 2>&1; then
    lvcreate -y -q -n "$name" -L "${size}G" "$vg"
    mkfs.xfs -q "/dev/$vg/$name"
  fi
  mkdir -p "$STAGE$mnt"
  mount "/dev/$vg/$name" "$STAGE$mnt"
  mounts+=("$mnt")
  grep -qE "^/dev/$vg/$name\s" /etc/fstab || \
    printf '/dev/%s/%s %s xfs defaults,%s 0 0\n' "$vg" "$name" "$mnt" "$opts" >> /etc/fstab
done

# Copy each top-level tree once; nested LVs are already mounted inside the stage.
for mnt in "${mounts[@]}"; do
  parent_staged=false
  for other in "${mounts[@]}"; do
    [[ $other != "$mnt" && $mnt == "$other"/* ]] && parent_staged=true
  done
  $parent_staged && continue
  log "copying $mnt"
  rsync -aAXH --numeric-ids "$mnt/" "$STAGE$mnt/"
done

for ((i=${#mounts[@]}-1; i>=0; i--)); do umount "$STAGE${mounts[i]}"; done

# /tmp as tmpfs from fstab, with the CIS options. SSG's /tmp remediation only edits fstab, so
# systemd's stock tmp.mount (no fstab line) would leave /tmp without noexec. The size and
# inode limits match tmp.mount's defaults.
systemctl unmask tmp.mount >/dev/null 2>&1 || true
grep -qE '^\S+\s+/tmp\s' /etc/fstab || \
  echo 'tmpfs /tmp tmpfs defaults,mode=1777,strictatime,nosuid,nodev,noexec,size=50%,nr_inodes=1m 0 0' >> /etc/fstab

systemctl daemon-reload
findmnt --verify --tab-file /etc/fstab >/dev/null || die "fstab does not verify"
mark_done
