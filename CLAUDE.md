# Instructions for Claude sessions

Read `CONTRIBUTING.md` first. This is a public repo: no org names, hostnames, IPs, keys or
credentials anywhere, including commit messages and PR text.

## Before you change anything

1. `git fetch --all --prune`, then `git branch -r` and `git log --oneline origin/<default>..<each other branch>`.
   If another branch has unmerged work touching the same files, build on it or ask the user.
   Do not re-fix what a sibling branch already fixed.
2. Start from the latest default branch (`git symbolic-ref refs/remotes/origin/HEAD`). If your
   assigned branch is behind it, merge the default branch in before editing.

## Troubleshooting

When asked to troubleshoot, first work out which branch the user is running. Ask if their
output doesn't show it (`git branch --show-current`, `git log --oneline -3` from their shell).
Fetch that branch, reproduce against its code, and commit the fix on that same branch. Don't
fix a different branch, and don't start a new one. If your session's assigned branch differs,
merge the user's branch into yours or push to theirs only if the user says so. Check the other
branches for a fix that already exists before writing a new one.

## While you work

- One branch per session at most. Never open a second branch for a follow-up; keep committing
  to the same one until it is merged.
- Small commits, one concern each, message says why. Update the docs a change affects
  (`README.md`, `docs/`) in the same commit.
- `build.sh` and `build.ps1` are parallel wrappers. A fix to one gets mirrored in the other, or
  the commit says why it doesn't apply.
- Run `./build.sh --lint` before every push. It is what CI runs. If you changed `build.ps1`,
  parse-check it with PowerShell 7.3+ (`pwsh`) and say if you could not.
- Say what you tested and what you could not (no Prism Central, no GitHub plugin download, no
  Windows). Never claim a Prism or Windows path works from a Linux-only test.

## Before you finish

- Push, open a pull request into the default branch (CI must be green), and tell the user the
  link. Do not leave finished work only on a side branch.
- Do not merge your own PR unless the user asked. Do not force-push, delete branches or
  rewrite history on a branch you didn't create.
- No unmerged diverging branches left behind: if two branches carry related changes, merge them
  into one and say so.
