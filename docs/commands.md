# Command reference

The normative reference for ai-flow's five commands: each one per surface,
with flags, the state-dependent decision tables, and every refusal message
verbatim (refusals are UX — if you got one, you should be able to find it
here by searching). The end-to-end story of a plan — authoring, splitting,
building, iterating — lives in [plan-lifecycle.md](plan-lifecycle.md);
internals live in [architecture.md](architecture.md).

## The consistency rule

`/ask` and `/edit` always operate on the **document** — the issue body or
the PR description. `/build` always operates on **code** — open a PR from
an issue, iterate on the head branch from a PR. `/split` operates on the
plan's **decomposition** — its native sub-issues. `/learn` operates on the
repo's **learnings** — the always-on index and its detail skills.

Commands are recognized only at the start of a comment line (prose mentions
never fire). Quote-reply (select rendered text, press `r`) is the section
anchor — the remote cmd+L.

## Flag grammar

Flags select **machine-actionable mode only** — the tokens the dispatcher
acts on before launching the agent (which evidence to assemble, which run
cost to expect): `/split --dry`/`--apply` pick a phase, `/build --split`
picks a shape, `/learn --scan`/`--promote` pick an input mode. Everything
after the flags — the rest of the line, following lines, the quoted block
above — is **content the agent judges**: statements, targets, steering. So
`/learn --scan the backend and its clients, focus on error handling` parses
one flag (`--scan`) and hands the rest to the agent verbatim.

Two flags `/learn` deliberately does *not* get: no `--dry`/`--apply`,
because every capture form already **is** two-phase — the proposal PR is the
staged change and merge is the apply (`/split` needs explicit phases only
because its staging medium is the issue body itself). And no
`--split`/routing flag, because where learnings land (same repo, another
repo, the org tier) is target scope — rubric-judged content under this same
principle, not a mode.

## Surfaces at a glance

| | Issue | PR conversation | PR review thread | PR review summary |
|---|---|---|---|---|
| `/ask` | ✅ answers on the plan | ✅ answers on the description | ✅ answers threaded, line anchor as scope | ✅ answers on the review panel |
| `/edit` | ✅ edits the plan body | ✅ edits the description | ✅ edits the description, anchor as focus | ✅ edits the description |
| `/split` | ✅ dry / apply / bare | — | — | — |
| `/build` | ✅ plan → PR (state-aware) | ✅ iterates the head branch | ℹ️ refused, sweep picks the thread up | ✅ iterates the head branch |
| `/build --split` | ✅ orchestrates sub-issues | ℹ️ refused | ℹ️ refused | ℹ️ refused |
| `/learn` | ✅ sweeps body + discussion | ✅ sweeps the PR | ✅ sweeps the PR | ✅ sweeps the PR |
| `/learn <statement>` | ✅ dictated, any surface | ✅ dictated | ✅ dictated | ✅ dictated |
| `/learn --scan` | ✅ surveys the repo | ✅ surveys | ✅ surveys | ✅ surveys |
| `/learn --promote <slug>` | ✅ promotes to the org tier | ✅ promotes | ✅ promotes | ✅ promotes |

A **review summary** is the top-level text of a submitted review
(`pull_request_review`), as opposed to its line-anchored threads. It behaves
as a PR-conversation surface with one delivery difference: reviews accept
neither reactions nor in-place edits, so there is no 👀 ack and the ⏳
status + results land in one bot-owned **review panel** comment quoting the
review, posted when the run starts and edited in place thereafter.

