# Design

## Flow

```
build.sh / build.ps1
  1. Packer: read current version from checkpoint-api.hashicorp.com, download if needed,
     verify SHA256SUMS signature (keys/hashicorp.asc) and the zip checksum
  2. Base: list the Rocky image directory, take the newest dated GenericCloud-LVM qcow2,
     verify its CHECKSUM signature (keys/RPM-GPG-KEY-Rocky-10), read SHA256 and minor
  3. Throwaway ed25519 key in output/.keys (deleted on exit)
  4. packer build packer/build
       Prism Central imports the qcow2 by URL and checks the SHA256
       build VM boots with a temporary `packer` user (cloud-init, key only)
       00 repos      optional mirror, guards against hardcoded minors and duplicate repo ids
       10 update     dnf upgrade, required packages, fail if the minor moved
       20 lvm        grow PV, create LVs, copy data, fstab (incl. /tmp tmpfs)
       -- reboot --
       21 cleanup    free shadowed data on the root LV, relabel
       30 base       UTC, chrony, cloud-init datasources, firewalld, sshd, userns
       50 hooks      optional, off by default
       40 harden     OpenSCAP remediate with the tailored CIS profile
       -- reboot --
       40 report     OpenSCAP scan, ARF + HTML
       60 manifest   packages, versions, scan totals, checksums -> output/build/
       90 generalize dnf cache, stage image-finalize
       shutdown      image-finalize: delete build user, cloud-init clean, machine-id,
                     host keys, logs, leases, history; power off
       Packer captures the disk as image rocky-10.<minor>-cis-l<level>-YYYYMMDD-HHMM (image_name)
  5. packer build packer/verify
       two VMs from the new image, example user-data with hostnames verify-a / verify-b
       scripts/verify/checks.sh on each, OpenSCAP report, results downloaded, no image made
  6. Wrapper fails unless both clones PASS and their machine-ids and host keys differ
  7. build-info.txt and SHA256SUMS over everything in output/
```

## Base: GenericCloud image vs ISO plus kickstart

We start from Rocky's GenericCloud-LVM qcow2.

The ISO route boots the installer on AHV, feeds it a kickstart over HTTP or a CD, and
installs from scratch. Its one real advantage is full control of partitioning at install
time. It costs more: the 10+ GB DVD (or a network install with a reachable repo) has to be
uploaded to Prism, the boot command is typed over VNC and breaks when installer menus
change, and the install itself takes longer than our whole hardening run. We would also
have to reproduce what Rocky's cloud SIG already tests: cloud-init integration, virtio and
NVMe drivers in the initramfs, serial console, grub settings for clouds.

The GenericCloud image arrives with a signed checksum, boots straight into cloud-init,
and Rocky republishes it for every minor release, so we patch fewer packages. The LVM
variant removes the partitioning argument: the root filesystem is already an LV, so the
build grows the PV and carves out the CIS mount points as separate LVs. What we cannot
change from inside the image is the boot partition layout, which CIS does not care about.

## Hardening: OpenSCAP SCAP Security Guide

Rocky ships `scap-security-guide` in AppStream with a Rocky data stream
(`ssg-rl10-ds.xml`) that contains `cis_server_l1` and `cis` (Level 2 Server) profiles.
One tool applies the profile and produces the report the verify step attaches. Packages
come from Rocky's signed repos, so the hardening content needs no extra download or trust
path. Rules we skip live in an XCCDF tailoring file per level (`scap/`), and
`docs/DEVIATIONS.md` lists the same rules with reasons.

The alternative was the ansible-lockdown RHEL10-CIS role. It has finer per-control
switches, but brings Ansible and a git-fetched role into the supply chain, does not state
Rocky 10 support, does not run on a Windows control node, and still needs OpenSCAP (or
Goss) for an audit report.

Upstream ComplianceAsCode marked the RHEL 10 CIS profile as a draft at first, because it
was derived from the RHEL 9 benchmark. Coverage follows whatever Rocky ships; each
build records the SSG version it used.

## Versions: latest, recorded rather than pinned

Packer, the Nutanix plugin, the base image, the SSG content and every RPM are taken at
their latest stable release on each build. Downloads are still verified: Packer by GPG
signature and checksum, the plugin by Packer's own checksum check, the base image by
GPG-signed CHECKSUM and Prism's SHA256 check, RPMs by dnf's GPG check.

The trade-off: an upstream change (for example a new plugin major version) can break the
monthly build. It fails loudly at that point instead of drifting silently, and
`output/build-info.txt` records the exact versions of the last good build so the cause is
easy to find. The plugin constraint keeps a floor (`>= 1.3.1`, the line built on the
Prism v4 API) and no ceiling.

## Access during the build

The wrapper creates a new ed25519 key for every run and passes the public half through
build-time user-data to a temporary `packer` user with key-only SSH and NOPASSWD sudo.
`image-finalize`, run as Packer's shutdown command, deletes that user, its home and the
cloud-init sudoers file before the disk is captured. The image has no accounts with a
usable password and no authorized keys. The verify step checks both.

## Credentials

Prism credentials are read only from the environment: `NUTANIX_API_KEY` for a service
account or `NUTANIX_USERNAME` and `NUTANIX_PASSWORD`. The Prism Central address is not a
secret, so it lives in the gitignored var file (`nutanix_endpoint`), with `NUTANIX_ENDPOINT`
as a fallback.
The wrappers turn an API key into the username `X-ntnx-api-key` with the key as password,
the form the Nutanix plugin expects. Packer variables default to `env(...)` and are marked
sensitive. Jenkins maps them from its credential store, with the API key as the default. `.gitignore` excludes var files, keys and
`output/`.

## Why two separate Packer templates

Verify must run against the published image, after the build finished, and must not
create an image of its own (`image_skip = true`). Keeping it in `packer/verify/` means it
can also run alone (`--verify-only`) against any older image. The connection variables are
duplicated in both directories as identical files; `build.sh --lint` fails if they drift.
