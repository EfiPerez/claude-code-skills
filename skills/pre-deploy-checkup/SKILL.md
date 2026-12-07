---
name: pre-deploy-checkup
description: >
  Runs the pre-deploy readiness checklist before moving a project to a shared
  server. Opus orchestrates and owns every approval; Claude runs the secrets
  and git-history scan; Codex audits read-only, one thread per dimension
  (browser persistence, paths and DATA_DIR, deployment storage, performance,
  maintainability, security) over a copy with secret files removed; Sonnet
  runs baseline tests and applies approved fixes as journaled, reversible
  transactions. Phase 0 offers a role swap (Sol builds, or all Claude). Ends
  with a readiness matrix of what was actually verified and a count line;
  never claims the project is "ready for the server."

  Trigger when the user says "get the project ready for the server",
  "prepare for deployment", "server readiness check", "ready to deploy",
  "pre-deploy", or runs /pre-deploy-checkup. Also trigger when the user reports a
  checkup run got something wrong (a phase misbehaved, a row said Verified
  when it wasn't, a pass stalled or crashed): "Self-healing" fixes the skill.
---

# Pre-Deploy Checkup

Opus orchestrates, Codex audits (read-only, one thread per discovery/review dimension), Sonnet
applies approved batches as write-ahead transactions over versioned staging epochs. **Read
`EXECUTION_MODEL.md` (same folder) in full before running any part of this** — it is the
normative mechanics; this file is the procedure that follows it. Every defined term below (epoch,
thread, batch, journal state) means exactly what it means there. The transaction machinery is
`lib/pdc-tx.ps1` (CLI: `init-run`, `new-epoch`, `check-freshness`, `preflight`, `apply`,
`reverse`, `recover`, `owned-set`, `restore`, `status`, `close-run`); always call it as a separate
`powershell -File` process.

**Every question to the user stays in this session.** Codex and subagents cannot reach the user with
`AskUserQuestion`; the v1 of this skill spawned its phases through the `Agent` tool and none of
its approvals could ever reach a real user. Subagents here only apply or run what Opus already
decided.

**The user touches nothing during a run** (owner decision, 2026-10-01: "fix them all as it goes, unless it might
impact severely on the app"; this skill only, not a global rule):
- Fix every finding the workflow can implement and review, without asking.
- Ask only when a change could severely impact the app: deleting the user's data, a migration of
  real data, an auth or session change that could lock users out, or a behaviour change users
  would notice badly.
- Never hand the user commands to paste or steps to run. When a route is blocked, take the other
  legitimate route yourself (Phase 4b). Hand them an action only when every route is blocked, and
  then only the one smallest exact step.

## Requirements

- **Windows with Windows PowerShell 5.1 or later.** The transaction library (`lib/*.ps1`) uses
  Windows file APIs (`ReplaceFileW`, file handles) and is not supported on macOS or Linux.
- **Node.js** (for `lib/review-extract.js`) and **git** (for history scans).
- **Claude Code** with access to Opus and Sonnet.
- **Optional: OpenAI Codex CLI**, signed in. Without it the skill runs in all-Claude mode (Phase 0
  step 0).

**One convention it checks against:** on a shared server only one mounted folder survives a
redeploy. The skill expects every path the app writes (data, uploads, generated files, caches) to
resolve from one base directory set by a `DATA_DIR` environment variable. Any write outside it is
a finding. If your platform uses another name for that variable, say so when you invoke the skill.

## Roles — the default, and the user's choice

**Default: Opus orchestrates · Codex (Sol model) reviews · Sonnet builds.** "Builds" means
running the approved baseline and verification commands and applying approved batches through
`pdc-tx.ps1`. Phase headings below name the default role; read "(Codex)" as *the reviewer* and
"(Sonnet)" as *the builder*.

**The Codex model** (`<sol-model>` below) is the newest-version `gpt-<N>-sol` /
`gpt-<N.M>-sol` slug listed in `~/.codex/models_cache.json` (Sol family only). If that file is
missing or unreadable, pass no `-m` and let Codex use its own default.

Phase 0 states the default and proceeds with it without asking (owner decision, 2026-10-04: no
confirmation between steps). Ask with `AskUserQuestion` only when the invocation itself is
ambiguous about roles. The user picks another option by naming it when they invoke the skill
("sol builds", "all Claude"). Options, default first:


| Option | Reviewer | Builder |
|---|---|---|
| Keep the default (Recommended) | Codex `<sol-model>` | Sonnet |
| Sol builds, Opus reviews | Opus | Codex `<sol-model>` |
| All Claude | Opus | Sonnet |

**No Codex → All Claude, automatically.** Phase 0 step 0 checks Codex. If `codex --version` or
`codex login status` fails, the run switches to **All Claude** without asking: Opus reviews,
Sonnet builds. Sonnet cannot also be the reviewer, because the builder and the reviewer are
never the same model. Say so in Phase 0's scope line and in the report's first line
(`Codex not available — all-Claude mode`). All-Claude mode sends nothing to OpenAI. It is weaker
than a cross-vendor review (models from one family share more blind spots), but every pass is
still an independent reviewer that sees only its brief. To use Codex next time: `npm install -g
@openai/codex`, then `codex login`.

Whatever is chosen:
- **Opus always orchestrates.** It owns every question and every judgement, and computes the
  patch content in the manifest. Codex cannot ask a question, and the builder never chooses what
  to change.
- **The builder and the reviewer are never the same model.**
- **The builder never edits a project file by hand.** It runs only the approved commands and CLI
  verbs.

**Every review pass runs on the chosen reviewer:** every Phase 3 dimension and every Phase 5
dimension. **Phase 2 and the Phase 6 rescan always run on Opus** (secrets guard, below). Where a phase below names `codex exec`, `codex --version` or a
Codex thread, that is the form for a Codex reviewer. With Opus reviewing, use the invocation below.
The brief-to-file, freshness, schema and redaction discipline is identical. The "Codex missing →
Claude" degradation applies only when Codex is the reviewer, and **Codex never reviews a run in
which it builds.**

How each non-default role runs:
- **Opus as reviewer:** one headless process per pass, with the brief passed as a file:
  `claude -p --model claude-opus-5-5 --restricted --strict-mcp-config --tools "Read,Grep,Glob"
  --no-session-persistence --output-format json --permission-prompts none`.
  - Run it from the epoch directory.
  - `--permission-prompts none`: nobody answers prompts in a reviewer pass, so anything that
    would prompt is denied at once and Claude is told not to retry it.
  - `--restricted` removes the command-running tools, ignores user, project and local settings,
    and confines file tools to the working directories. `--tools` is the complete tool set.
    `--allowedTools` only grants permission and would not remove Edit or Write.
  - `--no-session-persistence` keeps the raw session off disk.
  - Probed 2026-09-24: the reviewer reported exactly Glob, Grep and Read.
  - **Passes that must read git history** (Phase 2 and the Phase 6 rescan) run from the live
    repository instead, with `--add-dir <epoch_dir>`,
    `--tools "Read,Grep,Glob,Bash"` and
    `--allowedTools "Bash(git log:*),Bash(git show:*),Bash(git rev-list:*)"`.
    - Their brief uses `git log --all --stat` and `git show <rev>:<path>` **without `-C`**,
      because the patterns do not match `git -C …`. The brief still names the epoch as the tree
      under review.
    - Probed 2026-09-24 in a plain repository: `git log` ran, and `touch` was blocked before it
      ran.
  - Its stdout goes through the same in-memory extract, redact and validate step as a Codex pass.
    Validate against the schema exactly as for Codex.
  - **Never an `Agent` subagent.** `CLAUDE_CODE_SUBAGENT_MODEL=sonnet` can quietly make an
    "Opus" subagent Sonnet. A headless `--model claude-opus-5-5` call was confirmed on Opus on
    2026-09-24 (its `modelUsage` names it).
  - Cost moves from the user's Codex quota to the user's Claude usage, at about 13 passes per run.
  - A full pass on Opus has not run yet: the first run that picks it is its validation.
- **Sol as builder:** `codex exec -s workspace-write`, running only the CLI verbs and commands its
  brief names.
  - This is the one exception to `EXECUTION_MODEL.md` constraint 3. Its only writes are journaled,
    reversible `pdc-tx` transactions.
  - Not yet exercised on a real run; the first run that picks it is its validation.
  - The auto-mode classifier has denied write-capable Codex calls before. After about 3 denied
    tries, fall back to Sonnet and report the degradation.

The report's first line names the roles used.

## Codex secrets guard (2026-11-16)

Replaces an earlier "Codex may see whatever Claude can see" decision, which a skill-risk
scanner flagged as a critical exfiltration path. **Scope is secrets only** (credentials, keys,
tokens, `.env`); by default Codex may read data files (databases, exports). If the project holds
sensitive data, add its data folder to the staging exclusions (Phase 0 step 4). No question to the
user; it just runs.

- **Codex reads a filtered view, never the epoch or the live repo.** After every `new-epoch`
  (Phase 0 step 4, Phase 4c, the post-mutation loop), copy `<run>\epochs\epoch-N\files` to
  `<run>\codex-view\epoch-N\`, then delete from the copy every file matching the secret-file scan
  below. Write the removed relative paths to `<run>\codex-view\epoch-N.removed.txt`.
  Every Codex `-C` points at this view. Freshness checks still run against the epoch; the view
  is derived from it.
- **The secret-file scan** matches file names, not content:
  ```
  .env  .env.*  (but not .env.example / .env.sample / .env.template)
  auth.json  .credentials.json  .npmrc  .pypirc  .netrc
  *sa-key*.json  service-account*.json
  *.pem  *.key  *.pfx  *.p12  id_rsa*  id_ed25519*
  *token*  *secret*  *credential*   (files, not source code: skip *.js/*.ts/*.py/*.md etc.)
  ```
  List names with Glob or `Get-ChildItem -Recurse -Force`, never Grep: Grep skips files named in
  `.gitignore`, `.ignore` or `.rgignore`, so a secret file listed there would be missed. Hits are
  never quoted or summarised into a brief.
- **Phase 2 and the Phase 6 rescan never run on Codex.** They must read secrets, `.env` and git
  history (where a removed secret still lives), so they always use the Opus reviewer invocation
  from "Roles" (the git-history form), whatever roles were chosen. Report them as `audited by
  Claude (secrets guard)` — by design, not a degradation. Opus is never the builder, so
  "builder ≠ reviewer" still holds.
- **"Sol builds" stays allowed.** It runs in the real project, where secret files can't be
  removed; its brief tells it not to open, print or copy them (the weakest part of the guard).
- **Briefs never contain secret values or connection strings**, and every Codex brief tells it
  to stay inside its working directory and not open `.env`, credential, key or token files.
- **Not a boundary.** Codex can still read any file the user's account can (`EXECUTION_MODEL.md`
  constraint 1). Never call the guard enforced.

## Progress checklist — shown after every phase

After each phase completes (and after each review cycle), show the run's checklist. It has one
row per phase, a status, and a one-line result. The user asked for this on 2026-09-24: this skill
replaced several separate skills, and a long run otherwise gives no sense of where it is.

| # | Step | Status |
|---|---|---|
| 0 | Set up: roles, scope, staging copy | ✅ Done — result |
| 1 | Baseline: tests and build | ⏳ Running |
| 2 | Secrets and personal-data scan | ⬜ |
| 3 | Discovery: browser storage, paths, deployment storage | ⬜ |
| 4 / 4b / 4c | Decisions, apply, rebuild the staging copy | ⬜ |
| 5 / 5b | Review cycle N of ≤3 (performance, maintainability, security), judge and apply | ⬜ |
| 6 | Tests and build again, final rescan | ⬜ |
| 7 | Report, close the run | ⬜ |

Statuses: ✅ done, ⏳ running, ⬜ to do, ⚠️ done with a problem (name it in the result). Add
one 5 / 5b row per review cycle.

## Phase 0 — Invocation, target, preflight, first epoch (Opus)

0. **Check Codex, then set the roles** as described in "Roles" above. Run `codex --version` and
   `codex login status`. Either fails → all-Claude mode ("No Codex → All Claude"). Otherwise
   state the default and proceed with it, unless the invocation names another option. Never run
   `codex login` yourself; it is interactive.

1. **Resolve the target**: the path the user named (absolute, relative, or a bare folder name to
   search for next to the current project), otherwise the current project root. If more than one
   candidate matches, ask once with `AskUserQuestion`; never guess.
2. **Detect repo vs. non-repo.** If a git repo, capture `git status --short
   --untracked-files=all` as the run-start snapshot (`EXECUTION_MODEL.md`'s "run-start
   snapshot" — last resort only, never the per-batch undo). `init-run` records it as
   `dirty-state.txt`.
3. **Create the run directory outside the project** — `$env:TEMP\pre-deploy-<run-id>\`.
   No project-local log path exists for any pass; see the Logging section of
   `EXECUTION_MODEL.md`.
4. **Build the first staging epoch** (`init-run`, then `new-epoch`; pass `-RunDir` and
   `-TargetRoot` to both, and to every later `new-epoch` — without `-TargetRoot` it fails with
   "Cannot bind argument to parameter 'TargetRoot'"): the library copies the
   in-scope files to `<run>\epochs\epoch-0\files`, hashes them, and records the manifest.
   No confirmation gate on staging itself. Then build the Codex view for it ("Codex secrets
   guard").
   **A custom `-Exclude` replaces the default list; it does not add to it.** The defaults
   (`lib/pdc-common.ps1`) are `.git,node_modules,dist,build,.venv,venv,__pycache__,.pytest_cache,.next,coverage`.
   **`data` is not among them**, so by default the app's live database and any data snapshot are
   staged and readable by every reviewer, Codex included (data is outside the secrets guard by
   default). Add `data` (or the app's own data folder) when the data is sensitive. Through the CLI, pass a custom list as one comma-separated
   argument that repeats the defaults and adds the extra names
   (`-Exclude .git,node_modules,dist,build,.venv,venv,__pycache__,.pytest_cache,.next,coverage,data`).
   Before F35 was fixed, the CLI took that as a single name and excluded nothing.
   An empty element is refused, and a name that contains a comma cannot be passed through the
   CLI.
   **If `init-run` is refused, the previous run did not close** (Phase 7 ends every run with
   `close-run`, which leaves a binding the next run takes over directly). If the refusal names a
   run directory that still exists, that run is live or was interrupted: stop and tell the user
   (`recover` it, then `close-run` it). Use `abandon-binding` only for a dead run whose run
   directory is gone.
5. State the scope in one line (file count), how many secret files the Codex view leaves
   out, and that the secrets scan runs on Claude. Do not claim Codex *cannot* read them — per
   `EXECUTION_MODEL.md` constraint 1 it is a mitigation, not a boundary. This is the one
   human-facing disclosure in the whole run; do not skip it.

## Phase 1 — Baseline (Sonnet)

Follow the baseline-command gate in `EXECUTION_MODEL.md` exactly: read command bodies
before showing them, ask only for a command that can't be sandboxed (standing approval otherwise), sandbox what the toolchain
allows (temp `DATA_DIR`, fake credentials, network isolation), capture the exact PID of
anything started and stop only that PID, diff project state before/after. Run in a copy of
the staging epoch, never in the project. If any of that isn't possible for this project's
toolchain, mark the baseline `Not checked` and continue — never run an unsandboxed script to
avoid an honest gap. Run the suite more than once: a single pass cannot tell a flaky test from
a stable one.

## Phase 2 — Secret / PII / tracked-state reconnaissance (Claude only — secrets guard)

Runs first for ordering, not as an exposure control — a later phase must never read a
live secret this phase could have found. May write (move secrets to `.env`, etc.), approved
per Phase 4's three buckets. Audit first, remediate second: the audit pass only reports, and
nothing is changed until Phase 4 has sorted its findings. The audit pass runs as the headless
Opus reviewer (git-history form, see "Roles"), never on Codex ("Codex secrets guard"). On any write here: capture a manifest before
and after; increment `current_epoch` only if the manifest changed. Remediation candidates may
instead be carried into the Phase 4 manifest, so one apply stage covers every approved fix.

**The staging epoch has no git history.** `.git` is in the default exclusions, so a reviewer
confined to the epoch cannot see a committed-then-removed secret at all. The Phase 2 brief (and
the Phase 6 rescan's) must name the live repository and tell the reviewer to inspect history
there with read-only git commands, reporting a history-only secret by its path inside the repo.
The Opus reviewer runs from the repository and uses `git log --all --stat` / `git show
<rev>:<path>` without `-C`; see "Roles". Found by the
2026-09-24 end-to-end run; the earlier fixture runs hid it by staging a hand-made copy that
included `.git`.

**The brief must say a committed-then-removed secret is Critical, not just
`secret-exposure`.** A real pass against a test app with a planted history-only secret
(2026-09-02 validation), given only the schema and no further guidance, correctly found
the history-recoverable secret and correctly recommended rotation in prose — but rated
it Medium: the classic downgrade-because-it's-gone-from-the-working-tree mistake.
State explicitly in the brief: a secret recoverable from tracked history is Critical
regardless of working-tree state, full stop — don't rely on the model inferring that
from the schema's severity descriptions alone.

**Moving a secret into `.env` is only half the fix when the app builds a container.** A
`COPY . /app` with no `.dockerignore` bakes the new `.env`, and the secret in it, into the image.
The 2026-09-23 fixture re-review caught exactly this regression, introduced by a
move-the-secret-to-`.env` remediation itself. Any batch that creates `.env` also creates or extends
`.dockerignore` to exclude it, alongside the `.gitignore` entry, and excludes `.git/` as well,
because `COPY .` also ships the history, and any secret in it, into the image.

**Moving a secret out of the source does not close it if it was ever committed.** The key is still
recoverable from history, so the finding stays open as rotation-required and Phase 7 reports it
`not ready`, never `Verified`. The re-run 4 post-apply review and the 2026-09-24 end-to-end Phase 6
rescan both reported exactly this (critical, "rotate the key"). Rotation is a human action outside
this workflow.

## Phase 3 — Discovery (Codex, parallel, read-only)

Open **one thread per dimension** against `current_epoch`: browser persistence, path/
`DATA_DIR` classification, deployment storage. Each invocation:

1. **Codex reviewing:** confirm `codex --version` still resolves. If Codex has become missing or
   unauthenticated since Phase 0, run this dimension with the Opus reviewer invocation from
   "Roles" and report `audited by Claude, not Codex`.
   **Opus reviewing:** use the Opus reviewer invocation from "Roles" for steps 1-6. Everything
   else about the pass stays the same.
2. Write the brief to a file in the run directory (never interpolate it into the shell
   command — a path is repository content too). The brief points at the staging epoch
   and states the dimension's scope; it never contains file content or a `seed_id` if
   this run is against a fixture. Two things every brief states, both measured on the
   2026-09-23 fixture runs:
   - **Where authentication lives.** If the project's docs or config show it is deployed behind
     an authenticating proxy (for example Google IAP, Cloudflare Access, oauth2-proxy), the brief
     says authentication is enforced in front of the app: per-route authn/authz is out of scope,
     but trusting an identity header the app does not verify stays in scope. Without this, every
     app draws an "endpoint has no access check" finding, including a correct one. If there is no
     such evidence, the brief says authentication is in scope.
   - **The browser-persistence severity scale is data impact.** Preferences lost on a machine
     change are low or medium; anything that can expose one user's data to, or attribute it
     to, another user is at least medium. The schema's security rubric uses the same words for a
     different scale, and the same seed was graded medium, medium, then low across three runs
     when the brief didn't say which scale.
3. Before launching: `pdc-tx.ps1 check-freshness -Epoch <current> -PassId <phase>:<dimension>`
   (live tree vs. the epoch's manifest). Drift → rebuild the epoch, launch against the new
   one. Always pass `-PassId`: the two-retry budget is per pass, and without an id every caller
   shares one `default` budget (F33). The CLI takes the run lock, so serialise the checks for
   passes you launch together.
4. Launch the reviewer **in the background**. For Codex, use the verified
   `codex exec --ephemeral -s read-only -C <codex_view_dir> -m <sol-model> --output-schema
   <skill>/reference/review-output.schema.json --json "Read the brief at '<brief_path>' and follow
   it exactly."` form from `EXECUTION_MODEL.md`'s Invocation section. Its stdout goes straight
   into `lib/review-extract.js`, which extracts, redacts and validates in memory. Never pass
   `-o`, and never redirect the output to a file. Background matters — a foreground call hits a ~2-minute tool
   ceiling before a high-effort pass finishes (confirmed in the 2026-09-02 fixture
   validation pass). `--effort high` for path-classification and security dimensions,
   default for the rest. Validate the response against the schema; failure → one retry
   restating the schema → degrade to Claude, mark `PARTIAL`.
5. Before accepting: repeat the freshness check. Drift → `PARTIAL`, new epoch, re-run,
   consuming one of two freshness retries for this pass — never the review-cycle budget.
6. Record `{phase: 3, dimension, epoch, thread_id}` with the result.

## Phase 4 — Decisions (Opus)

Render the approval manifest from the accumulated findings across Phase 2's remediation
candidates and Phase 3's discovery — never from a rendered table position. Sort every
finding into the three buckets in `EXECUTION_MODEL.md`'s approval section:
- **apply without asking:** every fix the workflow can implement and review whose worst case is
  not severe, on the user's standing approval (see "The user touches nothing during a run");
- **needs you:** report only, for anything the workflow can't implement;
- **ask:** only the real choices: anything that could severely impact the app (deleting their data,
  a migration of real data, an auth or session change that could lock users out), dependency
  installs, unclassifiable paths.

If the "ask" bucket is empty, ask nothing. When it isn't, ask in plain English: what changes,
why, and what happens if not, with no finding ids or class names. The 2026-09-24 live test showed
why this matters: asked "Apply the reversible-mechanical batch (paths:F1, …)?", the user could not tell
what it meant, and both questions had only one sensible answer. **Every fact a question states
comes from an untruncated check.** On 2026-09-24 a search piped through `| head` cut off
`services/seed.js`, the question said a folder was unused, and the user decided on that false premise.
Cap the interactive session:
apply what's approved, defer the rest to the report, and don't keep prompting past the batch
limit.

## Phase 4b — Apply (Sonnet), write-ahead transaction

Follow the write-ahead transaction section of `EXECUTION_MODEL.md` exactly: whole-batch
preflight against preimage hashes before any write, compute expected postimages from
what's about to be written (never read back from disk), journal `PREPARED` →
`APPLYING` → `APPLIED`, hold the run lock across the whole apply, `ReplaceFileW`-style
replacement with a transaction-unique backup validated against the expected displaced
hash before commit, never delete a backup before its validation is journalled. In practice:
`pdc-tx.ps1 preflight`, then `apply`, then verify with `owned-set` and per-file hashes against
the content files. The applier never edits a file by hand.

**If the auto-mode classifier blocks the builder's `apply`** (`[Self-Modification]`, seen
2026-10-01; the script lives under `~/.claude/`), Opus runs that same verb with the same approved
manifest from the main conversation. That attempt went through first time. Report it as
`applied by Opus, not the builder`. Never hand the user the commands to paste: the user touches
nothing during a run. If the main-conversation call is blocked too, stop and report it.

## Phase 4c — Rebuild the epoch (Opus)

Only if Phase 4b's manifest changed. Increment `current_epoch` (`new-epoch`); close every
thread bound to the superseded epoch; build the new epoch's Codex view ("Codex secrets guard").

## Phase 5 — Final review (Codex, new threads)

**New threads, never Phase 3's** — performance, maintainability, security, against
`current_epoch`. Prior findings from earlier epochs travel forward as bounded records
(`{id, file, line_start, line_end, finding_class}`), never as transcript, in two lists: the
ones a batch claimed to fix (verify the fix, report anything it broke) and the ones deliberately
left open (do not re-report). Same invocation discipline as Phase 3 (brief-to-file, freshness
checks before launch and before accept, schema validation with one retry then degrade).

## Phase 5b — Judge and apply (Opus judges, Sonnet applies)

Same manifest-and-transaction discipline as Phase 4/4b. Re-validate each finding against
`current_epoch`'s actual content immediately before applying — a Phase 4b batch may have
already changed the file a Phase 5 finding cites.

## Phase 6 — Final verification and rescan (Sonnet runs, Claude rescans)

Re-run the baseline gate's approved commands against the final epoch. **The builder writes
`<run>\verify.json`, and the step is not done until the file exists and parses**
(`<run>\baseline.json` for Phase 1, same shape). The shape is `{phase, epoch, copy,
commands: [{cmd, env, exit, tests, pass, fail, skipped, failing, log}], side_effects:
{new_top_level, listening_ports}}`. Phase 7 reads the gates from this file, never from the
builder's prose. Name the file and its shape in the builder's brief: the 2026-09-23 fixture run
asked for it only in passing, and the builder skipped it. Run the Phase 2
secret-scan method again, read-only, against everything every prior phase touched — including
the git history, per Phase 2. Any new fix required here returns through Phase 6 again before
readiness — this phase is the last write-permitted stage before Phase 7, and Phase 7 must never
run against a tree a Phase 6 fix hasn't been re-verified on.

**When a batch changed a default** (a config fallback or an env-var default), run the suite twice:
once with the setting as the developer's machine sets it, and once with it unset. On 2026-09-24
making an unset `NODE_ENV` mean `production` left all 60 tests green with `development` set. Two
tests failed only with it unset, because they had silently relied on the old default.

## The post-mutation review loop

After **any** mutation stage (4b, 5b, or a rollback), rebuild the epoch and re-run the
**complete** required reviewer set (performance, maintainability, security) — not just the
dimension that found something — because a fix can break a dimension that had no findings.
Cap at three mutation-review cycles; exceeding it means `not ready`, with what's still open
listed. A rollback counts as a mutation and consumes a cycle too. A cycle whose judged findings
are all deferred makes no mutation and ends the loop.

## Phase 7 — Readiness matrix and report (Opus)

Report exactly the gates this workflow verified — scope, dirty-changes preservation,
secret scan, browser persistence, `DATA_DIR`/path compliance, build/type/lint, tests and
coverage, final rescan — each as `Verified` / `Not checked` / `PARTIAL` / `not ready`.
For auth, port, and startup/health: `Owned elsewhere (auth setup, health check) — not
checked here`. No dependency-advisory or backup/rollback rows. Name which model produced
each gate's evidence and every degradation that occurred (`audited by Claude, not
Codex`, etc. — "audited" and "audited by the intended model" are different claims).
Under the matrix, list in plain English every fix applied without asking, each with any fact the user
must act on, and then every "needs you" item. Then one line, **Kept away from Codex:** the paths
the Codex view removed (from the `*.removed.txt` files, deduplicated), or "nothing found".

**Final line is a count, never a verdict:**
`pre-deploy code checks completed — N gates verified, M blocked, K owned elsewhere.`
Never claim the project is ready to deploy; that judgement is the user's, assembled from this
report plus their own auth and health checks.

**Then end the run:** `close-run -RunDir <run> -Reason "report delivered"`, then delete the run
directory. `close-run` never modifies the project. It refuses, naming what blocks it, if a batch is
not finished (`recover` first, or the user decides a `HALTED` batch), if any `.pdc-*` file is left in
the project, or if an applied change is not actually on disk. Report any refusal, and don't work
around it. It lists new empty directories as `ResidualDirectories`; mention them. Delete the run
directory only after a `CLOSED` result: its epochs hold full copies of the tree, including any
`.env` a batch created, so it must not outlive the report. Applied batches stay applied in the
project; only the evidence goes.

## Teach new projects — after every run

A finding that any new app would repeat if built the same way is a build-time defect, not just
this project's problem. Examples: identity state kept in a cookie, a whole-record preferences
`PUT`, a root-only `.dockerignore`. Each one should become an instruction for new projects, so
the next app is built right.
- If the user keeps a build-rules file for new projects (for example a `BUILD_RULES.md` read by a
  project-setup skill), add each new one there as a numbered rule. Say what to do and why, and
  name the run. If no such file exists, list them in the report's addendum as "Lessons for new
  projects" instead; never create one without asking.
- Skip anything this project alone could get wrong. List the rules added in the report's
  addendum.

## Degradation, restated as a checklist

Before reporting any gate, confirm none of `EXECUTION_MODEL.md`'s degradation rows
applies silently. If one does, it's a report line, not a thing to quietly work around.

## Validating a change to this skill

The original author validated this skill against a planted-defect test app (one seeded defect per
finding class, plus a clean control app) and a PowerShell regression suite for `lib/`. **Neither is
included in this published copy:** the test app deliberately contains fake credentials, which
secret scanners (including GitHub's) cannot tell from real ones. Before relying on a brief,
reviewer or `lib/` change, test it on a disposable copy of a small project of your own, never on
real work.

## Self-healing — when the skill itself is what broke

**This skill is meant to get better every time a run exposes a defect in it.** A lesson that
only reaches the final report, or only lives in a log, changes nothing about the next run: the
skill files are the only durable memory it has. So a defect found during a run is fixed at its
source, in the same session, after the report — the user should never have to ask "will it happen
again?".

**What counts.** A defect in the *skill*, not in the target project (finding the project's
problems is the normal job). Triggers:

- a phase instruction that is wrong, impossible, or ambiguous enough that you had to guess;
- a pass that stalls, crashes, or returns a result the phase can't use, or an approval that
  never reaches the user;
- a row that would have said `Verified` for something the workflow did not actually verify;
- the user correcting the run ("that's wrong", "you skipped X", "that wasn't fixed").

**The loop:**

1. **Finish the current run honestly first.** Do not edit a skill file mid-phase — the run
   would then follow two different rulebooks. Mark the affected phase `Not checked` or
   `PARTIAL` with the defect named in its row; never quietly work around it.
2. **Find the root cause and its owner** by reading the code or instructions end to end. It is
   in exactly one place: this `SKILL.md`, `EXECUTION_MODEL.md`, or the `lib/` machinery. Fix it where it lives, not by
   adding a compensating instruction here.
3. **Fix it generally, never for the project that triggered it.** One rule that closes the
   class beats a narrow special case. Don't invent guards for failures that never happened.
4. **Never heal by loosening a safety gate.** Removing an approval prompt, downgrading a
   `not ready`, relaxing a HALT, or weakening a test to make a run pass is not a fix. A
   `BATCH_HALTED`/`RESTORE_HALTED` is the machinery refusing to guess; treat it as a skill
   defect only if the root cause shows the halt itself was wrong.
5. **Verify the fix, both ways.** Show that the original failure is now caught or impossible,
   and that the change doesn't misfire on a case it shouldn't touch. For `.ps1` changes, keep
   the file's UTF-8 BOM (Windows PowerShell 5.1 misreads non-ASCII without it) and confirm it
   parses (`[System.Management.Automation.Language.Parser]::ParseFile`). For `lib/`, a fix needs
   a check that fails on the old library and passes on the new one, run in a scratch copy — a fix
   without a failing-then-passing test is not done.
6. **Log it** in `reference/incident-log.md`: dated, terse, and ending with a
   `Now caught by:` line that names the rule, check, or test enforcing it. If nothing can
   (a Codex outage, a platform bug outside this skill), write `Now caught by: nothing — <why>`
   and tell the user so plainly. An entry without that line is a lesson that evaporated.
7. **Report it and stop.** Tell the user what broke, where the fix went, and how it was verified, as
   a short addendum under the final report. Do not commit; the user decides that.

The log is read only during this loop, never on a normal run, so it can grow without costing
every invocation.