**A submitted review dispatches as one unit** (ai-flow#73). Submitting a
review fires one `pull_request_review_comment` event per comment all at
once, and the per-PR dispatch serialization (one running + one pending run)
would silently evict all but ~two commands from the burst. So per-comment
events never dispatch: the single `pull_request_review` (submitted) event —
which GitHub fires for every comment shape, batch submission, single
comment, and thread reply alike — enumerates the review's own comments and
runs every command in them sequentially inside its one job. Each command
comment keeps its own 👀/results panel exactly as if it had dispatched
alone. A review is single-author by construction, so the authorization gate
on the submitter covers every comment it enumerates; a comment by any other
author is dropped fail-closed.

> ⚠️ **A merge-conflicted PR swallows review-surface commands.** GitHub runs
> `pull_request_review` and `pull_request_review_comment` workflows against
> the PR's merge ref (`refs/pull/N/merge`); while the PR is conflicted that
> ref cannot be created and GitHub creates **no workflow run at all** — no
> ack, no skipped run, no trace. Commands submitted with a review (the
> summary and every line-anchored thread in it) silently vanish. The PR
> conversation is unaffected — `issue_comment` never uses the merge ref —
> so on a conflicted PR either resolve the conflict first or post the
> command as a top-level conversation comment.

## /ask

Read-only Q&A against the document plus the repo checkout.

- **Standalone** `/ask` gets a **reply comment** (threaded when posted in a
  review thread — the one exception to the noise protocol, since a question
  and answer is a legitimate two-comment conversation).
- **In a batch** (a comment mixing several quote+`/ask`/`/edit` pairs) the
  answer lands **in place**, interleaved under its quote+command.
- A quote scopes the question; in a review thread the line anchor
  (path + diff hunk) is carried as scope automatically.

## /edit

Edits the document as a file: one agent pass owns the whole document's
consistency, then one guarded PATCH lands it. Quotes are focus anchors, not
edit boundaries — implications land wherever the document needs them. Each
segment's ✅ one-line summary interleaves under its quote+command; one
combined collapsed Word diff + Source diff appends at the bottom.

Batches are limited to `/ask` and `/edit`; `/split` and `/build` are
lifecycle operations that must be a comment's only command:

> /split must be a comment's only command — batches are limited to /ask and /edit.

If the body moved while the batch ran, nothing is written:

> the document changed while the batch was running — no edits were applied; retry

## /split

Plan/apply over sub-issues, like Terraform: the LLM participates only in
the propose phase; the execute phase is a deterministic parse of the frozen
artifact.

| Invocation | What runs |
|---|---|
| `/split --dry` | One agent pass proposes the full subtask set from the plan's implementation table and its Rollout section, then a guarded PATCH stages it as a fenced-yaml `## Subtasks` section in the plan body — human-editable escrow. Nothing is created. The panel lists each entry with its 0-based index (the `depends_on` key), its edges (`→ after [0], [2]`), and for an `existing:` ref what `--apply` will do: `will adopt … (parentless)` — a reparent — `will link … (owned by owner/repo#n)`, `kept … (already a sub-issue of this plan)`, or `will adopt? … (parent unreadable)` when the App cannot see the child's repo. An act the Rollout names that the pass did not stage is listed under *Named in Rollout, not staged*. |
| `/split --apply` | **No agent call.** Parses the `## Subtasks` section as it exists at apply time and reconciles sub-issues against it: creates, adopts, keeps, closes stale; records each `depends_on` as a native *blocked by* edge; assigns each `manual:` entry to the plan's champion; then deletes the section. Human edits between the phases are honored as intent. Re-running is idempotent. The panel lists each sub-issue by disposition and ends with `edges: N recorded, M already present, K refused` — a warning when the spec declares dependencies and none landed. |
| `/split` (bare) | Both phases in one run. |
| `/split <instruction>` | The instruction feeds the propose phase (with `--dry` or bare). |

### Per-subtask repo routing

Every proposal entry carries a `repo:` — the repository its work lands in.
The agent sees the full repo menu of the plan's owner (a `Target repos:`
line in the plan body narrows it — declared scope), each annotated with
whether the ai-flow App is installed there. The agent is never blindfolded
into a subset; deterministic Ruby enforces reality at apply time:

- App installed on the target → the sub-issue is created there (native
  cross-repo sub-issue of the plan).
- App **not** installed → the sub-issue is created on the parent's repo
  instead, with an `Intended repo: <owner/repo>` line in its body, and the
  result panel warns: install the App there and re-run `/split` to move it.
  Never a silent reroute.

Dependencies are GitHub's native issue dependencies: at apply, each
`depends_on` becomes a *blocked by* edge on the dependent sub-issue
(rendered on the issue, searchable with `is:blocked`). An edge GitHub
refuses — the blocking issue is not readable by the App, or lives under
another owner — is a panel warning: the dependent exists, `/build --split`
just will not wait on that blocker. The panel ends with the tally,
`edges: N recorded, M already present, K refused`. When the spec declares
at least one `depends_on` and nothing was recorded or already present, that
last line is a warning instead: `/build --split` orders waves from these
edges, so a plan without them would dispatch every sub-issue in one wave.

### Acts the Rollout names

The propose pass reads the Tech design's Rollout section as well as the
implementation table. An act the Rollout names that no table row covers —
a release gate, an "every host upgraded" check, a repository setting, an
adopter's switch that ships as a release — is staged like any other
subtask: `manual: true` when a human does it, its `depends_on` inferred
from the Rollout's Order paragraph.

An act the pass cannot stage — another plan's step, one too vague to title
— is listed on the panel with the agent's one-line reason, so the gap is
visible before `--apply`:

> ⚠️ Named in Rollout, not staged — add each to the `## Subtasks` section before `/split --apply`, or leave it out knowingly:
> - plans#67's grants — another plan's step; the cleanup's wait on it is not recorded

Bare `/split` carries the same list on its apply panel; the section is
gone by then, so the remedy reads *file each by hand as a sub-issue of
this plan*. `--apply` alone has no proposal and lists nothing.

### The `## Subtasks` section (v1)

~~~markdown
## Subtasks
<!-- ai-flow:subtasks v1 — edit freely, then comment `/split --apply` -->

```yaml
- title: "Hosted authorize job gating dispatch"
  repo: d3mlabs/ai-flow

- title: "Restrict Default runner group"
  repo: d3mlabs/plans
  depends_on: [0]
  existing: d3mlabs/plans#9
  # possible match: d3mlabs/plans#12 "Runner group hardening"
```
~~~

- Entries are **title-only** — the parent plan is the spec, and sub-issues
  are thin tracking shards of it, so titles must be self-explanatory about
  their scope. A title is at most 256 characters: `/build` opens the
  sub-issue's PR under it, and GitHub refuses longer PR titles — both
  `--dry` and `--apply` refuse a longer one. On `--dry` the agent's
  proposal gets one repair round first: the refusal goes back to the agent
  with the request for a full corrected list, and only a second refusal
  fails the pass. A hand-edited spec on `--apply` is the human's to fix.
  There is no per-subtask body in the interface; keys outside it are
  ignored. Bespoke context belongs on the created sub-issue, added after
  apply.
