# Pitfalls

## CPU: Rocky Linux 10 needs x86-64-v3

Rocky Linux 10, like RHEL 10, is compiled for the x86-64-v3 microarchitecture level
(AVX, AVX2, BMI1/2, FMA, MOVBE among others). On older or masked CPUs the kernel or early
userspace stops with an "illegal instruction" or a CPU-not-supported message.

On AHV this means:

- Hosts need Intel Haswell or AMD Excavator / Zen class CPUs or newer.
- In mixed clusters, AHV presents the common feature set of all hosts. One old node can
  hide AVX2 from every VM. Check the cluster's CPU model and any enabled CPU passthrough
  or masking settings.
- Quick test from any existing Linux VM on the cluster: `grep -o -w avx2 /proc/cpuinfo | head -1`
  and `/usr/lib64/ld-linux-x86-64.so.2 --help | grep 'x86-64-v3 (supported'`.

Checked on 2026-12-02: Rocky does not publish an x86-64-v2 build of Rocky 10. The
`pub/rocky/10/BaseOS/` tree has aarch64, ppc64le, riscv64, s390x and x86_64 only, and the
release notes state v3 as the baseline. A community v2 rebuild was discussed on the Rocky
forums but has not shipped. If you must run on v2 hardware, AlmaLinux 10 publishes an
x86_64_v2 variant, or stay on Rocky 9.

## Nutanix metadata has no hostname

The config drive Nutanix attaches carries an instance-id and UUID, not a hostname.
Without `hostname:` in user-data the VM keeps whatever DHCP or the image gives it
(`localhost` in the worst case). Always set it in user-data, as the example does. The
verify step boots clones with distinct hostnames and fails if they are not applied.

## AHV VM timezone must be UTC

The guest keeps its hardware clock in UTC. AHV's VM hardware clock follows the VM's
timezone setting, which defaults to the cluster's timezone when created in some Prism
versions. If that is not UTC, the guest boots with its clock off by the local offset
until chrony steps it, and logs, certificates and Kerberos misbehave in that window. Set
the VM timezone to UTC in Prism (Create VM, Timezone) or `hardware_clock_timezone = "UTC"`
in Terraform.

## Never pin a minor release in repo URLs

Rocky moves every minor release to `dl.rockylinux.org/vault/` once the next one is out.
Repo URLs with `10.3` in them start returning 404 and dnf fails. Use `$releasever` (which
is `10`) everywhere. `00-repos.sh` refuses repo files with a hardcoded minor and the verify
step checks again. With `repo_mirror_url`, mirror the `$releasever` tree, not one minor.

The same applies to the base image: the wrappers always take the newest dated
GenericCloud image from the directory listing.

## ACCESS_DENIED on "Creating Packer Builder virtual machine" (old plugin pin)

Symptom: the build stops after a few seconds with `ACCESS_DENIED: No permission to access
the resource`, even though the service account can view and create everything when tested
directly against the v4 API. Cause seen: a local edit in `packer/*/plugins.pkr.hcl` pinned the
Nutanix plugin to `= 1.2.0`. That version's VM-create failed for the account (the failing
Prism task says `Unauthorized Op`), and the current plugin does not. The templates ask for
`>= 1.3.1` and the wrappers run `packer init -upgrade` so builds use the newest release; the
wrappers now stop if either file has an exact pin or upper bound (`ALLOW_PLUGIN_PIN=1`
overrides it) and log the plugin version they installed. To see which plugin ran, look for
`packer-plugin-nutanix_v<version>` in a `PACKER_LOG=1` log or in `output/build-info.txt`.

## Mirrors and Prism reachability

Prism Central, not your build host, downloads the base qcow2. If Prism has no internet
access, mirror the Rocky image directory (including `.CHECKSUM` and `.CHECKSUM.asc`) and
set `ROCKY_IMAGE_DIR_URL`.

## First-boot failures

Anything in user-data `runcmd` that fails shows up in `cloud-init status --long` (exit code
1) and `/var/log/cloud-init-output.log`. The example first-boot script also writes
`/var/lib/firstboot/status` and logs to the journal and console, so a failure is visible
even from the Prism console.

## `: invalid option name` in the first provisioner (CRLF line endings)

Symptom: the builder VM is created and SSH connects, then `00-repos.sh` fails with
`: invalid option name` and exit status 2.

Cause: a Windows checkout with `core.autocrlf=true` converted the shell scripts to CRLF. Bash reads
`set -o pipefail\r` and rejects the option. `.gitattributes` now forces LF for everything that runs
on Linux, and both wrappers stop before building if they find a CR in those files.

