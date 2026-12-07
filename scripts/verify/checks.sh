#!/bin/bash
# Runs on a VM booted from the new image with the example user-data. Prints one PASS/FAIL
# line per check, writes results to $OUT_DIR, exits 1 if anything failed.
# shellcheck source=../lib/common.sh
source "${BUILD_DIR:?}/scripts/lib/common.sh"
require_root
trap - ERR
set +e

OUT_DIR=${OUT_DIR:-/var/tmp/verify}
mkdir -p "$OUT_DIR"
results=$OUT_DIR/checks.txt
: > "$results"
failed=0

check() {
  local name=$1; shift
  local detail
  if detail=$("$@" 2>&1); then
    echo "PASS $name" | tee -a "$results"
  else
    echo "FAIL $name: ${detail//$'\n'/ | }" | tee -a "$results"
    failed=1
  fi
}

c_cloudinit()  { cloud-init status --wait >/dev/null; cloud-init status | grep -q 'status: done'; }
c_hostname()   { [[ $(hostname) == "${EXPECTED_HOSTNAME:?}" ]] || { echo "got $(hostname)"; return 1; }; }
c_firstboot()  { grep -q '^ok' /var/lib/firstboot/status || { cat /var/lib/firstboot/status; return 1; }; }
c_firewalld()  { systemctl is-active -q firewalld || return 1
                 local s; s=$(firewall-cmd --list-services); [[ $s == ssh ]] || { echo "services: $s"; return 1; }
                 [[ -z $(firewall-cmd --list-ports) ]]; }
c_selinux()    { [[ $(getenforce) == Enforcing ]] || { getenforce; return 1; }; }
c_chrony()     { systemctl is-active -q chronyd && chronyc -n sources >/dev/null; }
c_timezone()   { [[ $(date +%Z) == UTC ]] || { date +%Z; return 1; }; }
c_sshd()       { local t; t=$(sshd -T 2>/dev/null)
                 if grep -qx 'passwordauthentication no' <<<"$t" && grep -qx 'permitrootlogin no' <<<"$t"; then return 0; fi
                 grep -E '^(passwordauthentication|permitrootlogin) ' <<<"$t"; return 1; }
c_no_pw()      { local u; u=$(awk -F: '$2 !~ /^[!*]/ {print $1}' /etc/shadow | xargs); [[ -z $u ]] || { echo "$u"; return 1; }; }
c_no_builduser() { ! id packer >/dev/null 2>&1; }
c_dnf()        { dnf -q -y makecache >/dev/null && [[ -n $(dnf -q repolist --enabled) ]]; }
c_repos()      { ! grep -RqE '^(baseurl|mirrorlist|metalink)=.*/[0-9]+\.[0-9]+/' /etc/yum.repos.d; }
c_listeners()  { local l; l=$(ss -Htulpn | awk '$5 !~ /^(127\.|\[::1\]|::1)/ {print $1, $5, $7}' \
                   | grep -vE ':(22|68|546) ' | grep -v 'sshd' ); [[ -z $l ]] || { echo "$l"; return 1; }; }
c_userns()     { (( $(sysctl -n user.max_user_namespaces) > 0 )) && [[ -x /usr/bin/newuidmap ]]; }
c_mounts()     { local m; for m in /home /var /var/tmp /var/log /var/log/audit /tmp; do
                   findmnt -n "$m" >/dev/null || { echo "$m not separate"; return 1; }; done; }
c_hostkeys()   { local k; k=$(ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | awk '{print $2}'); [[ -n $k ]] && echo "$k" > "$OUT_DIR/hostkey"; }

check cloud-init-done     c_cloudinit
check hostname-from-userdata c_hostname
check firstboot-status-ok c_firstboot
check firewalld-ssh-only  c_firewalld
check selinux-enforcing   c_selinux
check chrony-running      c_chrony
check timezone-utc        c_timezone
check sshd-no-password-no-root c_sshd
check no-usable-passwords c_no_pw
check build-user-removed  c_no_builduser
check dnf-repolist        c_dnf
check repos-use-releasever c_repos
check only-ssh-listening  c_listeners
check user-namespaces     c_userns
check cis-separate-mounts c_mounts
check ssh-host-key        c_hostkeys

cat /etc/machine-id > "$OUT_DIR/machine-id"

# CIS scan of the deployed VM, same tailoring as the build.
if [[ -r $BUILD_DIR/scap/tailoring-l${CIS_LEVEL:-1}.xml ]]; then
  if ARTIFACT_DIR=$OUT_DIR HARDEN_MODE=report bash "$BUILD_DIR/scripts/provision/40-harden.sh"; then
    echo "PASS openscap-report" | tee -a "$results"
  else
    echo "FAIL openscap-report" | tee -a "$results"; failed=1
  fi
fi

if (( failed )); then echo FAIL > "$OUT_DIR/result"; else echo PASS > "$OUT_DIR/result"; fi
chown -R "${SUDO_USER:-root}" "$OUT_DIR"
echo "verify result: $(cat "$OUT_DIR/result")"
exit "$failed"