- `title` is the reconciliation key — editing a title means "different
  subtask" (the old one closes as stale, a new one is created). Because
  matching sub-issues are kept untouched, context added directly to a
  sub-issue survives later reconciliations.
- `depends_on` holds 0-based entry indices within the section; recorded as
  *blocked by* edges only at apply time, once numbers exist.
- `existing: owner/repo#n` marks a subtask already tracked by an open
  issue — set by the agent, the human, or promoted from a
  `# possible match:` comment (Ruby-added suggestions from a per-title
  search; resolve or delete them, they are never decisions).
- `manual: true` marks a human step the plan still depends on — a
  repository ruleset or setting, a permission grant, an App install, a
  secret. It is a real subtask (dependents wait on it) that no agent is
  dispatched at. At apply it is **assigned to the plan's champion** (the
  `Champion:` line under `## Team`): the assignee is what records that a
  step is a human's — it is the one thing the sub-issues panel renders per
  row, and `/build --split` holds any sub-issue a human holds until they
  close it. Agent steps stay unassigned. An entry whose issue already has
  an assignee is left to them. The agent sets `manual:` when the plan
  describes the step as a human action, in the implementation table or in
  the Rollout; the human can add or drop it in the staged yaml. `--dry` labels such entries
  `— manual (a human step; /build --split will not dispatch it)`; the
  apply panel says `— manual, assigned to @champion`.
- The HTML comment carries the format version.

Created sub-issues get a thin templated body: a `Part of owner/repo#n.`
line (human-facing decoration — `/build` trusts the native parent
relationship, not prose), plus the `Intended repo:` line for a fallback.

At apply, an `existing:` entry is never created: a **parentless** issue is
*adopted* as a native sub-issue of the plan; one already owned by another
parent is *referenced* — it is not reparented, gets no assignee and no
edge of its own, and gates its dependents only through their *blocked by*
edges (GitHub allows one parent per issue).

**Canonicity transfers at apply.** Before apply, the yaml spec is
canonical. At apply, the spec becomes three GitHub facts — the native
sub-issue relationship, the *blocked by* edge, the assignee of a manual
step — and the section is **deleted**. Nothing in the plan body records
the decomposition after that, so nothing in it can go stale when a
sub-issue is added, closed or re-assigned by hand: the sub-issues panel is
the record, and `dev plan pull` renders it into the local file. The apply
panel is the one place the dispositions (created / adopted / referenced /
kept / closed) are written out. Re-splitting later means a fresh `--dry`.

### /split refusals, verbatim

> /split takes --dry or --apply, not both.

> no staged `## Subtasks` spec found — run `/split --dry` first.

> the `## Subtasks` spec is not valid yaml (…) — fix it or re-run `/split --dry`.

> "Ruleset" is a manual step, and a manual step is assigned to the plan's champion — this plan names none. Add a `Champion:` line under `## Team` and re-run `/split --apply`.

> owner/repo#12 ("Ruleset") is a manual step and @champion cannot be assigned to it (…) — grant @champion access to owner/repo and re-run `/split --apply`; until then /build --split would treat it as an agent's step

(The last one fails after the sub-issue exists: a re-run keeps it by title
and assigns it once the grant is in place.)

(A malformed hand-edit fails `--apply` loudly by design — the desired
failure mode for an executable artifact.)

> a subtask title is N characters; a PR title may be at most 256 — shorten it (the plan is the spec, the title only names the scope): …

(On `--dry`, this is what the agent sees in its repair round; it reaches
the comment only when the agent overruns twice.)

> the plan body changed while /split was running — nothing was written; retry

## /build

### On an issue — state-aware, never state-driven

`/build` never implicitly runs `/split --apply`; the simple-plan path stays
first-class (one issue, one `/build`, one PR, no split required). But it
reads the split state and reacts:

| Plan state | /build's reaction |
|---|---|
| No sub-issues, no `## Subtasks` spec | Proceed: agent in isolated checkouts on branch `ai/<n>-<slug>` (one per `Target repos:` entry; no line means the issue's own repo), push, open a PR per changed target. The primary (first) target's PR carries `Closes owner/repo#n`; sibling PRs say `Part of` and every body cross-links the coordinated set. All carry the `ai-flow:build` marker. |
| Unapplied `## Subtasks` spec staged | **Refuse** — an unapplied proposal makes the plan-of-record ambiguous; building past it would silently discard the human's own staging. |
| Open sub-issues exist | **Proceed**, with the result panel noting them — `--split` is a scoping choice (blast radius, reviewability), never an obligation. |
| A PR is open on `ai/<n>-<slug>` | **Refuse** — the PR is the place to iterate (comment `/build` on it); close it to rebuild from scratch. Nothing runs, nothing is pushed. A merged or closed PR on the branch does not count: the branch is rebuilt and a new PR opens. |
| The issue has an assignee | **Refuse** — a human holds it, so the step is theirs: the champion `/split --apply` assigned to a `manual:` entry, or anyone who took the issue. Nothing runs. Close it when done, or unassign it to let the agent build it. Under `/build --split` the node is ✋ and its dependents ⛔. |

The branch is checked again before the push, so a PR that opened on it
while the agent ran is not overwritten either: the run fails naming the
PR, and no push happens.

The asymmetry is principled: an unapplied spec is the human's own staging
left in limbo (refuse); applied sub-issues are a committed valid state
(inform and proceed).

**On a sub-issue**, the prompt reconstructs the subtask's scope from the
plan: the parent's body rides along as `<<<PARENT PLAN>>>` (located via the
native parent relationship, so it works for adopted issues too) and the
sibling subtask titles are listed as explicitly out of scope — the
sub-issue's own thin body never has to duplicate the plan.

