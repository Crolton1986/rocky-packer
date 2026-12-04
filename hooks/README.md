# Hooks

Optional build steps for things this repo deliberately leaves out: vendor guest tools,
monitoring or backup agents, site CA certificates.

- Off by default. Set `enable_hooks = true` in your var file to run them.
- With `enable_hooks = true` and no `hooks/*.sh`, `build.sh`/`build.ps1` stop before
  anything starts, and the local UI won't save a setup with "Run hooks" ticked.
- Every `hooks/*.sh` runs as root, in lexical order, after base configuration and before
  CIS hardening, so the OpenSCAP scan covers whatever the hook installed.
- Only `*.sh` files run. The `*.sh.example` files here are templates and never execute.
- A hook that fails stops the build. Use `set -Eeuo pipefail`.
- Keep site-specific hooks out of this public repo: add them in a private fork or copy
  them into `hooks/` in your CI job before running `build.sh`. `hooks/*.sh` is gitignored.
- Verify every download (checksum or signature). Never pipe a remote script into a shell.
