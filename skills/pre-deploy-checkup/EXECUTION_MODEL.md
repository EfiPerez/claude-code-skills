# Execution model — Opus orchestrates, Codex audits, Sonnet applies

**Status: live since 2026-09-24.** This is the normative mechanics document for
`SKILL.md` in this same folder. It replaced the simple 7-phase v1 workflow after passing the
author's planted-defect acceptance test app (not included in the published copy; see `SKILL.md`,
"Validating a change to this skill") and one end-to-end run of the skill as written.

**Provenance.** This design was argued through seven adversarial-review rounds, and rewritten
from scratch partway through rather than patched further — six
rounds produced 39 findings against an earlier version, and by round 4 nearly every new
finding was a contradiction introduced by the previous round's own fix. The rule below on
never annotating instead of rewriting exists because of that failure. Most rules below
exist because a plausible alternative was tried and broken; if you're tempted to simplify
one of them, assume that already happened once.

### Roles

| Role | Model | Owns | Must never |
|---|---|---|---|
| **Orchestrator** | Opus | Target confirmation, phase sequencing, every `AskUserQuestion`, judging each finding, the approval manifest, the readiness matrix, the final report | Bulk scanning; reading a file in order to *decide*; applying an edit itself |
| **Auditor** | Codex, read-only | Every discovery and review pass, each returning schema-valid JSON | Write any file; commit; decide scope; be asked a question |
| **Applier** | Sonnet | Applying approved batches, running baseline and verification commands, PID-scoped process handling | Choose *what* to change; expand a finding's scope; re-open a decision Opus closed |

These are the **default** roles. At Phase 0 the user may swap the auditor and the applier: Sol builds
and Opus reviews, or Claude only, with Opus reviewing and Sonnet building. Opus always
orchestrates, and the auditor and the applier are never the same model (design decision,
2026-09-24). Without a working, signed-in Codex CLI the run uses Claude only automatically.
Mechanics and options: `SKILL.md`, "Roles".

**The invariant that makes parent-owned approval affordable:** auditors return finding
*records*, never file bodies. Opus never reads a file to decide — only to apply an
already-approved change.

### Why this split, rather than merely reshuffling the defects

- **Read-only becomes structural, not declarative.** A `tools` allowlist is a boundary with
  caveats — a parent session running `bypassPermissions` or `acceptEdits` takes precedence
  over a subagent's `permissionMode`. A Codex audit run has no write capability to override.
- **It removes the `memory: user` problem by construction.** A Codex auditor has no Claude
  Code agent memory to carry one project's assumptions into another.
- **It makes the independence claim real.** An earlier approach simulated three reviewers
  inside one context. A different vendor's model in its own process is genuine independence.
- **It answers the unbudgeted-cost objection.** Codex authenticates against a separate
  ChatGPT account with its own quota and no shared billing, token or rate-limit relationship
  with Claude usage. Repeated full-repository auditing becomes cheap *on the Claude side*.
- **It supplies the structured-result contract.** Codex emits schema-conforming JSON natively
  against `reference/review-output.schema.json`, so "never use a returned summary
  line as proof" becomes schema validation rather than prompt compliance.
- **It sidesteps the subagent depth ceiling.** Codex is invoked over Bash, not the `Agent`
  tool, so an audit consumes none of the 3-layer nesting budget.
- **It separates deciding from typing.** An applier that did not generate a finding has no
  investment in it, and is far less likely to rationalise a one-line fix into a refactor.

### Hard constraints

