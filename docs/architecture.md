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
        agentCli["dev agent run / dev plan build<br/>(dev's agent; CURSOR_API_KEY is dev's to read)"]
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
    participant Agent as dev agent run --json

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
    Dispatcher->>Agent: prompt file, --cwd the checkout, --model
    Agent-->>Dispatcher: NDJSON stream (session/update events, the end event)
    Dispatcher->>GitHub: guarded writes (body PATCH, push, PR)
    Dispatcher->>GitHub: edit the command comment with interleaved results + diff<br/>(replaces the ⏳ line; run link stays as a ⚙️ footer)
```

`/build` on an issue takes the one other route. The authorize scan labels
it `plan` and the `build` job runs it: no adopter checkout, no project
`dev up` — the job installs dev from its action and ai-flow from its
release at this shell's series (`gh "ai-flow", "^<SHELL_SERIES>"` in a
scratch `dependencies.rb`, the release install standing in for the
series check the `dispatch` route makes after `dev up`), mints the App
token and runs the dispatcher, which runs `dev plan build`. Only the node
jobs dev dispatches converge the project. The job's concurrency group is
`plan-<owner/repo>#<issue>` — the name of the plan stub dev's own
dispatch uses — so a `/build` serialises with a parent plan's build of
the same issue; every other command keeps `ai-flow-<repo>-<issue>`.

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
(every subprocess: `gh`, `git`, `dev`) and the classes built on it — tests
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
    disp --> splitCmd["Commands::Split<br/>(dev plan split)"]
    disp --> buildCmd["Commands::Build<br/>(/build on a PR)"]
    disp --> planBuildCmd["Commands::PlanBuild<br/>(/build on an issue: dev plan build --json)"]

    batchCmd --> planBody["PlanBody<br/>(body normalization, quote anchors)"]
    batchCmd --> richDiff["RichDiff<br/>(collapsed Word diff + Source diff,<br/>text-fragment backlink)"]
    batchCmd --> resultWriter["ResultWriter<br/>(per-segment panels interleave<br/>under their quotes; batch diff<br/>appends under a --- rule)"]
    splitCmd --> resultWriter
    buildCmd --> resultWriter
    planBuildCmd --> resultWriter
    batchCmd --> planChecks["PlanChecks<br/>(dev plan graph --check --json,<br/>rendered for the comment + job summary)"]
    splitCmd --> planChecks
    planChecks --> graphReader["PlanGraphReader<br/>(dev plan graph --json [--deep] [--check]<br/>→ PlanGraph)"]
    planBuildCmd --> graphReader
    planBuildCmd --> planPanel["PlanPanel<br/>(PlanGraph → the panel's markdown)"]
    graphReader --> planGraph["PlanGraph<br/>(the snapshot; applies each<br/>build stream event)"]
    planPanel --> planGraph
    buildCmd --> commitIdentity["CommitIdentity<br/>(bot author, human co-author<br/>trailer — attribution.md)"]
    batchCmd --> provisioner["WorkspaceProvisioner<br/>(dev deps install — dev up under the<br/>container strategy — in any dev.yml<br/>checkout before the agent spawns)"]
    buildCmd --> provisioner
    resultWriter --> hostPosture["HostPosture<br/>(dev runner status --check verdict,<br/>one drift line in the reply)"]

    batchCmd --> agent["Agent#launch<br/>(dev agent run --json: the one seam;<br/>renders the session/update stream)"]
    buildCmd --> agent
    batchCmd --> gh["GitHub<br/>(REST + GraphQL via gh)"]
    buildCmd --> gh
    planBuildCmd --> gh
    agent --> exec["Executor<br/>(subprocess boundary;<br/>injects fresh auth per spawn)"]
    splitCmd --> exec
    graphReader --> exec
    planBuildCmd --> exec
    gh --> exec
    provisioner --> exec
    exec --> tokenProvider["TokenProvider<br/>(lazy App-token mint,<br/>50-min age check per call)"]
