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
acts on before launching anything (which evidence to assemble, which run
cost to expect): `/split --apply` picks a phase, `/learn --scan`/`--promote`
pick an input mode, `--model <id>` names the model a pass runs on.
Everything after the flags — the rest of the line, following lines, the
quoted block above — is **content the agent judges**: statements, targets,
steering. So `/learn --scan the backend and its clients, focus on error
handling` parses one flag (`--scan`) and hands the rest to the agent
verbatim. A valued flag is spelled either way, `--model=claude-4` or
`--model claude-4`.

The two commands that act on an **issue as a plan** — `/split`, and
`/build` on an issue — take no content at all: the issue's body is the
spec, and a correction to it is a body edit (`dev plan pull` / `dev plan
push`), never a comment. An instruction or a quote on either is refused
(the messages are under each command).

Two flags `/learn` deliberately does *not* get: no `--dry`, because every
capture form already **is** two-phase — the proposal PR is the staged
change and merge is the apply. And no routing flag, because where
learnings land (same repo, another repo, the org tier) is target scope —
rubric-judged content under this same principle, not a mode.

## Surfaces at a glance

| | Issue | PR conversation | PR review thread | PR review summary |
|---|---|---|---|---|
| `/ask` | ✅ answers on the plan | ✅ answers on the description | ✅ answers threaded, line anchor as scope | ✅ answers on the review panel |
| `/edit` | ✅ edits the plan body | ✅ edits the description | ✅ edits the description, anchor as focus | ✅ edits the description |
| `/split` | ✅ `dev plan split`: stage / `--apply` | — | — | — |
| `/build` | ✅ `dev plan build`: the plan's subtree, panel in place | ✅ iterates the head branch | ℹ️ refused, sweep picks the thread up | ✅ iterates the head branch |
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

`/split` on an issue runs `dev plan split <owner/repo#n>` in the job's
checkout, in one of its two phases, and renders what the plan's issue
says afterwards. The decomposition is dev's, and its stage is the plan's
own `## Subtasks` section: the agent proposes the nodes from the plan's
body and dev writes the proposal into the section, marked `staged`, one
line per node; `--apply` creates the staged nodes as sub-issues with
their `blocked_by` edges (a human's step labelled `manual` and assigned
to the champion) and rewrites the section, marked `applied`, as the map
of each node's slug to its issue. What a line of the section says, what
each node's body carries and how a re-run reconciles by slug are dev's
contract — `dev plan split --help` and the dev-plan skill.

| Invocation | What runs |
|---|---|
| `/split` (bare) | `dev plan split <ref>`: proposes and stages the proposal in the plan's `## Subtasks`; creates nothing. |
| `/split --apply` | `dev plan split <ref> --apply`: creates the staged nodes and rewrites the section as the map. |
| `/split --model <id>` | The proposal's model, passed as `dev plan split --model`. |

The result comment reads the section back off the issue once dev is
done — the job's checkout is thrown away, the issue is what the reader
has — and links the issue, never a checkout path. A bare `/split` says
how many nodes it staged and lists the section's lines, so the proposal
is read where it sits; review it there (a correction is a body edit,
`dev plan pull` / `dev plan push`), then `/split --apply`:

