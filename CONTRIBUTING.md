# Contributing

This is a public repository. Before anything else: no organization names, hostnames, IP
addresses (outside the documentation ranges 192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24),
keys, certificates or credentials, in code, examples, commit messages or history. Use
`example.internal` / `example.invalid` for names.

## Checks before a pull request

```bash
./build.sh --lint
```

That runs `packer fmt -check`, `packer validate` for both templates and both CIS levels,
and `shellcheck`. CI runs the same plus a gitleaks scan of the full history.

Keep a private denylist of your own org strings in `.public-denylist` (gitignored, one
regex per line) and check before pushing:

```bash
git grep -I -n -E -f .public-denylist $(git rev-list --all) -- . && echo "FOUND, do not push"
```

## Changing hardening

- Add or remove skipped rules in `scap/tailoring-l1.xml` and `scap/tailoring-l2.xml`, and
  document each one in `docs/DEVIATIONS.md` in the same commit.
- Do not paste CIS benchmark text. Refer to SSG rule IDs.

## Scripts

- Provisioning scripts are numbered and run in the order listed in
  `packer/build/rocky10.pkr.hcl`. Source `scripts/lib/common.sh` and call `mark_done`.
- Fail loudly: `set -Eeuo pipefail` comes from the library; never swallow errors without
  a log line.
- Verify every download by checksum or signature. Never pipe a remote script to a shell.
- Test what you can in a `rockylinux/rockylinux:10` container (repo, base config and
  OpenSCAP plumbing work there; LVM, reboots and services need a VM).
