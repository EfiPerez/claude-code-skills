# Changelog

## [Marketplace security notice] - 2026-12-23
### Security
- Temporarily removed `pre-deploy-checkup` 1.0.0 from the marketplace. Its instructions can direct a retry or a change of executor after a permission refusal.
- Unlisting does not disable installed copies. Pause manual and automated use. If a run encountered a refusal, treat the affected checks as incomplete and verify any changes without repeating the blocked action.
- No corrected version has been released. See the [security notice](README.md) for updates.

## [pre-deploy-checkup 1.0.0] - 2026-12-07
### Added
- `pre-deploy-checkup` - readiness checks before moving a project to a shared server: secrets and git-history scan (always on Claude), discovery of browser storage, `DATA_DIR` paths and deployment storage, then performance, maintainability and security review in up to three review-and-fix cycles. Fixes are applied as journaled, reversible write-ahead transactions over versioned staging copies (`lib/pdc-tx.ps1`). Ends with a readiness matrix and a count line, never a "ready" verdict. Codex reviews by default; without a signed-in Codex CLI it switches to all-Claude mode automatically. Windows only. The test suite and test app are not included
- `skills/pre-deploy-checkup/reference/review-output.schema.json` - derived from the OpenAI Codex plugin (Apache-2.0, modified); listed in `NOTICE`

## [session-handoff 1.3.0] - 2026-12-03
### Added
- `handoff` - new optional `🗺️ Phase Map` section in the handoff template. When the work follows a multi-phase plan or build, it lists every phase of the whole plan (done / in progress / not started) plus a link to the plan file, so the resumed session sees the full progress and not only the current phase. Left out for single-task work

## [codec-loop 1.1.1] - 2026-11-11
### Changed
- `codec-review` - Step 6 now states that a `reviewed` plan stays closed: a later `renew` changes nothing, so the same plan content is never reviewed twice; only a changed plan gets a new review. Documentation only; `scripts/plan-record.mjs` already behaved this way

## [codec-loop 1.1.0] - 2026-11-04
### Added
- `codec-review` - works with the new `plan-review` mod (`EfiPerez/claude-code-mods`): when the mod starts a review of an approved plan, `codec-review` keeps the mod's review record up to date with the bundled `scripts/plan-record.mjs` (renews its lease every round, marks the plan `reviewed` at the end, removes it on abort), so an unchanged plan is not reviewed twice. Without the mod nothing changes
### Changed
- README - recommends the `plan-review` mod as an optional companion

## [codec-loop 1.0.0] - 2026-11-01
### Added
- `codec-loop` - two skills installed together: `codec-review` runs a bounded adversarial review loop between Claude and OpenAI Codex over a plan, document or codebase (Codex critiques read-only, Claude judges and rewrites, one Codex thread, 5-round cap); `codec-build` hands a frozen spec to a second model to implement and runs a bounded review-and-fix loop over the diff, with a clean-tree or snapshot gate and a commit gate. Works on Windows (PowerShell) and macOS/Linux (bash; macOS untested). Needs the Codex CLI and `codex login`; without them, both skills offer an opt-in same-family mode (a different Claude model as critic — weaker, still independent). See the README prerequisites and Privacy section
- `codec-review` bundles `references/codec-loop.md` (shared mechanics and failure playbook), `references/review-output.schema.json` and `references/troubleshooting.md`; `codec-build` links to them
- `NOTICE` and `LICENSES/Apache-2.0.txt`: the loop design is adapted from `chaseai-yt/claudex-loop` (MIT), and two reference files are derived from the OpenAI Codex plugin (Apache-2.0, modified)

## [session-handoff 1.2.0] - 2026-11-01
### Changed
- `handoff` - now always writes to the session's project folder, never into the global `~/.claude` folder (the shell's current directory can drift there after a `cd`)

## [done 1.1.0] - 2026-10-21
### Added
- `done` - creates a git repository for a new project folder: a deny-by-default `.gitignore` (`assets/gitignore-baseline`) and a secret/PII check (`scripts/first-commit-check.sh`) that must pass before the first commit; adds a remote only if your CLAUDE.md defines a convention for it
- `done` - marks the handoff this session resumed as `complete` (pairs with `session-handoff` 1.1.0)
### Changed
- `done` - stages only the files this session changed (never `git add -A` in an existing repo), covers every repository the session edited, and reports what it left unstaged

## [session-handoff 1.1.0] - 2026-10-21
### Added
- `handoff` - new `**Handoff-Status:** open` line under the title, a machine-readable lifecycle marker (`open` → `resumed` → `complete`) that scripts can use, for example to archive finished handoffs
- `resume-handoff` - marks the loaded handoff `resumed <date time>`, and looks in `archive/handoffs/` for a newer or named handoff (moving it back before use)
### Changed
- `handoff` no longer writes "wait for the user's go" as a step; `resume-handoff` treats such a step as already satisfied and starts the first real step

## [1.1.0] - 2026-10-13
### Added
- `session-handoff` - two skills installed together: `handoff` writes the current session's goal, state, gotchas and next steps to a `handoffs/` Markdown file; `resume-handoff` loads the newest one in a fresh session, checks it against the current code, and continues the work

## [1.0.0] - 2026-10-11
### Added
- Initial publish: `done` - end-of-session wrap-up (change detection, CLAUDE.md gotcha updates, tests, commit and push, status report)
