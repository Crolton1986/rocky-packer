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
  6. Wrapper fails unless both clones PASS and their machine-ids and host keys differ;
     on failure it deletes the image it just published (--keep-failed keeps it)
  7. Promote: tools/image-channel.sh tags the image <stream>-latest (below)
  8. build-info.txt and SHA256SUMS over everything in output/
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

## Distros

Everything distro-specific sits in one JSON file per distro, `distros/<id>.json`, read by
`build.sh`, `build.ps1` (base image lookup, signature check, default stream) and by the
Packer template (`jsondecode`), which hands the values to the provisioning scripts as
environment variables. Adding a distro that fits an existing build path is a new file plus
its key and tailoring, not code.

| Field | Used for |
|---|---|
| `id`, `label` | The file name without `.json`; the name people see |
| `family` | `el` (dnf) or `ubuntu` (apt) |
| `method` | `cloud` (start from a cloud image) or `iso` (install from the ISO) |
| `supported` | `false` until the distro has a build path; the wrappers stop on it at once |
| `stream`, `image_name` | Defaults for `image_stream` and `image_name` |
| `base.dir_url`, `base.dir_url_env` | The image directory, and the environment variable that overrides it |
| `base.file_regex`, `base.minor_regex` | Which file is the image (newest wins); the release in its name, checked after the update |
| `base.checksum_file`, `base.signature_file` | Their names, `{file}` being the image file name |
| `base.checksum_format` | `bsd` (`SHA256 (file) = …`) or `gnu` (`sha256sum` output) |
| `base.key`, `base.fingerprint` | The signing key in `keys/` and the primary key fingerprint a signature must come from |
| `repo.glob`, `repo.baseurl` | The repo files `repo_mirror_url` rewrites, and the part of `baseurl` it replaces |
| `scap.datastreams`, `scap.profiles`, `scap.tailoring` | SSG data stream names (first found wins), the profile per CIS level, the tailoring file |

`build.sh --lint` checks that every file has the fields its `supported` flag needs and that
each key file holds the fingerprint named.

Rocky 10 starts from its GenericCloud-LVM image (next section). Rocky 9, AlmaLinux and Ubuntu
publish cloud images without LVM, so the CIS filesystems can't be carved out of the root VG
the way `20-lvm-layout.sh` does. For those the plan is the ISO route below, with the layout
made by the installer (kickstart for EL, autoinstall for Ubuntu); their files say
`"supported": false` until that exists.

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

## Image channels

### The tags

| Category | Value | Meaning |
|---|---|---|
| `image-stream` | `<stream>` | passed verify for this stream |
| `image-channel` | `<stream>-latest` | the one image to deploy |
| `image-channel` | `<stream>-revoked` | taken back by a rollback |

`<stream>` comes from the build definition (`image_stream`, default `rocky10-cis-l{level}`): the
OS and major version, then the profile. The tools treat it as an opaque name, so a new OS or
profile needs no change to the tagging code. Valid names match
`^[a-z][a-z0-9]*[0-9]-[a-z0-9]+(-[a-z0-9]+)*$`, are at most 40 characters and don't end in
`-latest` or `-revoked`, so no stream name can be mistaken for a tag of another stream.

Rule: `<stream>-latest` sits on the newest image that has `image-stream=<stream>` and isn't
revoked. A lookup is one exact category match. One image means success; zero or several
images is a failure, with exit codes 2 and 3.

### Why "latest" means this

HCP Packer's `latest` channel, Google Cloud image families and Azure Compute Gallery's
`latest` all resolve to the newest image that hasn't been revoked, deprecated or excluded,
and roll back by marking the bad image. We use the word the same way, so after a rollback the
tagged image is still, truthfully, the latest image we stand behind. Unlike those, the
pointer is a stored tag, not computed at lookup time. A computed lookup always returns
something, so it can't say "there are two"; a stored tag can.

### Why one composite key, not os/profile/state categories

With separate `os`, `profile` and `state` categories, "latest Rocky 10 CIS L1" is an
intersection of three tags. Whether Prism can filter images on several categories at once
depends on the API version, and a bare `state=latest` doesn't say which stream it belongs
to. A single key and value is one exact match on any Prism Central.

### Why a separate step, not the Packer plugin

The Nutanix plugin can attach categories that already exist to the image it creates
(`image_categories`). It can't take a tag off another image, which promotion has to do, and
it runs before verify, so a tag it set would mark images that never passed. Promotion is a
v4 API step after verify (`/api/prism/v4.0/config/categories`,
`/api/vmm/v4.0/content/images/{extId}`).
Each image update is a GET for the ETag, then a PUT of the whole image with `If-Match` and a
new `Ntnx-Request-Id`, then polling the returned task. One PUT changes all of one image's
categories at once. A 412 (someone else changed the image) is re-read and retried. Images
are listed and their `categoryExtIds` checked by the tool, so nothing depends on which
fields Prism lets `$filter` use.

