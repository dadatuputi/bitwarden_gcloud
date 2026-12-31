Read the charter first: https://github.com/dadatuputi/tools/blob/main/charter/CHARTER.md (past work reviewed: v1.3.0)

# Notes for coding agents

## Names

Names of commits, pull requests and issues, and release version numbers, follow the shared standards: https://github.com/dadatuputi/tools/blob/main/STANDARDS.md

In a pull request description, put `BREAKING CHANGE:` in its own paragraph above the release-note trailers
([CONTRIBUTING.md](CONTRIBUTING.md)), and give a breaking change an `Upgrade-Action:`.

## Hygiene

What removes each kind of leftover named in the charter's "Hygiene" section. Owner: dadatuputi.

| What | Removed by |
|---|---|
| Branches | The repository setting "Automatically delete head branches" (on). |
| Worktrees and extra checkouts | Agents work in throwaway cloud sessions; none are kept. |
| Backups an agent makes | Git history; no copies beside files. |
| Artifacts, caches and temporary files | `e2e-gce.yml` deletes its own Google Cloud resources and sweeps leftovers weekly. Uploaded Actions artifacts set `retention-days`. |
| Repositories | Hosted on GitHub. |