> ✅ **/split** — `dev plan split owner/repo#n` staged 3 nodes in [owner/repo#n](…)'s `## Subtasks` — review the section there, then `/split --apply`.
>
> - base: The base — repo owner/repo
> - …

`/split --apply` lists the map — every node of the plan by its slug and
its ref, the ones this apply created included:

> ✅ **/split** — `dev plan split owner/repo#n --apply` applied [owner/repo#n](…)'s `## Subtasks` — 3 nodes:
>
> - base: owner/repo#12 — The base
> - …

Under either, dev's transcript rides collapsed in a `<details>` block;
after an apply the **plan checks** (below) follow. A stage ends on no
checks: dev judged the staged plan by `graph --check` before writing the
section, and the issue as staged fails the check by design until it is
applied. A split that fails quotes the last lines of dev's output on the
⚠️ panel; the whole stream is in the job log. A split that ends well but
leaves the section in a state other than its phase's — absent, or
`staged` after an apply — is a failure too, naming both states.

**The hold.** A plan is `held` from its creation, so the nodes of its
first apply wait behind that hold until `/build` lifts it. A re-run on a
plan that has been built at least once has no such gate, so
`dev plan split --apply` puts `held` back on a plan it finds unheld
before creating the first node and says so in its transcript — a driver
ticking on that plan would otherwise dispatch a node the moment it
exists, before anyone has read its spec. `/build` on the plan lifts it
as it always did. The policy is dev's `plan.split_hold` setting
(`DEV_PLAN_SPLIT_HOLD`, the user file, the system file; `true` unset;
`false` leaves the plan as it stands), read on the runner — never a
checkout's `dev.yml`.

`/split` takes no content. The body is the spec the split reads, so an
instruction or a quote on the command is refused:

> /split takes no instruction — the plan's body is the spec the split reads. Edit the body (`dev plan pull` / `dev plan push`), then `/split` again.

`--dry` was the stage's spelling when the stage was a directory of the
checkout; the bare verb stages now, and the flag is refused naming the
two spellings that stand — no dev verb runs:

> /split --dry is gone: `/split` stages the proposal in the plan's `## Subtasks`, and `/split --apply` applies it.

### Plan checks

`/split --apply` and `/edit` on an issue end by running `dev plan graph
<ref> --check --json` — an apply or a body edit may have broken one of
the plan's contracts — and render its findings from that one JSON on two
surfaces: a **Plan checks (`dev plan graph --check`)** section at the
bottom of the result comment, and the same text in the run's job summary
(`GITHUB_STEP_SUMMARY`). Each failure is a ❌ line, each notice an ℹ️
line, the ref then dev's message, the refs as dev writes them
(`owner/repo#n`). A
clean graph renders no section. The checks are dev's — what they cover is
`dev plan graph --help` — and `/build` on a plan refuses on the same
failures (below). An `/edit` on a pull request description runs none:
there is no plan to check. A bare `/split` runs none either: a staged
plan fails the check by design.

## /build

### On an issue — the plan's subtree, built by dev

`/build` on an issue is `dev plan build <owner/repo#n>`. The issue may be
a plan, a sub-plan or a single node; dev derives the graph, dispatches
what is ready — one plan job per node, each on the node's own repo's
runners — and, on a plan, stays until the subtree is done. ai-flow is the
GitHub surface over that run: the panel on the command comment, edited in
place from dev's stream, and one notification when it ends. Nothing of
the build — which nodes are ready, what each job does, how a PR is cut
and stacked, what `manual` and `held` mean — is ai-flow's; the contract is
`dev plan build --help` and the dev-plan skill.

**The body is the spec, and issue comments are not context.** A node's
job reads the issue's body and nothing posted under it, so a correction
is a body edit (`dev plan pull` / `dev plan push`), never a comment, and
`/build` takes no content: an instruction or a quote on the command is
refused, verbatim —

> /build takes no instruction — the issue's body is the spec, and issue comments are not context. Edit the body (`dev plan pull` / `dev plan push`), then `/build` again.

**`/build` builds the subtree** — the issue and every node under it,
sub-plans included — and nothing above it: it is the bare verb, never
`--reach`. A blocker outside the subtree is waited on, not built; the
upstream closure is `dev plan build <ref> --reach` from a laptop, the
one place a build may cross plans. `/build --split` is accepted as an
alias of `/build` (the flag the orchestrator once took; a plan is built
as a plan whatever it is called), and `/build --model <id>` is passed as
`dev plan build --model`.

**A plan is held from creation until its first `/build`.** `dev plan
new` and `link` create a plan `held`, `dev plan split --apply` re-holds
one it finds unheld before adding nodes to it, and `dev plan build <n>`
lifts the `held` label as it starts — so `/build` on a plan is what
releases it, and `dev plan hold <n>` pauses it again. The panel renders a held node or
sub-plan as ⏸️, and a node blocked by one as `⛔ … held by owner/repo#n`.

**The checks gate the build.** The first read is `dev plan graph <ref>
--json --deep --check` — the snapshot and the checks in one call; a
failure refuses the build with the failures quoted, one per line, as dev
wrote them:

> `dev plan graph owner/repo#n --check` found 2 failures — the plan does not build until fixed:
>
> - owner/repo#12 …
> - owner/repo#14 …

Notices do not refuse; they render at the top of the panel under
*Notices from `dev plan graph --check`*.

### The panel

The first render is `dev plan graph <ref> --json --deep`: the whole
subtree, a sub-plan's descendants indented under their sub-plan's row
(from each node's `plan` field). Every event of `dev plan build --json`
is then applied to that snapshot and the panel re-rendered in place on
the command comment — an edit, never a new comment, so the panel pings
nobody. The renderer keeps nothing across events but its last render;
the same text is the run's job summary.

```markdown
> 🔄 **/build** — d3mlabs/plans#104 · 6 nodes · built 2 · processing 1 · needs you 1 (d3mlabs/ai-flow#256) · blocked 2
>
> - ✅ – d3mlabs/ai-flow#251 – [PR](…)
> - ⏳ – d3mlabs/ai-flow#255 – ⚙️ [workflow run](…)
> - ❌ – d3mlabs/ai-flow#256 – ⚙️ [workflow run](…)
> - ⛔ – d3mlabs/ai-flow#257
>   - blocked by d3mlabs/ai-flow#252 (d3mlabs/plans#105)
> - ⏸️ – d3mlabs/dev#1105
>   - held — `/build` lifts it
>   - ✅ – d3mlabs/dev#1106 – [PR](…)
>   - ⛔ – d3mlabs/dev#1107
>     - held by d3mlabs/dev#1105
```

A row is the node's glyph — dev's, carried on the snapshot and every
`state` event — then the node as a bare `owner/repo#n`, which GitHub
renders as the issue's title with its live open/closed icon, then its
links: `[PR](…)` once one is open, `⚙️ [workflow run](…)` once a job is.
Under the row, one line per thing the reader must know: each open
blocker — `blocked by owner/repo#n`, with the blocker's **plan in
parentheses when it lies outside this one**, so the reader knows which
plan to look at, or `held by owner/repo#n` when the blocker is held — a
held node's own `held — /build lifts it`, a manual node's `a human's
step; close it when done`, or the reason dev derived. Every ref the panel
writes is the full `owner/repo#n` dev derived; the renderer shortens
nothing (GitHub autolinks `owner/repo#n`; `repo#n` it does not).

The headline counts the nodes by what they ask of the reader: *built*
(done, a PR to review, or nothing to do), *processing* (ready, queued,
running), *needs you* (a failure, a human's step, a busy workspace, a
placeholder — each named, since each is an action), *blocked* (downstream
of one of those, of a held node, or of an open issue outside the plan).
Zero counts are omitted. The headline is 🔄 while anything is processing,
⚠️ when the run ended with a *needs you* or *blocked* count, ✅ when
everything built.

**The one notification.** On the stream's `tally` event the surface
posts one new comment under the panel, addressed to the requester —

> @jane build of d3mlabs/plans#104 finished: 11 built, 1 failed (d3mlabs/dev#1077)

— and that is the only comment a build adds. dev is not told where the
panel is; the panel is ai-flow's edit of the command comment.

**`/build` on a leaf** — a node with nothing under it — renders a
one-row panel, ⏳ with the node's run link, and the command job ends
when the driver exits after dispatch: dev does not stay for a single
node. The row is not edited afterwards; the node's terminal mark —
its PR, its close — completes it, and the job's own run page is where
its progress shows.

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

**Workflow files.** The App cannot push `.github/workflows/**`
([docs/attribution.md](attribution.md)), so a pass whose commit would
touch that directory leaves those files out and hands the diff to an
operator: the PR gets the `workflows-patch` label, and the panel carries
the patch in a block opening with `<!-- dev-plan:workflows-patch -->`
that `dev plan apply-workflows <pr>` reads, applies under the operator's
credential, and unlabels. The block rides outside the panel's blockquote
so the diff is byte-exact; a paste command beside it does the same by
hand. Both halves are written together: a labelled PR always carries a
block, and a block always has its label (a label write GitHub refuses is
said on the panel, next to the block, for the operator to add by hand).

A rebase rewrites the branch's commits, so a workflow change already on
the branch — a human's application of an earlier patch included — would
be the App's push too. The rebased commit is stripped of it, and the
panel re-proposes it in the same block, credited to where it came from:

> ⚠️ Rebased as the App — the ai-flow App has no `workflows` permission (by design; see d3mlabs/ai-flow docs/attribution.md): the branch carried workflow changes (from `c0ffee0` by `jane`) the App cannot carry across a rebase; they are left out and re-proposed below.

The patch is always the difference against the base head after the
rebase, never a diff of the branch before it.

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

- **Every agent pass is `dev agent run`.** `/build` on a PR, `/ask`,
  `/edit`, `/review`, `/learn` and `/split`'s drafting all shell out to
  `dev agent run <prompt> --cwd <checkout> --json [--model <id>]` and
  render its `session/update` stream; ai-flow launches no agent of its own
  and names no vendor. The model is `models.<command>` in
  `.github/ai-flow.yml` (else `models.default`, else the provider's
  default), passed as `--model`; `DEV_AGENT_MODEL` in the job's
  environment is dev's override. `AI_FLOW_MODEL` is deprecated in its
  favour: a run that finds it set emits one notice naming `DEV_AGENT_MODEL`
  and honours it for one release. The MCP allowlist is `agent: mcp:
  allow:` in the repo's `dev.yml`, read by dev; an `mcp.allow` (or
  `mcp.session`, `workspace`) key left in `.github/ai-flow.yml` is ignored
  with one notice naming the new key. ai-flow requires a dev that has the
  verb and refuses with the install line otherwise:

  > ai-flow runs every agent pass through `dev agent run`, which this runner's dev lacks (…) — install a dev release that has it: `brew install d3mlabs/d3mlabs/dev` (or `brew upgrade d3mlabs/d3mlabs/dev`)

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