Category IDs differ between Prism Centrals, so the tool always looks them up by key and
value, and creates missing ones (a create that loses a race is followed by a re-read). Both
Prism Centrals run the same code; each keeps its own tags, and each build promotes on the
Prism Central it built on.

### Order of operations

Promote N: tag N `image-stream` and `-latest` (one PUT), then remove `-latest` from the
old image. Rollback: tag the fallback image `-latest`, then swap `-latest` for `-revoked`
on the bad one. Adding first means:

- If the add fails, nothing has changed. The old image is still latest and the build fails.
- If the removal fails, the tool removes the tag it just added and fails, so the old image is
  again the only latest.
- If the run dies between the two (Prism unreachable, job killed), two images carry
  `-latest`. Lookups fail with exit 3 rather than returning nothing or a wrong image, and
  re-running the same promote or rollback finishes the job.

The proposal this replaced removed the old tag first. Then a failure or interruption left no
image tagged, and lookups silently found nothing.

### When things are interrupted

| Stopped during | State left | What to do |
|---|---|---|
| build or verify | a new image with no tags (deleted if verify ran and failed) | nothing; it is never selected |
| creating categories | some categories exist | re-run; existing ones are reused |
| promote/rollback, after the add | two images carry `-latest`, lookups exit 3 | re-run the same command |
| promote/rollback, after both steps | done | nothing |

There is no lock between two promotions of the same stream on the same Prism Central at the
same time; Prism has nothing to lock with. Jenkins runs one build per job at a time; don't
promote the same stream from two places at once.

### Credentials

The tools use the build's credentials, from the environment: `NUTANIX_API_KEY` (sent as the
`X-ntnx-api-key` header) or `NUTANIX_USERNAME` and `NUTANIX_PASSWORD`. The address comes from
the var file. The bash tool passes credentials to curl through a private config file, not on
the command line. The account needs View and Create Category, and View, Update and Delete
Image.

### Testing

`tests/mock-pc.py` stands in for the part of the v4 API the tools use (categories, image
list/get/put/delete with ETags, tasks) and can fail a given image's update, answer 412 once,
or go away after N updates. `tests/image-channel.test.sh` runs the same 66 cases against the
bash and PowerShell tools: promotion, re-runs, rollbacks down to the last image, forced
re-promotion, every failure path, an interruption followed by a re-run, paging past 100
images, two streams side by side. `tests/wrapper.test.sh` runs `build.sh` and `build.ps1`
end to end with a fake `packer` against the same mock: promotion, failed verify (image
deleted, or kept with `--keep-failed`), `--no-promote`, a failed promotion, rollback.
`build.sh --lint` and CI run both. None of this has run against a real Prism Central yet.

## Local web UI

`ui/Start-ImageUi.ps1` is a Pode app in the style of the author's WxOnCallChanger: localhost
only, no sign-in, a Host-header check against DNS rebinding and an `X-Image-Ui` header on every
write against cross-site posts. It holds no tag logic of its own: it imports
`tools/ImageChannel.psm1`, and builds are the normal `build.sh`/`build.ps1` started as a child
process with `--run-id`, so the UI's history is the same `output/<pc>/runs/` a command-line
run writes. Each Prism Central gets its own `OUTPUT_DIR` so two Prism Centrals' files never
mix. Only one build runs at a time, because builds share `.tools/` and Packer's plugin folder.

Environments and image setups are separate var files. The environment file (written from the
Settings form to `ui/data/env/<id>.pkrvars.hcl`) holds the site half; a setup holds only image
variables, including the distro and its package mirror (a mirror serves one distro, so it
can't be a site setting), and is refused if it sets a site key, a credential, or anything the build scripts
pass themselves (base image, dates). That split is what makes a setup safe to zip or push to
git, and it keeps the readiness mark valid for every setup: the mark's hash covers only site
values and the key, so building another setup on a ready environment needs no new check, just
the new stream's categories (`ensure`).

The readiness check runs on save and on "Check again", with every setup's stream, and writes
the same `output/<pc>/.ready/<hash>.json` the build scripts read. A build started when the mark
is gone (a failed build, a settings change) checks first; one whose last check failed is
refused until the check passes.

API keys are kept per Prism Central (the two can use different service accounts), encrypted
the same way WxOnCallChanger does it, and passed only in the build child's environment.
`tests/ui.test.sh` starts the UI against the mock Prism Central and the fake `packer` and
drives it over HTTP: guards, environments and readiness (a bad cluster refuses builds, a new
key forces a check), encrypted keys, setups (validation, rename, zip round trip, a zip with
site data refused, send to and pull from a local bare git repository), two builds, history,
rollback and forced promotion.