The refusal, verbatim:

> ℹ️ **/build** — this plan has a staged /split proposal. `/split --apply` it or delete the `## Subtasks` section, then re-run /build.

The open-sub-issues note, verbatim:

> ℹ️ This plan has N open sub-issue(s) (owner/repo#n, …) — this /build covered the whole plan; close or /build them individually if they were meant to scope the work.

The open-PR refusal, verbatim:

> ⏹ **/build** — https://github.com/owner/repo/pull/n is open for this issue — comment on the PR to iterate it, or close it to rebuild.

The held-issue refusal, verbatim:

> ✋ **/build** — @login holds this issue: a human's step, not the agent's. Nothing ran — close it when done, or unassign it to let the agent build it.

### On a PR (top-level conversation comment) — iterate

Iterates on the head branch. Bare `/build` sweeps the outstanding
feedback — unresolved review threads plus conversation comments newer than
the last ai-flow commit — and addresses it; `/build <instruction>` executes
the instruction with the sweep as context (CI is fair game: the agent can
inspect failing checks with `gh`). Commits, pushes, and replies in each
swept review thread with its disposition + the commit link. Resolving
threads stays with the human.

With nothing outstanding and no instruction:

> ℹ️ **/build** — nothing to address: no instruction, no unresolved review threads, and no new discussion since the last ai-flow commit.

A PR GitHub reports as not mergeable is rebased onto its base,
dispatcher-side, as the App (ai-flow#148), after the checkout is
provisioned (`dev deps install` reads the branch as pushed, never a tree
with conflict markers in it — in dev's own repo that tree *is* dev). A
rebase that applies cleanly runs straight through; one that stops leaves
its conflict markers in the working tree, the agent is told which files
carry them and that the tooling owns the rebase (resolve in place, never
merge the base in, no `--continue`), and the tooling continues the rebase
after the pass. The push is then `--force-with-lease` — the head moved —
against the `origin/<branch>` the run fetched, so a push that landed on
the PR meanwhile is refused rather than overwritten.

A branch holding several commits above its fork point is squashed to one
before the rebase starts. The squashed commit keeps the first commit's
message and the co-author trailer of every requester the folded commits
credited. One commit stops at most once, so the agent sees every conflict
the branch has with the base in its one pass; a branch's iteration
commits re-edit the same regions, and a rebase replaying them would stop
on each in turn. The PR thread and its result panels remain the record of
the iterations.

The fork point — the commit everything above is the branch's own — is
the sha the PR's marker records, `<!-- ai-flow:build #n base:<sha> -->`,
when it records one; otherwise the branch's merge-base with the base. A
stacked build (`Depends on:` an open PR) records the dependency head it
was cut from (the merge of them, for a fan-in), because the stacked branch
holds the dependency's commits by sha and the dependency rewrites itself
on its own `/build` rebase: the old commits are then on no branch, the
merge-base falls below them, and a squash and rebase from there would fold
the dependency into the stacked branch and replay it against the base's
copy. A build cut from a branch of the repo records no sha — nothing below
its commits changes, so the merge-base is its fork point. Once a rebase is
pushed, a marker recording a sha is rewritten with the base head the
branch now sits on, so the next rebase forks from there. A recorded sha
the branch no longer holds (the branch was rewritten outside `/build`)
falls back to the merge-base with a warning on the panel, and the marker
is rewritten the same way. Whichever of the two it is, the fork point is
then lifted over the leading commits above it whose patch the base
already holds (`git cherry`): a PR opened by another tool carries no
marker, and when its dependency was rebased before its merge the base
holds the dependency's patches under new shas while the branch holds them
under the old — the squash and the rebase start above them, so the
squashed commit's message is the branch's own.

Markers the agent left, or a `--continue` git refuses on the resolved
tree, abort the rebase, undo the squash, and fail the run naming the files
or quoting git; the branch is as it was, its marker untouched. The panel's
headline carries the rebase, and the squash when there was one:

> ✅ **/build** — rebased onto `main` — 1 conflict resolved (docs/DECISIONS.md); head is abc1234.

> ✅ **/build** — squashed 3 iteration commits, rebased onto `main` — 1 conflict resolved (docs/DECISIONS.md); head is abc1234.

A bare `/build` on a conflicting PR with nothing else outstanding pushes a
clean rebase without launching an agent.

### In a review thread — refused

`/build` is PR-scoped (the sweep), so firing it from one thread would look
thread-scoped and act PR-scoped:

> ℹ️ **/build** — /build runs from the PR conversation, not a review thread. Leave the feedback as a plain comment here and post /build as a top-level comment — the sweep picks this thread up.

The refused comment is not lost: the next top-level sweep reads its
instruction (`/build should be a strong type` → "should be a strong type")
as the thread's feedback, alongside any plain replies. The same holds for
any command-led thread the bot never answered (a dropped `/ask`): it is
outstanding feedback until the bot's reply is the thread's last word. A
human replying after the bot reopens it, like any unresolved thread.

## /build --split

Orchestrates `/build` across the plan's open sub-issues: topological waves
over their native *blocked by* edges, a final integration sub-issue ensured
(created if the split didn't, blocked by every other), and a live
checklist edited in place — one comment for the whole orchestration. It
reads three GitHub facts and no prose: the sub-issue relationship, the
*blocked by* edge, and the assignee.

### The checklist

One flat list, every open sub-issue in dependency order, one row each:

```markdown
> ⚠️ **/build --split** — 6 sub-issues · built 2 · needs you 2 ([d3mlabs/dev#1037](…), [d3mlabs/dev#1041](…)) · blocked 2
>
> - 🛠️ – d3mlabs/dev#1034 – ⚙️ [comment](…), [workflow run](…)
>   - d3mlabs/dev#1046
> - ➖ – d3mlabs/dev#1035 – ⚙️ [comment](…), [workflow run](…)
>   - No changes needed
> - ❌ – d3mlabs/dev#1037 – ⚙️ [comment](…), [workflow run](…)
> - ✋ – d3mlabs/dev#1041
>   - @jane's step; close it when done
>   - Blocked by:
>     - d3mlabs/dev#1034
> - ⛔ – d3mlabs/dev#1043
>   - Blocked by:
>     - d3mlabs/dev#1041
> - ⛔ – d3mlabs/plans#101
>   - Blocked by:
>     - d3mlabs/dev#1037
>     - d3mlabs/dev#1041
```

A row opens with a glyph for what this run did with the node, then the
sub-issue as a bare reference. GitHub renders a bare `owner/repo#n` as the
issue's title with its open/closed icon, so the row carries the issue's
live state without repeating its title. The same goes for each PR and
each blocker nested under the row: one per line, each with its own icon.
Everything else is an explicit link or a sentence.

| Glyph | State | Who moves it |
|---|---|---|
| 🛠️ | the child opened a PR (one nested line per PR) | its reviewer |
| ➖ | the child ran and changed nothing | you: verify, then close or re-scope the sub-issue |
| ⏳ | the child is running | the run |
| 🕒 | queued; posted once the siblings it waits on have built | the run |
| ✋ | a human's step (the sub-issue has an assignee); its open blockers listed | the assignee: close it when done |
| ⚠️ | a fallback placeholder: the App is not installed where the work lands | install the App there and re-run `/split` |
| 🔒 | the child found the repo's workspace held by another process | find the holder on the runner box (the comment names the lockfile), then re-run |
| ❌ | the child failed | read the comment |
| ⛔ | downstream of one of the four above, or of an open issue outside the plan | follow `Blocked by:`, then re-run |

Rows a child was posted for (🛠️ ➖ ⏳ 🔒 ❌) carry `⚙️ [comment]` to the
child's command comment and, once the child's dispatcher has posted its
⏳ panel, `[workflow run]` to its Actions run.

The headline counts the rows by bucket and names every node that needs a
human: *built* is 🛠️ and ➖; *processing* is ⏳ and 🕒; *needs you* is
✋ ⚠️ 🔒 ❌; *blocked* is ⛔. Zero counts are omitted. The headline is 🔄
while anything is processing, ⚠️ when the run ended with a *needs you* or
*blocked* count, and ✅ when everything built.

A ⛔ row lists every blocker at once — a dependency blocked before the
run and a sibling that failed during it both appear — and `Blocked by:`
points at the nearest blocker, not the root: follow the chain. A closed
sub-issue is not in the open set and has no row; the parent's sub-issues
block and `dev plan pull` show the whole plan. The run page's step summary
carries the same text, without GitHub's reference rendering.

### Fan-out: one `/build` run per sub-issue

A wave's members are independent of each other, so they build at once
(ai-flow#115). For each sub-issue in the ready wave the orchestrator posts
a child command on that sub-issue, as the ai-flow App:

```
/build --base=https://github.com/owner/repo/pull/12,https://github.com/owner/repo/pull/14 --for=jane
```

Each child is an ordinary `/build` run — dispatched by the same workflow,
in the sub-issue's own repo (cross-repo sub-issues reach their own repo's
runners — repo-scoped, or an org group that selects it), on whatever
`ai-build` slots that repo sees. The orchestrator pool's group is its own
(`ai-orchestrator`, open to every repo), never the agent slots' `ai-flow`
group, whose selection is each repo's build concurrency. The orchestrator job runs on the
`ai-orchestrator` pool and polls the children's comments: every issue-mode
`/build` panel ends in a hidden outcome trailer (`<!-- ai-flow:outcome
kind=… -->`: `pr_opened` with the PR urls, `already_open` with the PR
already on the branch (counted as built, so dependents stack on it),
`nothing_to_build`, `busy`, `failed`, `held` — the issue gained an
assignee after the run read it, so the node is a human's step ✋), and a
comment without one is a run still going. When every member has reported, the next wave is posted with
its `--base` computed from the children's actual PRs. The checklist has
one writer — this job — and is re-rendered after every wave posted and
every poll: a running child is ⏳, a failed one ❌ (its dependents turn ⛔
at once; the rest of the plan proceeds). The orchestrator's own run page
mirrors this: its job log narrates the run (one group per wave; each child
posted, its run found, its outcome) and its step summary is the latest
checklist.

Two valued flags exist for this, on `/build` itself:

| Flag | Meaning |
|---|---|
| `--base=<pr url>[,<pr url>…]` | The dependency PRs to stack on (see *Stacked PRs*), fully qualified; absent, the build forks from the default branch. |
| `--for=<login>` | The human whose run this is: PR "Requested by", assignee, commit credit. Honored only on a comment the App itself performed — on a human's comment the flag is inert. |

The workflow's Bot guard admits a comment performed via *this* App (its
id against the `AI_FLOW_APP_ID` secret) and no other bot's; only the
dispatcher holds the App key, so only an orchestrator can author a child.
Children are never `--split`, and panels edit comments in place, so the
fan-out cannot loop. Without the App (`allow_token_fallback`) there is no
identity to post children as, and `/build --split` refuses:

> /build --split fans out as /build comments posted by the ai-flow App, and this run has no App (allow_token_fallback) — register the App to use it.

Concurrency is the runner layer's: the whole wave is posted and GitHub
queues what no visible slot can take; every build slot goes to children.
The orchestrator is the one command that is not agent work — API calls and
sleep for the plan's critical path — so the authorize scan routes it to
**`ai-orchestrator`** instead of `ai-build`: a label for an always-on thin
host with many cheap slots (`dev runner register --role
d3mlabs/ai-flow:orchestrator --slots N` from any directory; nothing of
the agent identity), never an
agent slot (one child of parallelism lost, dies with the laptop) nor the
hosted lane (bills build-shaped time). Its job timeout is six hours where
an agent run's is two; a plan that cannot finish inside it leaves the
checklist showing which children were still running — they land their
own PRs regardless — and a human's `/build --split` on the parent is the
resume. A `--split` with no `ai-orchestrator` runner online queues
silently (GitHub shows the requested labels and *Waiting for a runner*,
then cancels at 24 h); see the README's adoption step 3 for the check.

A created integration sub-issue declares its `Target repos:` — the
parent's own line when the plan declares one, else the sub-issues'
distinct repos when they differ from the parent's. Its build therefore
checks out the code the siblings actually landed in (a plans-repo
integration issue gets a real code-repo workspace, not a code-less
planning checkout), stacked on every sibling head.

Nodes the orchestrator does not drive keep their row, with the reason,
and their dependents are ⛔ until those issues close. No silent skips. Two
kinds:

- **Intended-repo fallbacks** (⚠️): sub-issues whose body carries
  `Intended repo:` (created on the parent's repo because the App wasn't
  installed where the work must land).
- **Human-held steps** (✋): a sub-issue with an assignee — the champion
  `/split` put there for a `manual:` entry, or a human who assigned
  themself a shard (which makes it theirs; the orchestrator never
  dispatches an agent onto a shard someone is working). A human's by
  design, not a failure. The row lists the step's own open blockers, so
  the human sees when it is ready. The run leaves the sub-issue open; once
  the human closes it, it drops out of the open set and the next
  `/build --split` builds its dependents.

An adopted issue is this plan's — reparented at apply — and is built like
a created sub-issue. An issue another plan owns is never a sub-issue here;
it appears only as a blocker, read off the edge: open, it blocks its
dependents; closed, it is satisfied.

### Stacked PRs

Dependent sub-issues build as **stacked PRs**: a sub-issue's branch is cut
from its dependencies' PR heads (not the default branch), and its PR opens
against that head. Each PR is therefore authored against the state its
dependencies actually produced, its diff shows only its own delta for its
whole life, and the integration sub-issue — which depends on every sibling
— builds on their combined state by construction.

Mechanics, per target repo of the dependent:

- **One dependency PR in the repo**: the checkout starts from that PR's
  head; the new PR opens against it.
- **Several (fan-in)**: the checkout starts from the first head and merges
  the rest (dependency order), so the pass sees the combined state; the PR
  opens against the last head. Until the earlier siblings merge, such a
  PR's diff transiently shows their commits too — bounded to actual fan-in
  nodes, in practice mostly the integration sub-issue, which merges last
  anyway.
- **None** — the dependency produced no changes, is a satisfied external,
  or lives in another repo (a branch cannot be based across repos): the
  checkout forks from the default branch, as before.
- **A dependency PR that has merged** — before the build was dispatched or
  while it ran — has no head branch left to stack on or open against. The
  build re-reads every base at dispatch and again when it opens its PR:
  a merged dependency is skipped for stacking (its work is on its base
  branch already) and the PR opens against that base branch.

A stacked PR's marker records the commit its branch was cut from (`<!--
ai-flow:build #n base:<sha> -->`). The stacked branch holds the
dependency's commits by sha, and the dependency's own `/build` rebase
rewrites them; the recorded sha is what lets the stacked PR's later
rebases replay only its own commits (see *On a PR — iterate* under
`/build`).

Merging is meant to follow the dependency order, and GitHub makes that
mechanical: when a base branch is deleted on merge, GitHub retargets the
PRs stacked on it to the default branch. Enable **delete branch on merge**
(or delete merged `ai/*` branches promptly) so stacked PRs never sit on a
stale base.

Refusals, verbatim:

> /build --split runs on plan issues, not pull requests.

> no open sub-issues — run /split first

> dependency cycle among sub-issues: …

## /learn

Captures a **learning** — a lesson distilled from feedback, stored as an
index line in `.cursor/rules/learnings-index.mdc` (always-on awareness) plus
a detail skill under `.cursor/skills/learnings/<slug>/` (loaded on demand).
Learnings always land as a **proposal PR** the human merges — the curation gate
that keeps the always-on tier trustworthy. `/learn` is the GitHub-comment
twin of dev's `capture-learning` skill: same distillation rubric, same
output shape, one pipeline behind both.

What qualifies (the rubric the agent applies): only lessons that generalize
beyond the immediate diff or discussion — coding practices that will recur,
architecture constraints, process rules. Diff-local fixes (typos, renames,
one-off bugs) are not learnings. Before writing, the agent dedups against
the existing index and the org tier and revises rather than duplicating; if
nothing generalizes it drafts nothing and says so (a common, valid outcome).

### `/learn <statement>` — dictated

You already distilled the lesson; the agent only formats it into the
two-tier shape, dedups, and applies the scope rubric. Works from any
surface. Its source is the single comment, so each dictation opens its own
proposal PR (branch `ai/learn-c<comment-id>`):

> ✅ **/learn** — drafted 1 learning in a proposal PR: https://github.com/owner/repo/pull/N
> - `design/factory-over-class-methods`

### `/learn` — bare sweep

Distills the surface's feedback: on a PR, its description, unresolved review
threads, and conversation (the diff is in the checkout, so the agent reads
what the feedback is *about*); on an issue, the body and comment discussion.
Re-running on the same surface **refines that surface's open draft** (branch
`ai/learn-pr-<n>` / `ai/learn-issue-<n>`) instead of duplicating — the push
updates the existing proposal PR:

> ✅ **/learn** — refined 2 learnings in a proposal PR: https://github.com/owner/repo/pull/N

With nothing that generalizes:

> ℹ️ **/learn** — no learning: nothing here generalized beyond the immediate change.

### `/learn --scan [context…]` — survey

The input is the codebase and its docs instead of review threads: the pass
seeds and refreshes the **architecture section** (digest skills under
`.cursor/skills/architecture/<topic>/`) and distills recurring coding and
process practices already visible in code. Everything after the flag is
steering the agent judges — focus areas, exclusions, repos to read for
context (`/learn --scan focus on error handling, ignore the legacy
adapters`). The pass writes into the current repo only; when the steering
names other repositories, the agent reads them via `gh` for context and
dedup and notes in its summary which deserve their own scan (run `--scan`
there, or survey a checked-out constellation from the IDE via the
capture-learning skill). One repo-scoped branch (`ai/learn-scan`), so
repeated scans refine the open draft — dedup makes unchanged areas draft
nothing.

### `/learn --promote <slug>` — org-tier promotion

Curation, not capture: moves an existing learning to the org knowledge repo
(`knowledge_repo:` in `.github/ai-flow.yml`; without it the command refuses
with a pointer). `<slug>` is the learning's name — its skill folder; a
domain prefix (`ruby/typed-errors`) is accepted and dropped. Unknown slugs
refuse with a near-match listing. Two paired proposal PRs:

- **the org draft** (an agent pass in a knowledge-repo clone adapts the
  learning to org-general wording and dedups against the org corpus), and
- **the repo-local removal** (deterministic: the skill folder and index
  line drop), marked to merge only after the org PR lands and the knowledge
  sync has shipped it machine-wide.

> ✅ **/learn --promote** — `typed-errors` → d3mlabs/knowledge: opened an org draft https://github.com/d3mlabs/knowledge/pull/N
> 🧹 paired removal draft in owner/repo: https://github.com/owner/repo/pull/M — merge after the org PR lands and the knowledge sync ships it.

### Capture-initiated promotion (the `PROMOTE` contract)

Any capture pass — dictated, sweep, scan, or build-time — can judge a lesson
org-tier itself: it drafts the learning as ordinary files and declares it on
a final output line, `PROMOTE: <slug>` (comma-separated for several). The
tooling then routes each declared slug through the same paired machinery as
`--promote`: an org proposal PR on the knowledge repo, the local draft
pruned out of the repo PR, and — when the learning is already admitted
repo-local — the paired removal PR. The same path revises a contradicted
org entry: the pass drafts the correction under the entry's existing slug
and declares it. This widens who *initiates* promotion, not what promotion
is — every routed lesson is still a proposal PR behind the knowledge repo's
human gate. Without `knowledge_repo:` configured the lesson stays
repo-local and the panel says so. A routing that empties the repo proposal
(the pass's only lessons all moved org-ward) closes an existing draft PR —
pushed clean first — instead of leaving it hollow.

> 🌐 `http-retries` → org-tier proposal on d3mlabs/knowledge: https://github.com/d3mlabs/knowledge/pull/N

### Root-cause fixes over coping rules (the `FIX` contract)

The capture rubric gates every workaround-shaped lesson on a root-cause
question: if a code, test, or tooling change would remove the sharp edge
outright, the coping procedure is not the learning. The pass captures the
design rule the fix embodies (or nothing) and declares the fix on a final
output line, `FIX: <where it lives> — <the one-line change>` (one per
line). Every surface carrying the rubric — `/learn`, and `/build` with
capture on — relays each declared fix as the same `🔧` panel note, next to
the capture outcome, and that note is the declaration's only appearance:
the raw `FIX:` line is dropped from the summary the panel quotes. Nothing
is applied or filed automatically; the humans at the gate own the
follow-up.

> ℹ️ **/learn** — no learning drafted: the pass proposed a root-cause fix instead.
> 🔧 proposed root-cause fix (for a human to file): dev — make the scrub guard spawn its own bundler activation

### Build-time capture (inside `/build`)

Every `/build` pass also carries the capture rubric (on by default; switch
off with `learn: { on_build: false }` in `.github/ai-flow.yml`): the build
agent writes learning files straight into the code worktree while its
context is hot, and the commit step splits them out of the code commit —
same mechanics as the workflows exclusion — landing them on the surface's
own learning branch as a **separate proposal PR**. The result panel gets one
🧠 line per outcome. Cross-repo builds (org-wide plans) skip capture. A
failed capture warns in the panel but never fails the code build.

### Reviews: /build vs /learn (no auto-learn)

There is deliberately no command-less trigger — every dispatch is a human
command, and the two commands split a review's outcomes cleanly: **/build
means "change this PR's code"** (its build-time capture absorbs whatever
learnings the feedback carried, in the same pass, for free), and **/learn
means "codify the lesson — don't touch this PR"** (general feedback worth
keeping that needs no code change). Both share the surface's learning
branch, so either order refines the same draft.

On a learning proposal PR itself (an `ai/learn-*` branch), `/build` runs
with capture off: the learning files are the PR's content, so the pass
edits them on the branch and nothing is split out to a second draft.

### Proposal tracking (the linked-update rule)

Every learning proposal PR carries a `learned-from: <repo>#<n>
(build-sweep|learn-sweep|scan|dictated|promote)` marker naming its source
and form, plus the branch convention `ai/learn-<source>`. For promotions
the marker names the lesson's own origin — parsed from the skill's
`learned-from:` line, owner-qualified — not the surface the promotion was
requested on, so origin-firing replays the situation that produced the
lesson; the request surface only serves as the fallback when the skill's
line carries no issue/PR ref. Capture-form
commands re-running on the same source surface **refine that surface's open
drafts** (a refining push, or closing a dissolved draft) instead of opening
duplicates:

| Re-run | Effect on open drafts |
|---|---|
| `/build` on a PR with a `learned-from: <this PR>` draft | its sweep refines it — or closes it when the pass dissolved the generalization |
| `/learn` (bare) re-run on a PR or issue | refines that surface's draft (`ai/learn-pr-<n>` / `ai/learn-issue-<n>`) |
| `/learn --scan` repeated on the same repo | refines the open scan draft (`ai/learn-scan`) |
| `/learn <statement>` | new draft each time — its source is the single comment |

Non-capture commands never touch learning drafts. Once the source surface
goes quiet, the proposal PR is itself an ordinary ai-flow surface — `/build`
iterates the wording, review threads sweep it, `/ask` challenges a
generalization — so nothing is orphaned.

### Proposal verification (the origin-firing check)

Learning repos can verify proposals with the **origin-firing check**
(`.github/workflows/origin-firing.yml`, reusable — copy
`templates/proposal-checks.yml` into the repo): on every PR, a single agent
pass gets the PR's own learnings index plus the origin thread (recovered from
the `learned-from:` marker) replayed as a fresh task, and must declare which
learnings it would consult. The status fails when a changed learning is not
in that set — a cue that does not fire on the very situation that produced it
needs rewording before the human gate spends attention on it. Verification
informs admission, never performs it: the proposal stays open. Structure-only
diffs and PRs without a marker (migrations, manual edits) skip green. Cue
firing is stochastic, so a marginal cue can flake; re-run the job for a
second opinion. Rationale and the follow-up statistical form:
`docs/paper.md` §6.2 and §15.

## Cross-cutting behavior

- **Permission gate**: only users with effective write access run commands
  (payload `author_association` first, collaborator-permission API as the
  authoritative fallback; a failed lookup denies).
- **Noise protocol**: acting commands never reply — results append into the
  command comment (👀 reaction while running, a ⏳ "follow the run" status
  line during execution, a permanent ⚙️ workflow-run footer with the
  results). Both the ⏳ line (as a pre-launch prediction) and the footer
  name the model the agent runs on — one model per job, since a batch is a
  single agent pass (run under the /edit policy when any edit is present).
  When the workflow's `dev runner status --check` found the host drifted,
  one 🩺 line above the footer names the runner and the remedy (`dev runner
  up` there); the ledger itself is in the job log. When a `/build` or
  `/learn` pass ran without its org invariants — `dev learnings invariants`
  failed on the runner — one ⚠️ line above the footer says so, naming the
  runner and the command's error; the pass itself still runs, under the
  repo's own rules alone. The read happens once per job, before a `/build`
  on a PR rebases, so a rebase stopped on conflict markers can never be
  what fails it. Standalone `/ask` is the one reply exception.
- **Failures land on the comment** as a ⚠️ panel and the Actions run goes
  red — never silent. A pass that may change the checkout (`/edit`,
  `/build`, `/learn`) whose agent turn ends without a single tool call is
  such a failure: the agent answered instead of working (a plan or quota
  refusal, an auth error told as prose), and the panel quotes what it
  said. Nothing is committed; a rebase that was waiting on the agent is
  aborted, leaving the branch as it was.