**1. Codex reads leave the machine and cannot be confined.** `-s read-only` restricts *writes*
only. Measured 2026-09-01: Codex read a file outside its `-C` directory and all of
`~/.claude/CLAUDE.md` in 689 ms. **Design decision, 2026-11-16: the Codex secrets guard** (replaces
the 2026-09-02 "Codex may see whatever Claude can see"; full rules in SKILL.md "Codex secrets
guard"). Scope is secrets only; by default Codex may read data.
Therefore:

- **The secret / git-history scan (Phase 2, Phase 6 rescan) runs on Opus, never Codex.**
- Codex audits run against a **filtered Codex view** of the staging epoch, with every
  secret-file hit removed. No question to the user per run.
- "Sol builds" stays allowed; its brief tells it not to open secret files.
- The epoch and the view keep the working set small and lower exposure. Neither is a data
  boundary. **Never call a Codex read boundary "enforced"**, here or in any report.

**2. Codex cannot ask a question** — the same limitation as an Agent-spawned subagent. Routing
audits to Codex does not relax parent-owned approval; every decision returns to Opus, batched
by risk class.

**3. Codex never writes and never commits.** Claude writes every file; Sonnet applies every
patch. A Codex write would land outside both git staging discipline and the session checkpoint
system. **The one exception:** the user chooses "Sol builds" at Phase 0. Codex then runs only
`pdc-tx.ps1` verbs and approved commands, under `-s workspace-write`. Every project write stays a
journaled, reversible transaction, and Codex still never authors a patch or commits.

**4. A model failure never yields a passed gate.** Every role has a defined degradation path,
and every degradation is named in the report. Falling back is supported; falling back silently
is not.

### Phases

Epoch ids are assigned at run time. **No phase binds to a literal epoch id** — every phase
reads `current_epoch`.

| Phase | Model | Notes |
|---|---|---|
| 0 — Invocation, target confirm, preflight, first staging epoch, snapshot | **Opus** | Owns `AskUserQuestion`. Detects repo vs. non-repo and takes the whole-run snapshot. Builds the first staging epoch and its manifest, so every later pass has one. No confirmation gate on staging. |
| 1 — Baseline build / test / lint | **Sonnet** | **Not read-only** — see the baseline gate. Records pre-existing failures separately. |
| 2 — Secret / PII / tracked-state reconnaissance | **Opus**, never Codex (secrets guard) | Runs first for ordering reasons, not as an exposure control. May apply approved protection changes, so it is a write-permitted stage. |
| 3 — Discovery: browser persistence, path and `DATA_DIR` classification, deployment storage | **Codex**, parallel | One thread per discovery dimension. Read-only. |
| 4 — Decisions | **Opus** | Batched by risk class; approves an immutable manifest. Findings only, never file bodies. |
| 4b — Apply approved batches | **Sonnet** | One batch per invocation, as a write-ahead transaction. |
| 4c — Rebuild the epoch | **Opus** | Conditional: only if the stage changed content. |
| 5 — Final review of the changed code | **Codex** | **New threads, one per review dimension** (performance, maintainability, security). Not the Phase 3 threads. |
| 5b — Judge, then apply approved fixes | **Opus** judges → **Sonnet** applies | Revalidate each finding against current content before editing. |
| 6 — Final verification and diff rescan | **Sonnet** runs, **Claude** rescans | Baseline gate applies. Any fix arising here returns through Phase 6 before readiness. |
| 7 — Readiness matrix and five-line BLUF | **Opus** | Names which model produced each gate's evidence, and every degradation. Scope per the readiness-matrix rule below — not a 13-row matrix. |

Write-permitted stages are **2, 4b, 5b, 6, and any rollback or restore.**

#### The readiness matrix is scoped to what this skill actually does

Report only what this workflow itself verified: scope confirmation, dirty-changes
preservation, the secret scan, browser persistence, `DATA_DIR`/path compliance,
build/type/lint, tests and coverage, and the final rescan. For auth, port, and
startup/health — the user's own auth setup and health checks own those, and a
re-implementation inside this skill would soon disagree with them — report **"Owned elsewhere
(auth setup, health check) — not checked here"** rather than re-verifying or
silently omitting them. Drop dependency-advisory status and backup/rollback as gates
entirely; neither is in scope for a code checkup, and including them means the matrix can
never read "ready," which trains the reader to stop reading it.

**The final line is a count, not a verdict:** "pre-deploy code checks completed — N gates
verified, M blocked, K owned elsewhere." Deployment readiness itself stays a human
judgement assembled from this skill plus the user's auth and health checks — never a
single skill's own "ready" claim.

#### The baseline-command gate (Phases 1 and 6)

**Running a project's existing `test` / `build` / `lint` script is not read-only command
execution.** Those scripts are project-authored code, and repository content is untrusted by
default. Tests may touch live services and sensitive data — real suites do exactly this, with
database operations and a `fetch` to a localhost API. A
filesystem snapshot cannot undo a write to a live service, a deleted row, a sent email, or a
credential read out of `.env` and posted somewhere.

Before Phase 1 or Phase 6 executes anything:

1. **Read the command definitions first** (`package.json` scripts, `pytest.ini`, `Makefile`,
   CI config) and what they execute (the test files' outbound calls and write paths). Never
   execute a script whose body was not read.
2. **Approval is standing when the command is sandboxed; otherwise ask.** A command has the user's
   standing approval (design decision, 2026-09-24) only if it runs in a throwaway copy of the
   staging epoch, never in the project, and the copy has `.env`, credential files (for example
   `secrets/`) and `data/` removed. It also needs a temporary `DATA_DIR`, and its read bodies may
   contact nothing but localhost and the package registry. List every command run this way in the
   report. Ask the user only about a command that cannot be isolated like that, in plain English.

3. **Capture the exact PID** of anything started and stop only that PID — never
   `taskkill /F /IM node.exe`, which kills unrelated processes the user has running.
4. **Diff project state before and after**, so baseline-caused mutations stay distinguishable
   from workflow-caused ones.
5. **If any of that is impossible, mark the baseline `Not checked`** and continue. An
   unexecutable baseline is an honest gap; an unsandboxed one is an unbounded side effect.

### Staging epochs

Staging is versioned by mutation epoch, not created once. An epoch is a staging copy plus a
manifest of the content hashes it was built from, under an id.

- **Capture a manifest around every write-permitted stage. Rebuild the epoch and increment
  `current_epoch` only when the before and after manifests differ.** Permission decides
  whether to capture; content decides whether to increment. Incrementing on a no-op would
  invalidate valid reviewer evidence and consume a review cycle for nothing.
- **Every audit task records the epoch it read**, and every finding inherits that id. A finding
  raised against one epoch is never marked verified, settled or fixed using evidence from
  another without being re-read against the current one.
- **A result whose epoch is not `current_epoch` is never accepted** — the gate goes `PARTIAL`
  and the pass re-runs.
- Old epochs are retained until the run ends, as the evidence trail for which model saw which
  state, then deleted with the run directory.

#### Freshness is verified against the live tree, not against an id

Comparing a result's epoch id to the recorded `current_epoch` only detects the orchestrator
using its own stale copy. It cannot detect the copy having gone stale — an editor,
formatter-on-save or watch process can change a file after the epoch was built, and the pass
would return a correctly-stamped result describing content that no longer exists.

- **Before launching any pass**, hash the live files in scope and compare against the epoch's
  source manifest. Drift → build a new epoch from the live tree and launch against that.
- **Before accepting any result**, repeat the comparison. Drift that appeared during the pass
  invalidates it: `PARTIAL`, new epoch, re-run.
- **Freshness retries have their own budget — two per pass — separate from the review-cycle
  cap.** External churn is not a review cycle and must not consume one, or ordinary editor
  noise exhausts the review budget and produces `not ready` when nothing was wrong with the
  code. Unbounded retries are a liveness bug: a workflow whose purpose is to terminate with a
  verdict would never terminate.
- **On exhausting the retry budget, stop and report** `PARTIAL` for that gate — or `not ready`
  if it is required — **naming the paths that kept changing.** That output is itself useful: a
  file churning under a pre-deploy check is usually a build artifact that belongs in the
  exclusion list or in `.gitignore`.

#### Ownership is decided by content, not by path history

A path is workflow-owned **only while its current content still hashes to the latest expected
postimage the workflow recorded for it.** Once it diverges, the divergence is external —
whatever the workflow did to that path earlier. Classifying by "the workflow wrote this path
once" claims later external edits as the workflow's own, and a rollback would then erase them.

The owned change set is the per-path active-stack replay described under the transaction rules
below, and nothing else. In particular it is **not** the union of recorded postimages (a union
includes reverted batches, reporting changes that no longer exist) and **not** the
newest-epoch-versus-first-epoch diff (that is *total* change, including concurrent external
edits and baseline-command mutations).

The total diff is still worth computing. The difference between total change and owned change
is exactly the set of edits the workflow does not own, which is worth surfacing rather than
hiding.

#### The post-mutation review loop, and its cap

A fix can introduce a defect, so one post-fix review is not enough; an unbounded loop never
finishes.

1. After a mutation stage, rebuild the epoch and **re-run the complete required reviewer set** —
   performance, maintainability and security — not only the dimension that raised the original
   finding, because a fix can break a dimension that had no findings.
2. Clean → proceed. New findings → Opus judges and sorts them into the approval buckets (below), Sonnet applies what is approved, rebuild, re-run.
3. **Cap the loop at three mutation-review cycles.** On exceeding it, stop and report
   `not ready`, listing what remains open. A workflow that cannot converge in three cycles has
   found something a human needs to look at.

**A rollback or restore is a mutation.** On reversal: increment the epoch, mark every result
and gate derived from the superseded epoch `Not checked`, close that epoch's threads, and
re-run the complete reviewer set before readiness can be reported. Reversal consumes a cycle
like any other mutation. Without this, a batch can be audited, accepted, then reversed, leaving
the readiness report citing evidence for content no longer on disk.

### Threads

A pass's identity is `{phase, dimension, epoch, thread_id}`. The `thread_id` is recorded for
evidence (which reviewer run produced which finding), never used to continue a session:
reviewer sessions are unsaved (`--ephemeral` for Codex, `--no-session-persistence` for Claude;
see Logging), so every pass is a fresh process that starts with nothing but its brief.

- **Phase 3 runs one pass per discovery dimension. Phase 5 runs new passes, one per review
  dimension.** Phase 3's dimensions are browser persistence, path classification and deployment
  storage; Phase 5's are performance, maintainability and security. A Phase 5 brief never
  carries a Phase 3 pass's context, only bounded finding records, so unrelated context cannot
  settle a finding it never examined.
- **A follow-up is a fresh pass.** Before launching one, validate the prior pass's record: its
  `{phase, dimension, epoch}` must match what the follow-up is about, and its epoch must be
  `current_epoch`. A mismatch is a bug; fail loudly rather than launching something plausible.
  The follow-up's brief carries the bounded finding records it asks about and the prior pass's
  identity. Clarification context is lost this way; that is the price of keeping raw
  transcripts, which can hold a secret, off disk.
- **A mutation supersedes every pass bound to the old epoch.** New passes run for the required
  dimensions against the new epoch, and prior findings travel forward as **bounded finding
  records** (never a transcript), so the new reviewer knows what was raised and what was
  claimed fixed, and re-derives its own verdict against content it actually read.
- **Never resume any reviewer session, and never `--resume-last`.** With parallel passes, "last"
  resolves to whichever finished most recently, so a follow-up could land in an unrelated
  session and settle a finding it never saw, a failure that looks exactly like success.
- If a pass's `thread_id` cannot be captured, record the pass as `{phase, dimension, epoch}`
  with `thread_id: null`; nothing depends on it beyond evidence.

### Invocation

- **Correction, 2026-09-02 validation pass: use `codex exec` directly, not
  `codex-companion.mjs`.** An earlier draft of this section called
  `node "<plugin-root>/scripts/codex-companion.mjs" task ...`. That script is real
  (shipped by the OpenAI Codex plugin for Claude Code) but
  its `task` subcommand's own `--help` exposes `--background/--write/--resume*/--model/
  --effort` — no `-s`, `-C`, or `--output-schema`. It's a different, higher-level wrapper; it
  is not the schema-validating, sandboxed, directory-scoped invocation this design needs.
  **The verified command is the raw CLI**, re-confirmed live against the planted-defect test
  app in this pass (`<sol-model>`: see `SKILL.md`, "Roles"; omit `-m` if unresolved):
  ```
  codex exec --ephemeral --skip-git-repo-check -s read-only -C "<codex_view_dir>" -m <sol-model> \
    -c model_reasoning_effort="high" \
    --output-schema "<skill>/reference/review-output.schema.json" --json \
    "Read the brief at '<brief_path>' and follow it exactly." 2>/dev/null \
    | node "<skill>/lib/review-extract.js" "<schema>" "<phase>:<dimension>" > "<result.json>"
  ```
  **No raw byte reaches disk** (Logging, below). The JSONL event stream goes straight into an
  in-memory step, `lib/review-extract.js`, which also accepts `claude -p --output-format json`. That step takes the last `agent_message` and captures the `thread_id` from
  `thread.started`, masks secrets by pattern, and validates against the schema. It writes only the
  checked result. On a validation failure it writes the pass identity and the error, never the
  payload. `-o <file>` and `> session.jsonl` are exactly the raw-body writes Logging forbids.
  Every run up to 2026-09-24 used them, and the Codex review of that date caught it.
  Run this in the **background** (`run_in_background: true`, or the shell equivalent) —
  foreground calls hit a ~2-minute tool ceiling well before a high-effort pass finishes. Poll or wait for
  completion rather than shortening `--effort` to fit a foreground timeout.
  `--ephemeral` is required: without it Codex saves the whole raw session under `~/.codex`,
  outside every rule here. As a result there is no `resume`, and a follow-up is a
  self-contained pass (Threads). Never use `--resume-last` in any form. No plugin
  root resolution is needed at all with this form, which also removes the
  `CLAUDE_PLUGIN_ROOT` scoping problem the superseded guidance was working around.
- **A prompt carries instructions and paths. Never file content.** The reviewer reads referenced
  material from the staging epoch itself; the prompt says where to look. A finding referenced
  across rounds travels as `{id, file, line_start, line_end, finding_class}` — a reference, not
  an excerpt. This closes the last route by which a credential sharing a line with a defect
  reaches disk.
- **Never interpolate prompt text into the shell command**, even though prompts are paths-only:
  repository content is untrusted, and **a path is repository content too.** A directory named
  with a backtick or `$()` suffices. Write the prompt to a file and pass the path, then have the
  prompt say `Read the brief at '<path>' and follow it exactly.` This also sidesteps
  argument-splitting bugs when a long prompt crosses several shells.
- **The prompt file is ephemeral** — created in the run directory outside the project, securely
  removed once the invocation returns. It is an argument-passing mechanism, not an artifact.
  The same pre-write secret/PII scan that applies to results applies to prompts.
- **Effort:** `--effort high` for the security and path-classification passes; default for the
  rest. The plugin's contract says leave `--effort` unset unless explicitly requested; this
  orchestrator is an explicit requester.
- **Validate every response** against `reference/review-output.schema.json`.
  Failure → one retry with the schema restated → then degrade. OpenAI strict mode requires
  every property to appear in `required` (nullable types for optional fields) and ignores
  `minLength`, so constraints belong in `description` — the shared schema is already written
  this way.

#### Logging

- **The reviewer CLIs' own session stores count as persistence.** Every reviewer pass runs
  unsaved: Codex with `--ephemeral`, and Claude with `--no-session-persistence`. Otherwise the
  whole raw transcript lands in `~/.codex` or `~/.claude/projects` even when the pass's own
  output is clean. Both flags were checked against the installed CLIs on 2026-09-24.
- **Never persist a raw response body — for any pass, not just the secret scan.** Codex reads
  are not confined to its working directory (constraint 1), so a pass's *declared* scope
  cannot bound what its response contains, and filename patterns are a working-set heuristic
  rather than a content classifier. A path-classification auditor that wandered into an
  `.env` produces an unredacted response from a nominally non-sensitive pass.
- **Persist only the schema-valid, redaction-checked structured result**, with the redaction
  check run before the first write.
- **The redaction check is pattern-based:** PEM private-key blocks, known key prefixes (`AKIA…`,
  `sk_live_…`, `AIza…`), JWTs, and long base64 or hex runs. Matches are masked in place, and only
  the count is logged.
  - **Never build a list of the project's real secret values to match against.** That writes every
    credential into a file, which is exactly what this section forbids.
  - The auto-mode classifier blocks it as credential materialisation. That happened on
    2026-09-24; the fixture runs could use a value list only because their keys were fake.
- **The run directory lives outside the target project** — the scratchpad, or
  `$env:TEMP\pre-deploy-<run-id>\`. There is **no project-local log option for any pass**: an
  in-project log directory is one `git add .` from being committed, and many setups pre-allow
  `Bash(git add*)`.
- **On a schema failure — the case most likely to carry unredacted content — log the validation
  error and the pass identity only. Never the payload that failed validation.** Debuggability
  is worth less than the exposure it costs.
- The verdict, the epoch id, the pass identity and the structured result may be logged.

### Approval and the write-ahead transaction

**Approval binds to an immutable manifest, never to a position in a rendered table.** Between
the question and the edit, deduplication can reorder findings, an earlier batch can rewrite the
file, and a concurrent edit can change it underneath.

- The manifest carries **stable finding ids, exact paths, the patch itself, and a preimage hash
  per target file.** The table shown to the user is rendered *from* the manifest.
- **Ask only where the answer depends on the user** (design decision, 2026-09-24, replacing the
  2026-09-02 rule that put every risk class to the user with defaults pre-ticked). The first live test
  of that question showed the answer is fixed by the class, so asking only added noise. Every
  finding goes into exactly one of three buckets:
  - **Apply without asking:** every fix the workflow can implement and review whose worst case is
    not severe, such as a bundled-asset path rewrite, a `DATA_DIR` path, moving a secret into an
    ignored `.env`, or a small code fix that a review cycle can verify. Widened on 2026-10-01 for
    this skill only ("fix them all as it goes, unless it might impact severely on the app"; see
    "The user touches nothing during a run" in `SKILL.md`). The approval
    is the user's standing decision, recorded in the manifest as `approval: "standing"`. Each fix is
    still one journaled transaction, reversible with `reverse`. It is listed in the report with
    any fact the user must act on (data at the old path, a key to set on the platform before
    deploy).
  - **Needs you (report only):** anything the workflow cannot implement itself, such as rotating
    a committed secret, a new server-side store keyed to a verified identity, or new tests that
    need design. It is never offered as a question.
  - **Ask:** changes the workflow *can* make but that could severely impact the app, or whose
    correctness depends on something only the user knows: deletion of their data, dependency
    installation, schema changes, a migration of real data, an auth or session change that could
    lock users out, or any path the classifier could not classify. Ask in plain English: what changes,
    why, and what happens if not. No finding ids and no class names. One question per
    decision, and no "defer" option on a multi-select (declining is simply not ticking it).
- **Cap the interactive session.** If approved work exceeds a batch limit, apply what is
  approved, write the remainder to the report, and stop rather than continuing to prompt.
- Use `AskUserQuestion` for the "Ask" bucket. It exists in the parent, and is the reason the
  parent must own this loop.

Each batch is **one write-ahead transaction**, with states
`PREPARED → APPLYING → APPLIED`, and on failure `REVERSING → REVERSED`, or `HALTED`.

**Before the first write:**

- **Whole-batch preflight.** Verify every target's current hash against its recorded preimage,
  and verify every path the batch will create is absent — **for every item, before any write.**
  Any mismatch fails the whole batch as `STALE` with zero changes. Approval is granted per
  batch, so abort granularity must match: an item-level abort leaves a migration without its
  config change, or an auth route without its middleware.
- **Compute expected postimages from the content the batch intends to write.** Never read the
  hash back from disk afterwards — an external edit landing between the write and the read-back
  becomes the recorded postimage, so the workflow adopts someone else's change as its own and a
  later rollback erases it while every check passes.
- **Journal `PREPARED`** with batch id, epoch id, target paths, preimage and expected-postimage
  hashes, per-path completion markers, and — per path — the unique backup path, the hash the
  displaced content is expected to have, and its validation state.

**Writing:**

- **Hold the run lock across apply and reversal** — an exclusive-create lock file. It excludes a second run of this workflow, the collision most
  likely to be concurrent.
- **A target is bound to exactly one live run, and the lock is keyed to the canonical target
  root — not to the run directory.** A second run against the same target is **refused, naming
  the run that holds it**; it does not queue, and it does not proceed with a narrower scope.
  Design decision, 2026-09-15, after an implementation read the rule above as "serialise each
  operation" and released the lock between them. That produced a concurrency model this document
  never asked for, and two failures that no per-run check could see: run 1 applies `X→Y`, run 2
  applies `Y→Y`, and reversing run 1 finds itself topmost **in its own journal**, restores `X`,
  and leaves run 2 journalled active over content that is gone; a whole-run restore from run 1
  likewise replaces run 2's bytes and terminates while run 2 still claims its batch active.
  A target-global transaction registry was the considered alternative and was rejected: nothing
  in this workflow needs two concurrent runs, and the registry is more shared state to get wrong
  than the restriction costs.
- **A run releases its target only by ending.** Its binding becomes `terminal`, and transferable to
  the next run, after a whole-run restore (`RESTORED`) or `close-run` (`RUN_CLOSED`). `close-run`
  never modifies the target. It refuses unless the lock is quiescent, every transaction is
  terminal, no `.pdc-*` artifact remains anywhere in the target, and every applied change is
  verifiably on disk. Nothing may be journalled after either ending; `abandon-binding` stays only
  for a dead run whose RunDir is gone.
- **Consequently, per-run journal state is authoritative for that target.** Active stacks,
  ownership and the owned change set may be computed from one run's journal *only because* no
  second run can exist. If that restriction is ever lifted, every one of those computations
  becomes wrong and must move to shared state first.
- **Re-verify each file's hash immediately before its own write, inside the lock.**
- **Create new paths exclusively** (`CreateNew`-equivalent), so a path appearing between
  preflight and creation fails the create instead of silently overwriting a file the workflow
  did not put there.
- **Replace existing files via `ReplaceFileW` with a transaction-unique backup path**, then
  **validate that backup against the expected displaced hash before the transaction commits.**
  Match → the destination held what the workflow expected. Mismatch → `HALTED`, with both the
  displaced and the written content preserved and the path reported.
- **Never delete a backup before its validation is journalled as passed.** Cleanup is the last
  step of a committed transaction.

**Why the backup, rather than a claim of atomicity:** a lock excludes other instances of this
workflow, not the user's editor or a formatter, and Windows offers no portable
compare-and-replace-if-hash-matches. A window therefore remains between the re-check and the
replacement, and **a loss inside it is otherwise undetectable** — after replacement the file
hashes to the expected postimage, exactly what a correct write produces, so no later freshness
check can see that anything was overwritten. Preserving and validating the displaced content is
what makes such a loss **detectable and recoverable**. The window is not closed. **Do not
describe any of this as atomic** — say what it actually guarantees.

**Reversal is compare-and-swap, preflighted across the whole batch:**

- **Preflight every reversal target first** — each modified file against its expected postimage,
  each created path against its recorded state. **Only if every path matches does reversal
  begin.** Any divergence → `HALTED` with nothing restored and nothing deleted. A partly
  reversed batch is not an outcome the design permits, for the same reason a partly applied one
  is not.
- A file diverging from its expected postimage means something edited it since the batch wrote
  it. **Never overwrite a divergent file to satisfy a rollback**, and never delete a
  batch-created path that has since been modified.
- **Reversal restores from that batch's preimage only, and deletes only that batch's created
  files.** Then verify: each restored file must hash to its recorded preimage, or `HALTED`.
- **Maintain a per-path stack of active batches.** `APPLIED` pushes; a successful reversal
  **pops only that batch**, revealing the preceding active state. A path whose stack is empty is
  unowned. Reasoning from "the path's latest terminal state" instead discards surviving approved
  work: with `X → A → B → reverse(B)`, the latest terminal state is `REVERSED` although A is
  still applied and still owned.
- **Only a top-of-stack batch may be reversed.** A batch is reversible only while it is topmost
  on **every** path it touched; otherwise reverse the batches above it first. The user's decision,
  2026-09-15, closing a gap this document previously left open: "pops only that batch" said what
  a reversal does to the stack but never what reversing a *non-top* batch means on a path a
  later batch also wrote. Nothing defined the outcome, and the implementation therefore allowed
  it — with `X → A → B`, reversing `A` restored `X` over `B`'s content, destroyed approved work,
  and left `B` journalled active with its expected postimage gone, so ownership then reported a
  state no file was in. Cascading instead was rejected as more state to get wrong than the
  ordering constraint is worth. **Reject the request, naming the blocking batches** — do not
  reverse partially and do not silently widen the reversal to include them.

**Recovery re-verifies; it never resumes blindly.** On restart, the journal alone determines
what to do — `APPLYING` → reverse, `APPLIED` → leave, `REVERSING` → resume from the markers —
and a batch journalled `APPLIED` is never re-applied. Before committing, reversing or cleaning
up, **validate every outstanding backup**; an edit made while the run was interrupted must not
be overwritten just because the journal says a write was pending.

**The run-start snapshot** is the last-resort restore for the whole run. It is not the per-batch
undo, and not the owned-change-set baseline. Pre-existing dirty changes are never inside any
preimage or reversal set — a batch reverses only files it wrote, and only to the content it
found.

**A whole-run restore is itself a journaled transaction, not a file copy.** It is the most
destructive operation the workflow can perform, and it is the one operation that would
otherwise sit outside every rule above — it targets paths the workflow never wrote, and it
runs precisely when state is least trustworthy. It therefore obeys the same discipline:

- **Journal `RESTORE_PREPARED` first**, listing every path the snapshot will replace or delete,
  each path's current hash, and the batches whose active-stack entries the restore will unwind.
- **Preflight, then preserve rather than refuse.** Per-batch reversal `HALTED`s on divergence
  because a narrower undo is available. A whole-run restore is the last resort, so refusing
  leaves the user with nothing; instead **copy every divergent path's current content to the
  run's preserved-edits directory, journal that copy, and name those paths in the report.**
  A restore that silently overwrites work done since the run began is indistinguishable from
  data loss.
- **Unwind ownership explicitly.** Clear the active stack for every affected path and journal
  each affected batch as `REVERSED_BY_RESTORE` — a distinct state from `REVERSED`, because it
  was not reversed from its own preimage. Leaving stacks `APPLIED` after a restore is the
  failure mode this rule exists to prevent: the journal would claim changes the files no longer
  contain, and both the owned change set and the readiness report would be computed from it.
- **Invalidate every epoch and terminate the run.** Nothing survives a restore — not a gate
  result, not a Codex verdict, not a finding's `Verified` state. All of it was assessed against
  content that no longer exists. Report the run as terminated by restore; never resume gates
  across one.
- **Journal `RESTORED` last**, and treat an interrupted restore like any other interrupted
  transaction: on restart, the journal decides, and preserved copies are never deleted before
  their preservation is journalled as complete.

**This whole-run restore transaction is the one section of this design no adversarial-review
pass ever finished examining.** Treat it as the highest-risk part of the draft: build it last,
run it against a disposable test project deliberately, and expect to revise it before it's trusted with
anything real.

### Degradation — always reported

| Failure | Behaviour |
|---|---|
| Codex CLI missing or unauthenticated at Phase 0 | The whole run uses all-Claude mode (Opus reviews, Sonnet builds). The report's first line says so. Not a degradation of any single gate. |
| Codex CLI fails or signs out mid-run | Run the pass with the headless Opus reviewer. Report it as `audited by Claude, not Codex`. |
| Codex quota exhausted mid-run | Same fallback; the report names which passes ran on which model. |
| Non-schema output twice | Discard the pass, fall back to Claude, mark the gate `PARTIAL`. |
| Pass `thread_id` uncapturable | Record `thread_id: null`; the pass is still valid. Never resume a session, never `--resume-last`. |
| Preimage mismatch at batch preflight | Whole-batch `STALE`, zero files written. Re-preview and re-approve, or move it to the report. |
| Backup validation mismatch | `HALTED`, both versions preserved, path reported. |
| Postimage divergence at reversal preflight | `HALTED` before touching anything. The user decides. |
| Restore fails its post-verification | `HALTED`, paths reported. Never continue past a failed rollback. |
| Run interrupted mid-transaction | Journal-driven recovery with backup validation and per-path re-verification. |
| Freshness retry budget exhausted | `PARTIAL` / `not ready`, naming the churning paths. |
| Mutation-review cycle cap exceeded | `not ready`, listing what remains open. |

**A degraded run may still reach "checks completed", but the report must name every pass that
did not run on its assigned model.** "Audited" and "audited by the model we intended" are
different states, and conflating them is the same class of error as `Verified` versus
`Not checked`.
