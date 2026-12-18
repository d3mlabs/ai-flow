# Architecture

How ai-flow is put together: the system's three halves, what happens between
a slash-command comment and its in-place result, and how the Ruby dispatcher
is structured. Command semantics per surface (flags, decision tables,
refusals) live in [commands.md](commands.md); the end-to-end plan story and
body conventions in [plan-lifecycle.md](plan-lifecycle.md); identity and
authorship in [attribution.md](attribution.md).

## System overview

Three zones. The dev's machine holds the transient working copy (Cursor
plans synced by `dev plan`); GitHub holds the canonical state (issues are
the plans) and operates all event plumbing; self-hosted runners do the
thinking (the headless Cursor agent) and the writing (as the ai-flow App).

```mermaid
flowchart LR
    subgraph localZone [Dev machine]
        planFile[".cursor/plans/*.plan.md<br/>(transient working copy)"]
        devPlan["dev plan<br/>new / link / pull / push / status"]
        hook["Cursor afterFileEdit hook<br/>(auto-push on agent edits)"]
    end

    subgraph githubZone [GitHub — canonical state + event plumbing]
        issue["Issue = canonical plan<br/>(sub-issues, blocked-by edges, assignees)"]
        comments["Comments<br/>/ask /edit /split /build"]
        pr["PRs (Closes owner/repo#n)"]
        actions["Actions: reusable workflow<br/>ai-commands.yml"]
        app["ai-flow GitHub App<br/>(identity; per-job token mint)"]
    end

    subgraph runnerZone [Self-hosted runners]
        dispatcher["ai-flow dispatch (exe/ai-flow + lib/ai_flow)<br/>(Ruby; the release the adopter declared,<br/>installed by the job's own dev up)"]
        agentCli["headless Cursor agent CLI<br/>(CURSOR_API_KEY)"]
    end

    planFile <--> devPlan
    hook --> devPlan
    devPlan <-->|"guarded body sync (gh api)"| issue
    comments -->|"issue_comment /<br/>pull_request_review_comment /<br/>pull_request_review"| actions
    actions -->|"routes by per-command labels<br/>(ai-ask / ai-edit / ai-split / ai-build)"| dispatcher
    app -->|"1h installation token"| actions
    dispatcher --> agentCli
    dispatcher -->|"writes as ai-flow[bot]"| issue
    dispatcher -->|writes| comments
    dispatcher -->|"/build opens"| pr
```

Division of labor, and why:

- **GitHub Actions is the dispatcher infrastructure** — webhook consumption,
  queueing, and routing are operated by GitHub and cost nothing on
  self-hosted runners. There is no always-on service anywhere in ai-flow.
- **Self-hosted runners are the execution layer** — normal agent billing,
  per-command model control (`.github/ai-flow.yml`), and warm dev
  environments for `/build`.
- **The GitHub App is identity only** — no hosted component. App tokens
  (unlike the default `GITHUB_TOKEN`) trigger downstream workflows, which is
  what gives /build PRs their CI runs. Installation tokens are hard-capped
  at 1 hour by GitHub — shorter than a long `/build` — so the dispatcher
  mints its own lazily (`TokenProvider`): every subprocess spawn checks
  token age and re-mints past 50 minutes, and the write phase (push,
  comments) re-mints unconditionally. Git auth is injected per invocation
  through the environment (`GIT_CONFIG_*`) rather than baked into the
  checkout's git config (`persist-credentials: false`), so no git call ever
  relies on a mint-time credential. The App private key enters the Dispatch
  step's env, is read once, and is scrubbed before any subprocess spawns —
  the agent only ever sees short-lived installation tokens. The agent's own
  token is further downscoped to read-only (the mint carries an explicit
  `permissions:` map with every grant at `read`): repositories stay
  installation-wide so discovery reads across a mostly-private org keep
  working, and the write surface is zero because every GitHub write is the
  dispatcher's — the arbitrary shell the agent runs under `--force` can
  never push, comment, or merge.

### Roles vs zones