```

Routing rules (in `Dispatcher#route`): a comment whose segments are all
`/ask`//`/edit` runs as one `Batch` — the review work unit. `/split` and
`/build` are lifecycle operations and must be a comment's only command
(enforced by `CommentParser#validate!`). `/build` on an issue routes to
`Commands::PlanBuild` (`--split` is accepted as an alias and ignored); on
a PR to `Commands::Build`. `/split`'s `--apply` and `--model` are
resolved inside `Commands::Split`, which reads the plan's `## Subtasks`
back off the issue (`PlanSubtasks`) for its reply; `--dry` is refused
(the bare verb stages). Both plan commands take no instruction: the body
is the spec.

The command-surface consistency rule: `/ask` and `/edit` always operate on
the document — the issue body or the PR description (the issues API covers
both, so `Batch` has one flow). `/build` always operates on code: on an
issue it is `dev plan build` over the plan's subtree; on a PR (top-level
comments only) it iterates on the head branch, sweeping unresolved review
threads and fresh conversation comments as its scope and replying in each
swept thread with a disposition and the commit link. A `/build` posted
inside a review thread is refused with a pointer to the conversation.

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

On an issue, `/build` is a delegation: the build is dev's (`dev plan
build`, the plan stub workflow it dispatches, the node job that runs the
agent and opens the PR), and ai-flow is the GitHub surface over its
stream. `Commands::PlanBuild` runs in the thin `build` job, in a scratch
directory it makes a git repository with the issue's repo as `origin`
(dev resolves `owner/repo#n` through the checkout it runs in):

```mermaid
sequenceDiagram
    participant H as human
    participant S as /build (build job, ai-orchestrator pool)
    participant D as dev plan build --json [--watch]
    participant GH as GitHub
    H->>GH: /build on the plan
    GH->>S: dispatch (route: plan)
    S->>S: dev plan graph <ref> --json --deep --check → PlanGraph
    alt a check failed
        S->>GH: ⚠️ panel quoting the failures; nothing dispatched
    else
        S->>GH: edit the command comment: PlanPanel of the snapshot
        S->>D: spawn (DEV_PLAN_REQUESTER = the commenter)
        loop each NDJSON event
            D-->>S: check / state / dispatch / tally
            S->>S: PlanGraph#apply; PlanPanel#render
            S->>GH: edit the command comment in place (and the job summary)
        end
        D-->>S: tally
        S->>GH: one new comment: "@h build of <plan> finished: N built, M failed (refs)"
    end
```