Fix on an existing checkout: `git pull`, then
`git checkout -- scripts hooks scap cloud-init packer` to re-check the files out with LF.

## `insufficient free space` creating logical volumes

Symptom: `20-lvm-layout.sh` fails at `lvcreate` with `Volume group "rocky" has insufficient free space`.

Cause: `disk_size_gb` is too small. The default `lv_layout` needs 21 GiB on top of the root LV
(about 10 GiB), so `disk_size_gb = 30` falls 1 GiB short. The script now checks this before it
creates anything and prints the minimum. Use 40 (the default) or more.

## `find: cannot delete ... rpc_pipefs: Device or resource busy` in 21-lvm-cleanup.sh

Cause: `rpc_pipefs` was mounted on `/var/lib/nfs/rpc_pipefs` of the root LV before the new `/var`
LV was mounted over it. That is the only mount order that makes `rmdir` on the root LV's copy fail
with EBUSY. Why it happens is not confirmed: systemd normally orders a mount after the mounts above
it. On a built VM, `grep -E ' /var | rpc_pipefs ' /proc/self/mountinfo` and
`systemctl show var-lib-nfs-rpc_pipefs.mount -p After -p Requires -p FragmentPath` would show it.

The hidden mount cannot be unmounted: `findmnt` lists it at `/var/lib/nfs/rpc_pipefs`, but `umount`
on that path resolves through the `/var` LV and never reaches it. Detaching it would mean
unmounting `/var` mid-build. It is gone after the next reboot anyway. So the script deletes
everything it can, logs what `find` could not delete, and fails only if a non-directory file is
left. Three empty directories (`/var/lib`, `/var/lib/nfs`, `/var/lib/nfs/rpc_pipefs`) stay on the
root LV, which costs nothing.

## `FAILED rc=1 at line ...` in the log, but the build carries on and publishes

Cause: `common.sh` sets `set -E`, so its ERR trap also runs inside `$(...)`. There `exit` only
leaves the subshell, and a line like `echo "kernel=$(rpm -q --last kernel | ...)"` still
succeeds, so the script logged FAILED and then exited 0. `60-manifest.sh` hit this on Rocky 10,
where the image has `kernel-core` but not the `kernel` meta-package. The trap now stops the
whole script when it fires in a subshell, and the manifest records `uname -r` instead.

## `verify failed on clone_a` although both clones print `verify result: PASS`

Cause: Packer's file provisioner downloads a directory as `<destination>/<its own name>`. The
remote `scp -rf` sends the directory itself first, so a trailing slash on `source` does not
change that. The results landed in `output/verify/clone_a/verify/` and the build files in
`output/build/image-build/`, where nothing looked. The remote directories are now named after
the local folders (`/var/tmp/build`, `/home/verify/clone_a`) and downloaded into their parent.
The wrappers also clear `output/build` before a build and say when a result file is missing.

## `bash: line 1: /tmp/script_NNN.sh: Permission denied` (exit 126)

Cause: `/tmp` is mounted `noexec` (CIS) from the first reboot on, and Packer's shell
provisioner uploads its script to `/tmp` and, by default, executes it directly. Every shell
provisioner in the build template must set `execute_command` so the script runs through
`bash` (`local.sudo_exec` or `local.user_exec`).

## Image lookup exits 3: several images are latest

`tools/image-channel.sh latest <stream>` exits 3 when more than one image carries
`<stream>-latest`. That happens for a few seconds during every promotion, and stays that way
if a promotion or rollback was interrupted. Retry after a minute. If it persists, re-run the
promotion that was in progress (`promote <stream> <image>`, or `--rollback <stream>`); it
finishes where it stopped. Don't fix it by hand in Prism unless you know which image should
win.

## Readiness check: `N subnets are named 'x'`

Prism allows two subnets with the same name. Packer picks one of them, which may not be the one
with DHCP, and the build fails much later with `Timeout waiting for SSH`. The readiness check
(`--check`) counts subnets with your `subnet_name` on your `cluster_name` and fails on more
than one. Rename one in Prism. The same name on two different clusters is fine.

## Readiness check passed but the build fails on permissions

The check proves the account can view clusters, subnets, images and categories and create
categories. It cannot prove Create Virtual Machine or Update Image without making one, so those
show up in the build (with a hint) or at the first promote. The failed run clears the ready
mark, so the next run checks again.

## Promote fails with "not allowed by the schema: [\"vmExtId\"]"

Tagging an image is a read-then-write of the whole image. Images Packer publishes come from the
builder VM's disk, and Prism reads them back with `source.vmExtId`, a field its own update
schema rejects (HTTP 400). The tools drop that field before writing. Versions before that fix
failed every promote of a freshly built image; update and run the printed retry command.