The zones above are the *deployment* view: where things run. The README's
[four-role diagram](../README.md#one-system-four-roles) is the *logical*
view: what each part owns. The two cuts don't coincide, which is why both
exist:

- The **dev machine** zone hosts pieces of two roles: a surface (the Cursor
  session, both capture entry and retrieval endpoint) and the read path
  (`dev` materializing admitted learnings — rendered index rules, linked
  skills — onto the machine and its checkouts).
- The **GitHub** zone hosts the state (the repos are the memory — repo tier
  in each target repo, org tier in the knowledge repo), the gate (human
  merge on proposal PRs), and the write path's event plumbing.
- The **runner** zone executes the write path (this repo's dispatcher and
  command implementations) — but a runner is also an ordinary machine on the
  read path: `dev` provisions it and syncs org knowledge onto it, and the
  agent session it hosts is a surface like any IDE session.

The ownership rule the roles encode: every memory mutation is a proposal PR
(write path), only human merge admits (gate), and everything that lands
admitted state onto hardware belongs to `dev` (read path). When deciding
where new behavior lives, route by role, not by zone.

## Job lifecycle

From comment to in-place result:

```mermaid
sequenceDiagram
    participant Human
    participant GitHub
    participant Workflow as ai-commands.yml (runner)
    participant Dispatcher as ai-flow dispatch
    participant Agent as agent CLI

    Human->>GitHub: comment "/edit tighten this section"
    GitHub->>Workflow: issue_comment event (job-level if filter passed)
    Note over Workflow: ack job (GitHub-hosted, outside the<br/>concurrency group) reacts 👀 within<br/>seconds, before dispatch even starts
    Note over Workflow: authorize job (GitHub-hosted) checks the<br/>author's repo permission, fail closed —<br/>denials never reach a self-hosted runner
    Note over Workflow: runs-on picks the per-command label,<br/>heaviest command wins in a batch<br/>(or dev-login when per_actor_runners)
    Workflow->>GitHub: mint App installation token (required)
    Workflow->>Workflow: checkout target repo (persist-credentials off);<br/>dev up installs its lock, ai-flow among it
    Workflow->>Dispatcher: ai-flow dispatch (App id + key in env)
    Dispatcher->>Dispatcher: TokenProvider reads the key, scrubs it from env;<br/>every subprocess gets an age-checked fresh token
    Dispatcher->>Dispatcher: re-parse grammar + permission gate
    Dispatcher->>GitHub: react with eyes (deduped backstop of the ack job)
    Dispatcher->>GitHub: append "⏳ follow the run" status line<br/>+ predicted model to the comment
    Dispatcher->>Agent: prompt (workdir = checkout or worktree)
    Agent-->>Dispatcher: result text
    Dispatcher->>GitHub: guarded writes (body PATCH, push, PR, sub-issues)
    Dispatcher->>GitHub: edit the command comment with interleaved results + diff<br/>(replaces the ⏳ line; run link stays as a ⚙️ footer)
```

Three deliberate layers of filtering: the workflow-level `if` is a coarse
`contains()` check (plus a Bot-type guard, so the bot's own replies never
spawn runs) that keeps non-command comments from starting any job; the
hosted `authorize` job is the authoritative permission gate —
allow-listed associations pass, anything else hits the
collaborator-permission API and denies on any failure — run on free
hosted seconds so a denial never costs self-hosted time; and the Ruby
dispatcher re-checks the exact line-start grammar plus the same
permission gate as defense-in-depth, exiting quietly on prose mentions. A
`concurrency` group serializes jobs per issue/PR, because batches assume a
stable body snapshot.

The noise protocol shapes every write: acting commands never reply. The
dispatcher appends results into the command comment itself
(`ResultWriter`), so one comment carries both the ask and the outcome. The
single exception is a standalone `/ask`, which gets a reply comment —
a question and answer is a legitimate two-comment conversation.

## Public-repo posture

A public caller repo on self-hosted runners is the configuration GitHub
cautions against. The controls ai-flow ships for it — the hosted
`authorize` job, the Bot-type filter, the provenance filter — and the
settings an adopter makes — the fork-PR approval policy, the runner-group
workflow pin, CODEOWNERS on the pinned path — are stated with the gaps
they close in [security.md](security.md). The README's *Choosing your
runner setup* table says which setup applies to which owner and
visibility.

## Dispatcher module map

Everything under `lib/ai_flow/`. The runtime gem surface is exactly
`sorbet-runtime` (typed with Sorbet; the released tree ships its lock and
dev installs it self-contained, a checkout gets it from `dev up`). The two
injectable boundaries are `Executor`
(every subprocess: `gh`, `git`, `agent`) and the classes built on it — tests
fake exactly those and run everything else for real.

```mermaid
flowchart TD
    exe["exe/ai-flow"] --> cli["Cli<br/>(argv → subcommand;<br/>TokenProvider, Executor, GitHub, Agent wired once)"]
    cli --> entry["Cli::Dispatch<br/>(the job's event → N dispatches,<br/>the exit status)"]
    cli --> gate["Cli::Gate<br/>(origin-firing verdict + step summary)"]
    cli --> adopt["Cli::Adopt"]
    gate --> checks["ProposalChecks"]
    entry --> ctx["Context<br/>(normalized webhook payload:<br/>surface, number, commenter)"]
    entry --> reviewUnit["ReviewUnit<br/>(a submitted review → its comments)"]
    entry --> disp["Dispatcher<br/>(gate, ack, route)"]
    disp --> parser["CommentParser<br/>(line-start grammar, quote+command<br/>segments, batch validation)"]
    disp --> batchCmd["Commands::Batch<br/>(/ask + /edit)"]
    disp --> splitCmd["Commands::Split"]
    disp --> buildCmd["Commands::Build"]
    disp --> buildSplitCmd["Commands::BuildSplit<br/>(fans each wave out as child /build comments)"]

    splitCmd --> subtasksSection["SubtasksSection<br/>(## Subtasks staged spec<br/>parser + writer)"]
    buildCmd --> subtasksSection
    batchCmd --> planBody["PlanBody<br/>(body normalization, quote anchors)"]
    batchCmd --> richDiff["RichDiff<br/>(collapsed Word diff + Source diff,<br/>text-fragment backlink)"]
    batchCmd --> resultWriter["ResultWriter<br/>(per-segment panels interleave<br/>under their quotes; batch diff<br/>appends under a --- rule)"]
    splitCmd --> resultWriter
    buildCmd --> resultWriter
    buildSplitCmd --> resultWriter
    buildCmd --> commitIdentity["CommitIdentity<br/>(bot author, human co-author<br/>trailer — attribution.md)"]
    batchCmd --> provisioner["WorkspaceProvisioner<br/>(dev deps install — dev up under the<br/>container strategy — in any dev.yml<br/>checkout before the agent spawns)"]
    buildCmd --> provisioner
    resultWriter --> hostPosture["HostPosture<br/>(dev runner status --check verdict,<br/>one drift line in the reply)"]

    batchCmd --> agent["Agent#launch<br/>(the one seam invoking the CLI;<br/>swap the backend here)"]
    splitCmd --> agent
    buildCmd --> agent
    batchCmd --> gh["GitHub<br/>(REST + GraphQL via gh)"]
    splitCmd --> gh
    buildCmd --> gh
    buildSplitCmd --> gh
    agent --> exec["Executor<br/>(subprocess boundary;<br/>injects fresh auth per spawn)"]
    gh --> exec
    provisioner --> exec
    exec --> tokenProvider["TokenProvider<br/>(lazy App-token mint,<br/>50-min age check per call)"]
```

Routing rules (in `Dispatcher#route`): a comment whose segments are all
`/ask`//`/edit` runs as one `Batch` — the review work unit. `/split` and
`/build` are lifecycle operations and must be a comment's only command
(enforced by `CommentParser#validate!`); `/build --split` goes to the
orchestrator (and is refused on PRs). `/split`'s `--dry`/`--apply` flags
are resolved inside `Commands::Split`; the staged proposal lives in the
plan body as the `## Subtasks` section (`SubtasksSection` owns its
format — see [commands.md](commands.md)).

The command-surface consistency rule: `/ask` and `/edit` always operate on
the document — the issue body or the PR description (the issues API covers
both, so `Batch` has one flow). `/build` always operates on code: on an
issue it opens a PR; on a PR (top-level comments only) it iterates on the
head branch, sweeping unresolved review threads and fresh conversation
comments as its scope and replying in each swept thread with a disposition
and the commit link. A `/build` posted inside a review thread is refused
with a pointer to the conversation.

## The batch two-phase flow

Document editing is file-based, mirroring a Cursor chat message with
several cmd+L selections: quotes are focus anchors, not edit boundaries —
the agent owns the whole document's consistency and an instruction's
implications land wherever the document needs them. One comment is one
unit of change. A batch launched from a review thread carries the thread's
line anchor (path + diff hunk) as context; the document stays the target.

```mermaid
flowchart TD
    snapshot["Take one body snapshot,<br/>write it to the plan file"] --> resolve["Phase 1: resolve every quote<br/>against the snapshot<br/>(exact, then markdown-insensitive;<br/>widened to paragraph spans)"]
    resolve -->|"quote not in body (an answer<br/>panel, discussion, or drift)"| threadSearch["Search the thread: quote +<br/>its source comment (author, link,<br/>diff blocks stripped) as context"]
    threadSearch -->|"found nowhere"| contextQuote["Last ditch: the quote verbatim<br/>as discussion context"]
    threadSearch --> agentPass
    contextQuote --> agentPass
    resolve --> agentPass["Phase 2: ONE agent pass<br/>edits the plan file holistically<br/>(answers /ask segments inline)"]
    agentPass --> patch["Read the file back:<br/>ONE guarded PATCH<br/>(refuse if body moved<br/>since the snapshot)"]
    agentPass --> results["Per-segment ✅/⚠️ results interleave<br/>under their quotes; ONE combined<br/>collapsed Word/Source diff<br/>appends at the bottom"]
```

## The /build flow

On an issue, `/build` runs the agent in a disposable worktree so concurrent
builds never share a workspace (repos with `workspace: persistent` reuse a
durable flock-guarded checkout instead — see
[Persistent workspaces](#persistent-workspaces-workspace-persistent)), then
authors the PR itself — deterministic back-references, not agent-written
ones:

```mermaid
flowchart TD
    issueRead["Read the issue<br/>(org-wide plans: Target repos: line<br/>declares the code repos — one checkout each)"] --> wt["git worktree prune + add<br/>(same repo: branch off the warm checkout;<br/>cross-repo: gh clone; one PR per changed target)"]
    wt --> branch["checkout -B ai/n-slug"]
    branch --> agentRun["agent implements the issue<br/>(code, tests, docs; no git)"]
    agentRun -->|no changes| noPr["Report: no PR opened"]
    agentRun --> commit["Commit as ai-flow[bot]<br/>+ Co-authored-by: requester"]
    commit --> push["push -u --force-with-lease<br/>(as the App, so CI triggers)"]
    push --> openPr["Open PR: Closes owner/repo#n,<br/>Requested by, assignee = requester,<br/>ai-flow:build marker"]
```

On an issue, `/build` first reads the split state: a staged (unapplied)
`## Subtasks` spec is a refusal, open sub-issues are a note on the result
panel (decision table in [commands.md](commands.md)).

Sub-issues carry thin bodies (the parent plan is the spec), so on a
sub-issue the prompt reconstructs the subtask's scope: `GitHub#parent_issue`
resolves the native parent relationship via GraphQL, the parent's body
rides along as `<<<PARENT PLAN>>>`, and the sibling subtask titles are
listed as explicitly out of scope.

`/build --split` wraps this: it reads the parent's native sub-issues,
topologically sorts them by their native *blocked by* edges into waves,
fans each wave out, ensures a final integration sub-issue exists, and
reports a live checklist edited in place. It reads no prose for
the decomposition: the sub-issue relationship, the edge and the assignee
are the record (ai-flow#200). Nodes it does not drive — intended-repo
fallbacks and human-held steps (a sub-issue with an assignee) — are listed
with their reason, and their dependents (including anything blocked by an
open issue outside the set) are reported blocked.

The fan-out (ai-flow#115) is comment-driven, so it reuses the whole
dispatch path and needs nothing from adopters beyond a runner for the
orchestrator: the authorize scan routes `/build --split` to the
`ai-orchestrator` label (plans#53) — a thin, always-on pool, since the
orchestrator is API calls and sleep for the plan's critical path — with a
six-hour job timeout, while every `ai-build` slot goes to children. For
each member of a ready
wave the orchestrator posts `/build --base=<pr urls> --for=<login>` on the
sub-issue as the App; the workflow dispatches it like a human's command
(the authorize gate admits comments performed via this App — the payload's
`performed_via_github_app.id` against `AI_FLOW_APP_ID` — and
`Context#authorized?` applies the same rule). The children run
concurrently on the slots their repos see while the orchestrator polls
their comments: every issue-mode `/build` panel ends in
`Build::Outcome::Trailer`, the outcome's wire form (`pr_opened` + PR urls,
`nothing_to_build`, `busy`, `failed` — the dispatcher stamps the last on
its ⚠️ panel — and `held`, an issue with a human assignee, which the
orchestrator treats as that human's step), and no trailer means still
running. `Progress::Running` and
`Progress::Failed` join the orchestration states; the next wave's `--base`
comes from the children's actual PRs, fetched by url. One writer edits the
checklist, re-reading the children on each poll rather than trusting
memory. `--for` re-points the requesting human (`Context#on_behalf_of!`)
and is honored only on an App-authored comment. Without the App there is
no identity to post as and the orchestrator refuses rather than keeping an
in-process serial path alive.

```mermaid
sequenceDiagram
    participant H as human
    participant O as /build --split (orchestrator job, ai-orchestrator pool)
    participant GH as GitHub
    participant C1 as child /build (ai-build slot 1)
    participant C2 as child /build (ai-build slot 2)
    H->>GH: /build --split on the plan
    GH->>O: dispatch
    O->>GH: post "/build --for=h" on sub-issue A
    O->>GH: post "/build --for=h" on sub-issue B
    GH->>C1: dispatch A
    GH->>C2: dispatch B
    loop every 30 s
        O->>GH: read A's and B's comments
        O->>GH: edit the checklist
    end
    C1->>GH: panel + <!-- ai-flow:outcome kind=pr_opened prs=… -->
    C2->>GH: panel + <!-- ai-flow:outcome kind=pr_opened prs=… -->
    O->>GH: post "/build --base=A's PR,B's PR --for=h" on the integration sub-issue
```

On a PR, `/build` iterates on the head branch in the job checkout instead:

```mermaid
flowchart TD
    checkout["Checkout the PR head branch"] --> sweep["Sweep the outstanding feedback:<br/>unresolved review threads (GraphQL)<br/>+ conversation comments newer than<br/>the last ai-flow commit"]
    sweep -->|"nothing outstanding,<br/>no instruction"| noop["Friendly no-op panel"]
    sweep --> agentIterate["ONE agent pass: instruction first<br/>(sweep as context), threads numbered,<br/>gh available for failing checks"]
    agentIterate -->|no changes| noChange["⚠️ panel: no changes"]
    agentIterate --> commitPush["Commit as ai-flow[bot]<br/>+ Co-authored-by: requester, push"]
    commitPush --> threadReplies["Reply in each swept thread:<br/>disposition + commit link<br/>(never resolves threads)"]
    threadReplies --> panel["✅ panel: commit link + summary"]
```

## The agent launch: one session, one or more turns

`Agent#launch` runs the agent CLI as an ACP server over its stdio, opens
one session in the checkout, sets the configured model, and prompts. The
turn's updates print as progress lines as they arrive; its message text
is the launch's answer. A launch succeeds when the turn ends with
`end_turn`, its text does not end on the CLI's own error line, and — on a
pass meant to change the checkout — the agent reached for at least one
tool. Anything else is a failed launch, reported with what the CLI said.

The CLI reports a failure of its own as one last line of message text,
`Error: <Name>Error: <message>`, and closes the turn normally. When the
name is `RetriableError` — the CLI's channel to its backend dropped — the
launch prompts the same session again after a 20 s wait, as many times as
the turn ends that way: the session still holds the conversation and the
checkout the edits, so the agent continues where the transport cut it
off. The workflow job's `timeout-minutes` is the bound on a launch, not a
count of resumes. Each resume prints one run line (`[/build] transport
error (…) — resuming the turn in-session (resume 1) in 20s`) and the
reply footer counts them (`resumed after 1 transport error`). A resumed
turn that ends on any other error name fails the launch. A spawn that
dies before it speaks the protocol is not a turn and is not resumed.

## Extension points

- **Agent backend**: `Agent#launch` is the single seam that invokes the
  `agent` CLI — an alternative backend (cloud REST API, another vendor's
  CLI) is a change here, not in the command scripts.
- **Model policy**: per-repo config, not workflow inputs (see below).
- **Runner routing**: fixed per-command labels (`ai-<command>`), or
  `per_actor_runners` for per-dev pools. Custom labels per repo are
  deliberately not supported — a repo with exotic needs adjusts which boxes
  carry which labels, not ai-flow.
- **Command prefix**: `command_prefix` input for orgs with clashing
  slash-command bots.
- **Identity**: the App secrets; the bot login self-configures from the
  App's slug (`AI_FLOW_BOT_LOGIN`).

## Adoption: `ai-flow adopt`

`ai-flow adopt <owner/repo>` is the one of the executable's four commands
meant for a human's terminal (`dispatch` and `gate` are the workflows',
`version` the job log's). `Cli` turns argv into the subcommand and is the
one place a typed error becomes an exit status; `Adoption` resolves the
repository once (`GitHub#repository`, whose `owner` carries the owner's
kind, user or organization), runs its steps in order and returns one
`Outcome` per step — `Changed`, `Settled`, or `Finding` with a remedy —
which `Cli::Adopt` renders. Every step is a relationship between the repo
and something ai-flow can derive or act on:

- `CallerWorkflow` writes `.github/workflows/ai-commands.yml` from the
  caller template when absent and, when present, parses the ref its job
  `uses:` (`ReusableWorkflowRef`) — the same workflow at another ref is
  re-pinned in place to the series tag, a different workflow is a finding.
- `OwnerApp` resolves the owner's App. Its record (id, slug, client id,
  private key) lives in dev's credential store under the `ai-flow`
  namespace, reached through `CredentialStore` — `dev cred get` / `dev
  cred set` over stdin, ai-flow's one seam to dev's store, never a
  `require`. A full record is settled; a partial one is a finding naming
  the `dev cred set` to run. With none, a user account (or an org with
  `--create-app`) gets one through GitHub's App manifest flow:
  `LoopbackHandoff` listens on `127.0.0.1` at a kernel-picked port,
  `Browser` opens its page, which is `AppManifest`'s auto-submitting form
  (`public: false`, no webhook, the three write and two read permissions,
  never `workflows`); GitHub redirects the confirm back to the listener
  with a code, `GitHub#convert_app_manifest` exchanges it, and the four
  fields go to the store. The next repo under the same owner finds them
  there.
- `RepoConfigFile` writes `.github/ai-flow.yml` from its template,
  `knowledge_repo:` filled from `--knowledge-repo` and `app:` from the
  owner's App when there is one.
- The secrets, by owner kind. An organization: `SecretAccess` puts the
  repo on each of `Adoption::SECRETS`' selected-repositories list through
  `GitHub#add_org_secret_repository`, idempotently. A user account:
  `RepoSecrets` sets each absent repository secret through `gh secret set
  --repo` over stdin, the App fields from the store and `CURSOR_API_KEY`
  through `CursorApiKey` (the environment, then the store, then a hidden
  prompt at a terminal, stored for next time); a present secret is left as
  it is.
- `AppInstallation` reads an org's installations and reports whether the
  App covers the repo; on a user account the installations are not
  readable with the adopter's login, so the finding carries the install
  link (`/apps/<slug>/installations/new`). Installing is a click with the
  owner's own session either way; there is no write.
- `DevLines` handles dev's two lines. The `ai-flow` pin is checked as
  `dev deps path ai-flow` in the checkout (installed by `dev up` or not —
  no parsing of `dependencies.rb`) and reported when absent. The `agent`
  runner role is read from `dev.yml`'s `runner_roles`: a file declaring
  no roles gains `runner_roles: agent: { from: d3mlabs/ai-flow }`,
  appended after its last line; a file with roles of its own, or an
  `agent` role pointing elsewhere, is reported with the line to add.

`Adoption::SECRETS` is the documented literal for the three names the
reusable workflow declares under `workflow_call.secrets` and the caller
template forwards; a test holds the three lists equal. The expected
`uses:` is the template's workflow at the tag of `Series.of_tree` —
`v<major>` of the checkout's `VERSION`; a test holds the template at that
tag.

The pin is reported, not written, because its placement is the adopter's
choice: which group it sits in says which hosts hold ai-flow. Installing
the dispatcher on the adopter's hosts is therefore the adopter's own
dependency declaration, read by its `dev up` like any tool it installs;
which release that is the job checks at run time (below, *Deployment*).
The role has one spelling, a reference to this repo's declaration, so
adopt writes it; appending a block keeps the adopter's comments and
layout as they were, and a file that already declares roles is left to
the adopter. Runner access is dev's, read from that line: `dev runner
grant` from the checkout admits the repo to the `agent` role's org pool,
`dev runner register --role agent --slots N` on the agent host enrolls a
lane of the repo's own.

## Per-repo config: .github/ai-flow.yml

Knobs split by consumer: values read by workflow-engine expressions
(`command_prefix`, runner routing, `per_actor_runners`) must be workflow
inputs, which are scalar-only; values read by the Ruby dispatcher live in
`.github/ai-flow.yml` in the target repo — real nested YAML, versioned and
reviewable, read from the checkout by `RepoConfig` (probot-style, like
`dependabot.yml` / `labeler.yml`). It holds model policy, the learning-loop
keys, and the agent-lane opt-ins (workspace mode, MCP policy):

```yaml
models:
  default: claude-fable-5
  # build: <heavier model>   # optional per-command override
workspace: persistent        # optional: durable warm checkout for /build
mcp:                         # optional: agent MCP policy + session hooks
  allow: [unreal-mcp]
  session:
    start: bin/agent-editor start
    stop: bin/agent-editor stop
```

Resolution per command (blank values are unset at every link):
`AI_FLOW_MODEL` env on the runner (ops escape hatch) > `models.<command>` >
`models.default` > `Agent::MODELS` (code fallback, all nil) > the CLI's
account default. The file is optional; a malformed file fails the run
loudly (failure panel on the command comment) rather than silently falling
back. Valid model names come from the ACP session catalog — plain names,
or an exact parameterized modelId to pin a thinking/effort variant. They
are NOT `agent --list-models` ids, which are a different naming domain
(ai-flow#84); a handle that fails to resolve dumps the session catalog
(names + modelIds) in the run's error, so a typo'd model is diagnosable
from the run page alone. The resolved
model is also visible per pass — an `ai-flow model (/<command>): ...` line
in the job log, a pre-launch prediction on the ⏳ status line, and a model
note on the ⚙️ footer of every result comment. A job launches under one
command policy (a batch is a single agent pass, run as /edit when any edit
is present), so the note is one name.

Recommended policy: set `models.default` and leave per-command overrides
unset unless cost forces the issue. Learning capture phrases index cues
for the model that will read them, so splitting models across commands
creates a writer/reader mismatch — and turns a model upgrade into several
partial transitions instead of one deliberate, verifiable event.

The run page is live, not just post-hoc: the agent CLI runs in stream-json
mode and every event prints as it happens (`[/build] → shell: rake test`,
`[/build] assistant: …`), so "follow the run" shows the agent working in
real time. The prompt and final result stay as collapsed groups.

## Persistent workspaces (workspace: persistent)

Disposable tmpdir worktrees are the default and stay right for code-only
repos: cold checkouts are cheap and hygiene is free. Repos whose builds
carry heavy incremental state (a UE game's `Intermediate/`, `Binaries/`,
saved editor state) opt in to one durable checkout per repo
(`PersistentWorkspace`), reused across /build runs so gitignored build
state stays warm — a cold game build per run is counter to the
warm-machine philosophy the self-hosted contract exists for.

Reuse is safe because git state is never trusted across runs: every entry
resyncs cold (fetch, `reset --hard`, detach on `origin/<default>`,
`clean -fd` — deliberately not `-x`; ignored files are the warmth). Git
rewrites only content-changed files, so incremental builds rebuild only
what the branch touches, and the stable absolute path keeps build tools'
embedded-path records (UBT makefiles/action history) valid. A non-blocking
flock beside the workspace is the "one workspace, one writer" correctness
mechanism — a caller-workflow `concurrency` group is queueing politeness,
the lock is what actually prevents interleaving (including a manual
on-box reset mid-run). A build that finds the lock held does not fail:
`Build::Outcome::Busy` reports the hold (the lockfile and how to find the
holder, `lsof`) and exits clean, to be re-run when the workspace is free;
`/build --split` marks such a sub-issue 🔒 — a human finds the holder,
then re-runs — and blocks its dependents for that run. Children never
inherit the lock (FD_CLOEXEC), so its
lifetime is exactly the dispatcher process's.

One checkout per host slot: a host that offers the repo N runners
(`AI_FLOW_RUNNER_SLOT` in each slot's service env — `RunnerSlot`) keeps N
trees, `<repo>` for slot 1 and `<repo>-<n>` for the rest, so two
concurrent builds never share a working tree. How many runners a repo can
reach on a host is the runner layer's decision (slots × runner-group
visibility); nothing here counts or routes, and the lock stays as the
backstop for the overlap that layer cannot see.

A tree is warm only for the builds that land on it, and GitHub chooses
the slot a job lands on. With N visible slots each tree sees a fraction of
the repo's builds and rebuilds its own `Intermediate/`, action history and
PCH from cold. A repo whose builds depend on that state therefore keeps
one visible slot per host — `dev runner register --slots 1`, or a runner
group that excludes the host's other slots — and lets its jobs queue on
GitHub's side. Fan-out across slots is for repos whose checkouts start
cold in seconds. What a tree does not hold is shared by every slot on the
host regardless: the engine and toolchain trees and the DDC store under
dev's data root, and the Linuxbrew prefix. Design notes:
[ai-flow#116](https://github.com/d3mlabs/ai-flow/issues/116),
[plans#92](https://github.com/d3mlabs/plans/issues/92).

The workspace root is durable by design: `AI_FLOW_WORKSPACE_ROOT`, default
under isolation the platform's durable shared root —
`/Users/Shared/ai-flow/workspaces` on a Mac, `/var/lib/dev/ai-flow/workspaces`
on a Linux dev host — never `/tmp`, which macOS purges on reboot and after
~3 days without access and a Linux tmpfs empties on reboot.

### Under the container strategy: a clone, implied, shared with /learn

When the slot's spawn strategy is `Container` (plans#61 — see [Agent
hosts](#agent-hosts)), the persistent workspace is the agent's checkout
whether or not the repo opted in: dev keeps one persistent container per
checkout path and mounts exactly that tree, so the agent's checkout must
sit at a stable path (the container is reused warm instead of created per
disposable tmpdir) and must be a repository of its own — a linked
worktree's `.git` file points into the job checkout's git dir, which is
not among the container's mounts, so git inside the container could not
read it. The workspace therefore takes a *clone form* at the same path
and under the same lock: a full `gh repo clone` once per slot, then an
incremental `git fetch` on every entry, followed by the same cold resync
(`reset --hard`, detach on `origin/<base>`, `clean -fd`). The job
checkout is never consulted. Because the persistence is implied, the
one-visible-slot rule above applies to every repo on such a slot, opted
in or not. The health check is form-aware — a
worktree's `.git` is a file, a clone's a directory — so the residue a slot
re-registered the other way leaves behind is recreated in the right form
rather than resynced in place.

Three consequences follow in the commands. `/build`'s `Target repos:`
line may name only the slot's own repo under this strategy (a second
repo's clone has no container to enter — `Build::UncontainedTargetError`,
refused before any checkout). `/learn`'s capture pass runs in the same
slot tree — one container holds one slot's one agent — resynced onto the
draft's base and the draft branch cut in it, with the lock serializing it
against `/build`; a held workspace is a ⏳ panel and a clean exit, as for
`/build`. `/learn --promote` and a pass's `PROMOTE:` routing, whose agent
pass runs in a clone of the org knowledge repo, are refused with the
reason on the panel (`Learn::UncontainedRepoError`) — the lesson stays
repo-local. The landing worktree a `/build`'s capture uses runs no agent,
so it stays a disposable worktree of the job checkout; the base it pins
is fetched into the job checkout first, since the build clone's object
store is its own.

`WorkspaceProvisioner` equips a containerized checkout with `dev up`
instead of `dev deps install`: the same idempotent verb the job runs in
its own checkout, which brings the checkout's persistent container up —
the one the agent is about to be spawned into — and installs inside it.
And because the container's user is the runner's own ids, nothing
surrounds the spawn: no `safe.directory` entry, no group share on fresh
workspace parents, and no agent-side `chmod` before the dispatcher
removes a tmpdir (`AgentIsolation#separate_identity?` is false, so
`Executor#release_workspace` removes outright).

## Deployment: a released tree, pinned by the adopter

ai-flow reaches a job as a released tree the adopter's lock pins, not a
checkout (plans#76). The repo describes its own deployment, and dev has no
ai-flow-specific knowledge: everything a host or an adopter needs to
serve ai-flow is read from this repo's `dev.yml`, `dependencies.rb` and
`VERSION`.

| Declared | Where | What dev does with it |
|---|---|---|
| `VERSION` (`1.0.0`) | the repo root | the release's version; its major is the **series** every consumer follows — an adopter as `uses: …@v1` (written by `ai-flow adopt`) and as the release its own dependency declaration installs; a runner group as its workflow pin at `v1` |
| target `ai-flow`, no `build:`, `packager: archive` with `files:` | `dev.yml` `targets:` | the checkout's tracked files are the stage; `dev package` zips the eight paths `files:` selects — `exe/`, `lib/`, `templates/`, `VERSION`, `dependencies.rb`, `deps.lock`, `Gemfile`, `Gemfile.lock` — at their checkout paths, and refuses a list that selects nothing |
| target `ai-flow-roles`, `builder: ./bin/build_roles.rb`, `exports: []`, `packager: archive` | `dev.yml` `targets:` | the builder reads `runner_roles:` from this `dev.yml` and writes one file per role into the stage — `agent.yml`, `orchestrator.yml`, each the role's `labels`, `workflows` and `confined`, with `group:` dropped as a fleet's placement (`RunnerRole`, `RolesBuilder`); `dev package` zips the stage as `ai-flow-roles.zip`. A `dev.yml` with no roles, or a `from:` reference, fails the build. The target exports no group of its own: the archive is data a fleet pins (`gh "d3mlabs/ai-flow", "^1", assets: "ai-flow-roles-*.zip"`) |
| `release:` `targets: [ai-flow, ai-flow-roles]` | `dev.yml` `commands:` | `dev release <v>` tags, packages both targets at the tag and attaches `ai-flow-<v>.zip` and `ai-flow-roles-<v>.zip` to an immutable GitHub release, listed in its `release.json`; the head does not move |
| `deploy: gh` | `dev.yml` `commands:` | `dev deploy gh --release <v>` moves the series tag `v<major>` (and the latest designation when the series is the newest) to that release; `--dry-run` reports heads and candidate |
| role `agent` — five command labels, group `ai-flow`, the two reusable workflows, `confined: true` | `dev.yml` `runner_roles:` | the role's address is `d3mlabs/ai-flow:agent`, read at the series tag from any directory. `dev runner up` converges the host and the confined identity under the name the host gives it (`ai-agent`; the declaration never carries the name); `dev runner register --role d3mlabs/ai-flow:agent --slots N` enrolls N slots at the org, in the group pinned to the workflows at `v<major>`; `dev runner grant <owner/repo> --role d3mlabs/ai-flow:agent` admits a repo to the group. A host records no version of ai-flow |
| role `orchestrator` — `ai-orchestrator`, its own group open to every repo | `dev.yml` `runner_roles:` | `dev runner register --role d3mlabs/ai-flow:orchestrator --slots N` enrolls the thin `/build --split` pool the same way; its group admits every repo, so nothing is granted |
| `runner_roles: agent: { from: d3mlabs/ai-flow }` | each adopter's `dev.yml`, written by `ai-flow adopt` | the adopter's jobs run on the `agent` role: bare `dev runner grant` from the checkout admits the repo to the pool, `dev runner register --role agent --slots N` from it enrolls a repo-scoped lane in the role's shape, `dev runner status` reports which is in effect |
| `group(:agent) { brew "cursor-cli", cask: true }`, the `ai-flow` target's `deps: [agent]` and `exports: [agent]` | `dependencies.rb`, `dev.yml` | a release's `release.json` exports the agent CLI, so an adopter's `gh "d3mlabs/ai-flow"` row locks the cask under its own placement and the job's `dev up` installs it on the host and in the project's container alike; `dev up` in the checkout installs it on the host; the Ruby and gem pins beside it are what the released tree ships, so it installs self-contained |

The reusable workflows are a shell whose contract holds across a major:
check out the adopter, `uses: d3mlabs/dev/up@main` (`dev up` in that
checkout), a series check, `dev runner status --check`, then `ai-flow
dispatch` (or `ai-flow gate`). `dev up` installs what the adopter
declared, the ai-flow release among it — the tree ships its manifest and
lock, so dev converges its dependencies into it, writes a launcher per
`exe/<name>` under `bin/`, exports nothing, and puts that `bin/` on the
project PATH (the mechanics are dev's:
[dependencies.md](https://github.com/d3mlabs/dev/blob/HEAD/docs/dependencies.md)).
The series check runs `ai-flow version` and fails the job, with the
remedy, when the installed dispatcher's major is not the shell's
(`SHELL_SERIES` in the YAML, held to `VERSION` by a test) or when no
`ai-flow` is on the project PATH: the two meet nowhere else, since
ai-flow never reads the adopter's manifest. Nothing of ai-flow's is read
from the runner's environment, and no job installs a head: the dispatcher
a job runs advances when the adopter updates its dependency, the shell
when `dev deploy gh` moves `v1`. The launcher unsets the caller's harness activation and runs
the tree's Ruby on `exe/ai-flow`, which selects the tree's gems
in-process by position, so the agent and every `dev` the dispatcher runs
in a checkout inherit the job's environment untouched. `bin/` in the
installed tree is dev's output, which is why the executable lives in
`exe/`. When the checkout is ai-flow itself, the shell puts the checkout's
`exe/` on the job PATH instead: ai-flow cannot install itself, so there
the tree under test is the dispatcher.

## Agent hosts

The agent runs with `--force` on the runner host, so every agent host
puts a wall between it and the dispatcher's identity. `AgentIsolation`
is that wall's spawn strategy: a sealed role with two implementations,
which the `Executor` composes a spawn against without asking which it
holds. Every agent process — the ACP session and the MCP policy commands
— goes through the same prefix.

- **`HostUser`** — the agent re-executes as a separate, unprivileged OS
  user, `ai-agent`, through one non-interactive sudo rule. It cannot read
  the runner user's home, gh login or process environment; the host is
  otherwise what it sees, and dev's commands run there as they do for
  the runner user.
- **`Container`** — the agent is spawned inside the persistent container
  dev keeps for its checkout, through `dev container exec
  --preserve-env=<allowlist> --`. The container's user carries the runner
  user's own ids. What the agent sees is what every build command sees —
  the data root, its checkout at its own path, the Linuxbrew prefix
  volume — and nothing else of the host: no docker socket, no sudo, no
  runner or operator home. dev's commands run natively inside; the agent
  needs no container engine and is told so.

### Which repos get which

The strategy follows the host's platform and whether the repo's lock pins
an `image`.

| Agent host | Repo whose commands run on the host (dev, plans, knowledge, the gems) | Repo whose lock pins an `image` (snappy, cellbound-3d) |
|---|---|---|
| Mac (workstation) | `HostUser` | `HostUser`; the agent's `dev test` runs in the identity's own colima VM, which dev converges |
| Linux dev host (the box) | `HostUser` | `Container`; the agent's `dev test` runs natively inside the project's container |

A Linux host has no engine it can give a user of its own: its only engine
is the runner user's docker, whose socket is root-equivalent and never
crosses the user line. An image-built repo's agent on Linux is therefore
not given an engine; it is put where the build already runs. A box
carries both shapes at once — host-side slots for its Ruby repos,
in-container slots for the repos that pin an image.

### Selection: a registration-time fact in the service env

`dev runner register` decides per slot, from three facts it already holds
— the platform, a role with `confined: true`, and whether the checkout
a lane is registered from pins an image (the org pool, registered by
address, has no checkout) — and writes the result into the slot's runner
service env (a LaunchAgent plist on a Mac, a systemd unit drop-in on
Linux). ai-flow reads exactly that:

| Service env | Strategy |
|---|---|
| `AI_FLOW_AGENT_USER` (with `AI_FLOW_AGENT_GROUP`) | `HostUser` |
| `AI_FLOW_AGENT_SPAWN=container` (with `AI_FLOW_AGENT_GROUP`, no user) | `Container` |
| neither | no isolation — dispatcher and agent share one user, as in local development and tests |
| both, or a spawn value this ai-flow has no strategy for | fails closed before any spawn (`ConflictingStrategiesError`, `UnknownSpawnStrategyError`) |

For an in-container slot `dev runner up` converges no OS user and no
sudoers edge; the container is the identity. ai-flow reads nothing from
the host or the lock to decide.

Because the fact is the checkout's, an image-built repo on a Linux host
is served by a lane registered from its own checkout (`dev runner
register --role agent --slots N`, with the `from:` reference in its
`dev.yml`). The org pool's slots — `dev runner register --role
d3mlabs/ai-flow:agent` — are `HostUser` slots, and an image-built repo's
agent landing on one has no engine for its first `dev` command.

### The host facts

Who the grantor is and where durable paths live are dev's facts, named
here so a reader can tell which host a log line came from.

| | Mac (workstation, cellbound-3d's lane) | Linux dev host (the box) |
|---|---|---|
| Runner user (the service's, the sudoers grantor) | the operator | dev's `runner` |
| Agent user (`HostUser` slots) | `ai-agent`, hidden, non-admin | `ai-agent`, no sudo, no password; none converged for an in-container slot |
| Shared group (`AI_FLOW_AGENT_GROUP`) | `dev` (`ai` on a Mac registered before dev wrote the variable, until its next `dev runner register`) | `dev` — the data root's group |
| Service env carrier | LaunchAgent plist | systemd unit drop-in (`UMask=0002` + `Environment=`) |
| Workspace base (fresh) / persistent root | `/tmp` / `/Users/Shared/ai-flow/workspaces` | `/tmp` / `/var/lib/dev/ai-flow/workspaces` |
| Shared data root (category-4/5 denials) | `/Users/Shared/dev` | `/var/lib/dev` |
| Agent CLI | `cursor-cli` cask, the operator's brew prefix | `cursor-cli` cask, the runner user's Linuxbrew prefix (on the host; in the container, the Linuxbrew prefix volume) — in each case locked by the adopter's ai-flow pin, which exports it |
| Container engine for the agent | its own colima VM, when the repo pins an `image` | none; an image-built repo's agent runs inside the project's container |

### What each strategy owns

One allowlist, `PRESERVED_ENV_KEYS`, names the env that crosses the spawn
boundary (the auth header and `safe.directory` as `GIT_CONFIG_*` slots,
`GH_TOKEN`, `CURSOR_API_KEY`, the model and binary overrides, `PATH`).
Both strategies render it into their `--preserve-env=` flag, and a test
holds the two renderings to the same set. Values travel as env, never
argv, so tokens stay off process listings.

The `HostUser` spawn is the same on both platforms: `sudo -n -H -u
<agent> --preserve-env=<allowlist> --` under a NOPASSWD SETENV rule. The
uid line costs the strategy what surrounds that prefix: the agent CLI's
credential store pointed at a file, a `safe.directory` entry for the
workspace carried as git env config, fresh workspaces under `/tmp` with
the leaf `chgrp`'d to the shared group and `2770`, and the agent binary
resolved on the dispatcher's PATH, since sudo looks commands up through
`secure_path`. The gem env is left as the project's: dev's per-project
gem home under the data root, group-writable.

Under `Container` nothing surrounds the prefix: one uid on both sides of
the bind-mounted checkout means no `safe.directory` entry, no group
share, no overlay env, and a bare `cursor-agent` resolves on the
container's PATH — the adopter's ai-flow pin exports the `cursor-cli`
cask, so the checkout's `dev up` inside the container installs it into
the Linuxbrew prefix volume. A spawn that dies before it speaks the
protocol is told by what it printed and its exit status: `docker exec`
reports a command it could not start on stdout, as the OCI runtime's
error, and exits 127; the dispatcher quotes that line and, recognizing
it, names the container as where the CLI was looked for. What the wall
itself costs is the strategy's instead.
The agent's checkout is the slot's persistent clone, brought up with
`dev up` ([Under the container
strategy](#under-the-container-strategy-a-clone-implied-shared-with-learn));
a `/build` there may target only the slot's own repo, and `/learn
--promote` is refused with the reason. `docker exec` is a client, so the
`Executor`'s reap delivers each escalation step inside as well — `dev
container exec -- pkill -<signal> -f <argv[0] pattern>`, exact because
one container holds one slot's one agent. The prompt contract tells the
agent it runs inside the project's container, that dev's commands run
natively there, and that there is no engine to want.

## MCP policy: per-identity, per-workdir

`Agent#apply_mcp_policy` converges the servers the CLI sees from the
workdir (the project's `.cursor/mcp.json` merged with the spawn user's
global config) onto the repo's `mcp.allow` list before the pass: `agent
mcp enable` for allowed names — enable IS the approval, "add to the local
approved list" — and `agent mcp disable` for everything else. Approval
state lives per OS user and per project slug, which forces two properties:
the commands must run under the same isolation seam as the agent spawn
itself (same sudo user, same workdir — approval granted as the dispatcher
would land on the wrong identity), and the converge must re-run per
workdir (memoized within a run).

The pass is gated on the repo declaring an `mcp:` section at all:
approval already defaults closed (an unapproved server reports "not
loaded (needs approval)" and exposes nothing), so undeclared repos skip
the enumeration entirely — no added latency or failure surface. The
active disable matters for the persistent-workspace case: the project
slug is stable there, so an approval granted under yesterday's policy
would survive into today's run unless revoked. Failures warn and proceed
(the pass runs tool-less); policy must never turn a build away.

Session hooks (`mcp.session.start` / `stop`) are the lifecycle half: some
MCP servers are served by a process that must be running (cb3d's Unreal
editor serves its toolsets on a localhost port). The dispatcher runs the
start hook in the primary checkout before the launch — dispatcher-side,
never sudo, because what it manages (a GUI editor) lives in the
dispatcher's session — and the stop hook in an `ensure`. A failed start
refuses the pass (`Build::McpSessionError`) rather than launching
half-equipped; a failed stop warns without masking the pass's outcome.
Either message carries the hook's last stderr lines (five; the job log
has them all), since the hook's name says what failed and its stderr
says why — `dev: image … was locked by another dev — run: dev deps
update` is what the issue comment shows, not just `bin/agent-editor
start`.
ai-flow never learns what the hooks do — they are opaque repo-owned
commands, the same posture as every other repo-owned surface.