The first render is `dev plan graph <ref> --json --deep --check`: one
call yields the snapshot (the whole subtree, sub-plan descendants carrying
their sub-plan as `plan`) and the checks; a failure refuses the build
quoted (`PlanBuild::CheckFailureError`), a notice renders at the panel's
top. `PlanGraph` holds that snapshot and applies each event of `dev plan
build --json` — `check`, `state` (a node's glyph, state, reason, PR, run),
`dispatch` (the node turns ⏳ with its run), `tally` — answering whether
the graph changed; `PlanPanel` renders the graph, keeping nothing across
events but the graph itself. Every ref is the full `owner/repo#n` dev
derived; the renderer shortens nothing, because GitHub autolinks
`owner/repo#n` but not `repo#n`. A blocker outside the plan is a row dev
marks `external` with its own `plan`, and the panel names that plan after
the ref (`blocked by d3mlabs/ai-flow#252 (d3mlabs/plans#105)`); a held
blocker reads `held by …`. The panel is always an in-place edit of the
command comment and pings nobody; dev is not told where it is. The one
notification is the comment posted on the `tally` event, addressed to the
requester, whose login rides to dev as `DEV_PLAN_REQUESTER` (the job's
token is the App's and cannot ask GitHub who asked).

On a plan, dev is run with `--watch` and the job lives until the tally
(six hours' timeout, on the `ai-orchestrator` pool — API calls and sleep
for the plan's critical path, never an agent slot). On a leaf, dev exits
after dispatch: the panel is one row, ⏳ with the node's run link, never
edited afterwards — the node's own terminal mark completes it. `--model`
rides to `dev plan build --model`; `/build` is the bare verb and never
passes `--reach`, `--subtree` or `--yes`.

The node jobs dev dispatches are where the agent runs, the PR is cut and
stacked on its dependencies' heads, and the `held` label is lifted; what
`manual`, `held`, `busy` and `placeholder` mean is dev's derivation,
rendered here from the glyph and state it sends. None of the build's
GitHub writes are ai-flow's: the sub-issue relationship, the *blocked by*
edge, the labels and the assignee are read and written by dev.

On a PR, `/build` iterates on the head branch in the job checkout:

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

## The agent launch: `dev agent run`, rendered

Every command that runs an agent — `/build` on a PR, `/ask`, `/edit`,
`/review`, `/learn`, `/split`'s drafting (inside `dev plan split`) — does
so through dev. `Agent#launch` writes the prompt to a file in the
checkout (`.ai-flow-prompt.md`, excluded from git through
`info/exclude`), spawns `dev agent run <prompt-file> --cwd <checkout>
--json [--model <id>] [--force]` under the slot's isolation posture, and
reads the NDJSON stream dev emits (`dev.agent.stream/1`: `start`,
`update`, `decision`, `resume`, `notice`, `end`). Nothing of the launch
itself is ai-flow's: the agent CLI, the provider and its install line,
the permission policy, the MCP allowlist (`agent: mcp: allow:` in the
checkout's `dev.yml`) and the transport-error resume are dev's,
configured by the deployment and the checkout. ai-flow names no vendor
and reads no vendor config.

What `Agent` keeps is the view over that stream: `model_for` (the
`models.<command>` policy, passed as `--model`; `DEV_AGENT_MODEL` in the
environment is dev's own override and is predicted as such, `AI_FLOW_MODEL`
still selects for one release with a notice naming its replacement) and
the `render_*` methods that turn each `session/update` into the run
page's progress lines (`[/build] → shell: rake test`, `[/build]
assistant: …`), collect the knowledge reads and boundary wants the pass
declared, and count the resumes for the reply footer. A launch succeeds
when dev's `end` event reports the turn ended and — on a pass meant to
change the checkout — the agent reached for at least one tool; anything
else is a failed launch, reported with what dev said. A dev that lacks
the verb (`dev: Command 'agent run' not found`, or no `dev` at all) is
`Agent::DevVerbMissingError`, whose message carries the install line.

## Extension points

- **Agent backend**: none here. The agent is dev's (`dev agent run`);
  `Agent#launch` is the one place that spawns it and the one that reads
  its stream, so a change of backend is a change in dev, and ai-flow
  follows by upgrading its dev pin.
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
- `DependencyPin` handles dev's one line. The `ai-flow` pin is checked
  as `dev deps path ai-flow` in the checkout (installed by `dev up` or
  not — no parsing of `dependencies.rb`) and reported when absent. The
  adopter's `dev.yml` is neither read nor written: nothing about runners
  is the adopter's to declare.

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
Runner access is not written because it is not the adopter's: the pool
that serves a repo is declared by the owner of the machines, in the
owner's fleet repo (`<owner>/fleet`) — the repo's name in an org pool's
`repos:`, or a lane under the repo's key — and shipped by `dev deploy
runners` there ([plans#105](https://github.com/d3mlabs/plans/issues/105);
the mechanics are dev's, [docs/runners.md, *The
fleet*](https://github.com/d3mlabs/dev/blob/HEAD/docs/runners.md#the-fleet)).
`dev ci lint` in the adopter's checkout reads the fleet's deploy record
and says which pool serves each job's labels, naming the fleet and the
pool to ask for when none does.

## Per-repo config: .github/ai-flow.yml

Knobs split by consumer: values read by workflow-engine expressions
(`command_prefix`, runner routing, `per_actor_runners`) must be workflow
inputs, which are scalar-only; values read by the Ruby dispatcher live in
`.github/ai-flow.yml` in the target repo — real nested YAML, versioned and
reviewable, read from the checkout by `RepoConfig` (probot-style, like
`dependabot.yml` / `labeler.yml`). It holds model policy and the
learning-loop keys:

```yaml
models:
  default: claude-fable-5
  # build: <heavier model>   # optional per-command override
```

Resolution per command (blank values are unset at every link):
`DEV_AGENT_MODEL` env on the runner (dev's own override, the highest
rung) > `models.<command>` > `models.default` > the provider's default,
as dev applies it. The resolved name is passed to `dev agent run --model`
(and, for a plan, `dev plan build --model`); valid names are whatever dev's
agent accepts, and a name dev cannot resolve fails the pass with dev's
error in the run. `AI_FLOW_MODEL`, the earlier name of the override, still
selects for one release with a `::notice::` naming `DEV_AGENT_MODEL`. The
file is optional; a malformed file fails the run loudly (failure panel on
the command comment) rather than silently falling back. The resolved model
is visible per pass — an `ai-flow model (/<command>): ...` line in the job
log, a pre-launch prediction on the ⏳ status line, and a model note on
the ⚙️ footer of every result comment. A job launches under one command
policy (a batch is a single agent pass, run as /edit when any edit is
present), so the note is one name.

Three keys the file used to carry are retired, each read nowhere and
honoured for one release as a `::notice::` naming where the setting lives
now: `mcp.allow` — the MCP allowlist is `agent: mcp: allow:` in the
repo's `dev.yml`, read by dev (plans#120); `mcp.session` — the session
hooks went with the issue build to `dev plan build`; `workspace` — the
workspace mode went with it too.

Recommended policy: set `models.default` and leave per-command overrides
unset unless cost forces the issue. Learning capture phrases index cues
for the model that will read them, so splitting models across commands
creates a writer/reader mismatch — and turns a model upgrade into several
partial transitions instead of one deliberate, verifiable event.

The run page is live, not just post-hoc: `dev agent run --json` streams
every event and each prints as it happens (`[/build] → shell: rake test`,
`[/build] assistant: …`), so "follow the run" shows the agent working in
real time. The prompt and final result stay as collapsed groups.

## Persistent workspaces (/learn's capture tree)

Disposable tmpdir worktrees are the default and stay right for code-only
repos: cold checkouts are cheap and hygiene is free. The one durable
checkout ai-flow keeps is `/learn`'s capture workspace
(`PersistentWorkspace`): one tree per repo per host slot, reused across
runs. (The issue build's warm checkout for heavy incremental state — a UE
game's `Intermediate/`, `Binaries/` — went with the build to `dev plan
build`; the `workspace:` key is retired, above.)

Reuse is safe because git state is never trusted across runs: every entry
resyncs cold (fetch, `reset --hard`, detach on `origin/<default>`,
`clean -fd` — deliberately not `-x`; ignored files are the warmth). Git
rewrites only content-changed files, so incremental builds rebuild only
what the branch touches, and the stable absolute path keeps build tools'
embedded-path records (UBT makefiles/action history) valid. A non-blocking
flock beside the workspace is the "one workspace, one writer" correctness
mechanism — a caller-workflow `concurrency` group is queueing politeness,
the lock is what actually prevents interleaving (including a manual
on-box reset mid-run). A pass that finds the lock held does not fail:
`PersistentWorkspace::BusyError` reports the hold (the lockfile and how to
find the holder, `lsof`) as a ⏳ panel and exits clean, to be re-run when
the workspace is free. Children never inherit the lock (FD_CLOEXEC), so
its lifetime is exactly the dispatcher process's.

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

Two consequences follow in `/learn`. Its capture pass runs in the slot
tree — one container holds one slot's one agent — resynced onto the
draft's base and the draft branch cut in it, under the lock; a held
workspace is a ⏳ panel and a clean exit. `/learn --promote` and a pass's
`PROMOTE:` routing, whose agent pass runs in a clone of the org knowledge
repo, are refused with the reason on the panel
(`Learn::UncontainedRepoError`) — the lesson stays repo-local. The landing
worktree a `/build`'s capture uses runs no agent, so it stays a disposable
worktree of the job checkout.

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
| role `orchestrator` — `ai-orchestrator`, its own group open to every repo | `dev.yml` `runner_roles:` | `dev runner register --role d3mlabs/ai-flow:orchestrator --slots N` enrolls the thin pool `/build` on an issue runs on the same way; its group admits every repo, so nothing is granted |
| nothing about runners | each adopter's `dev.yml` — `ai-flow adopt` writes no `runner_roles:` | the adopter's workflows' `runs-on` is the fact; where it is served is the fleet owner's pools file (`<owner>/fleet`): the repo in the agent pool's `repos:`, or a lane under the repo's key, shipped by `dev deploy runners`. `dev ci lint` in the adopter's checkout reads the deploy record and names the fleet and pool to ask for when no pool serves a job |
| the `ai-flow` target's `exports: []` | `dev.yml` `targets:`, `dependencies.rb` | ai-flow names no vendor: the agent provider is dev's (`dev agent run`), so an adopter's `gh "d3mlabs/ai-flow"` row brings the dispatcher alone; the Ruby and gem pins the released tree ships are what it installs self-contained |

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
holds. Every agent process — `dev agent run`, and whatever dev spawns
under it — goes through the same prefix.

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
is served by a lane of its own — a pool under the repo's key in its
owner's fleet, registered from the repo's checkout on the host. The org
pool's slots — the pool under the org's key, registered by the role's
address — are `HostUser` slots, and an image-built repo's agent landing
on one has no engine for its first `dev` command. Which pools a host
carries, and which repos each serves, is the fleet's pools file
([dev's docs/runners.md, *The
fleet*](https://github.com/d3mlabs/dev/blob/HEAD/docs/runners.md#the-fleet));
nothing in an adopter's `dev.yml` says.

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
| Agent CLI | dev's, where dev is installed (`dev agent run` names the install line when the verb is missing) | dev's, on the host or in the project's container — never an ai-flow dependency |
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
uid line costs the strategy what surrounds that prefix: the provider's
credential store pointed at a file, a `safe.directory` entry for the
workspace carried as git env config, fresh workspaces under `/tmp` with
the leaf `chgrp`'d to the shared group and `2770`, and the `dev` binary
resolved on the dispatcher's PATH, since sudo looks commands up through
`secure_path`. The gem env is left as the project's: dev's per-project
gem home under the data root, group-writable.

Under `Container` nothing surrounds the prefix: one uid on both sides of
the bind-mounted checkout means no `safe.directory` entry, no group
share, no overlay env, and a bare `dev` resolves on the container's
PATH — dev's own install, which brings its agent with it. A spawn that
dies before it speaks is told by what it printed and its exit status:
`docker exec` reports a command it could not start on stdout, as the OCI
runtime's error, and exits 127; the dispatcher quotes that line and,
recognizing it, names the container as where dev was looked for. What
the wall itself costs is the strategy's instead.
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

## MCP policy: dev's, from the checkout's `dev.yml`

The servers an agent pass may reach are `agent: mcp: allow:` in the
repo's `dev.yml`, read and converged by dev when `dev agent run` spawns
the agent — under the same identity and in the same workdir as the agent
itself, which is what makes per-user, per-project approval land on the
right identity. ai-flow carries no allowlist and runs no MCP command: the
`mcp.allow` key `.github/ai-flow.yml` used to hold is retired with a
notice naming the new key, and the session hooks (`mcp.session`) that
started and stopped a serving process around the issue build went with
that build to `dev plan build`.
