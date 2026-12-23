# Notes for coding agents

## Names

Commit subjects and pull request titles follow [Conventional Commits 1.0.0](https://www.conventionalcommits.org/en/v1.0.0/):
`type(scope): description`, at most 72 characters. The scope is optional. Mark a breaking change with `!` and a
`BREAKING CHANGE:` footer. Issue titles are plain sentences with no prefix. Nothing older is renamed.

Types: `feat` (new behaviour), `fix` (bug), `perf` (faster), `refactor` (same behaviour, new shape), `docs`, `test`,
`ci`, `build` (packaging and dependencies), `chore` (upkeep), `style` (formatting), `revert`.

In a pull request description, put `BREAKING CHANGE:` in its own paragraph above the release-note trailers
([CONTRIBUTING.md](CONTRIBUTING.md)), and give a breaking change an `Upgrade-Action:`.
