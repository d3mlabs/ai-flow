# ai-flow

ai-flow is the organization's learning loop: agents and humans capture
durable lessons from the places work already happens, every lesson enters as
a reviewable proposal, and only what a person merges becomes memory the next
session loads. **This repo is the loop's GitHub control plane** — the slash
commands (`/ask`, `/edit`, `/split`, `/build`, `/learn`), the reusable
workflow that dispatches them to self-hosted runners, and the proposal
checks. Distribution — getting admitted memory onto machines, checkouts, and
sessions — ships inside [d3mlabs/dev](https://github.com/d3mlabs/dev), which
also carries the local plan surface (`dev plan` — Cursor plans sync with
GitHub issues; the issue is the canonical plan).

Comment a slash command on an issue or PR and a GitHub Actions job picks it
up, runs the headless Cursor agent on our own hardware (normal agent
billing, fine model control, warm build environments), and lands the result
back on the comment thread with minimal noise.

## One system, four roles

```mermaid
flowchart LR
    subgraph surfaces [Surfaces]
        IDE[Cursor session]
        GH["GitHub comments<br/>/learn /build"]
    end
    subgraph state [State — git, two tiers]
        RT["target repos<br/>repo tier"]
        KT["knowledge repo<br/>org tier"]
    end
    AIF["ai-flow (this repo)<br/>WRITE PATH<br/>capture → propose → verify"]
    GATE{{"human merge<br/>THE GATE<br/>admission, tiered by blast radius"}}
    DEV["dev CLI<br/>READ PATH<br/>scaffold, distribute, materialize"]

    IDE -- capture-learning skill --> RT
    GH -- events --> AIF
    AIF -- proposal PRs --> RT & KT
    RT & KT --> GATE
    GATE -- admitted diffs --> RT & KT
    RT -- git checkout --> DEV
    KT -- cache sync --> DEV
    DEV -- "index rules + linked skills" --> IDE
```



- **State** is the repos themselves — nothing else holds memory. Two tiers,
one artifact: a *learning* (an index line plus a detail skill) lives in
each target repo (repo tier) or in the org's knowledge repo (org tier).
- **Write path** is this repo: every memory mutation enters as a proposal PR,
from either surface. Capture, proposal, and verification — never admission.
- **The gate** is human merge, tiered by blast radius — the only component
that isn't software.
- **Read path** is `dev`: everything that scaffolds, distributes, and
materializes admitted state onto machines, checkouts, and sessions.
- **Surfaces** — GitHub comments and Cursor sessions — are twins: each is
both a capture entry point and a retrieval endpoint. `/learn` and the
capture-learning skill are the same operation on different surfaces.

How the roles map onto deployment zones is in
[docs/architecture.md](docs/architecture.md); the research argument for the
gate is the paper, [docs/paper.md](docs/paper.md).

## Command surface

Commands are recognized only at the start of a comment line. Quote-reply
(select rendered text, press `r`) is the section anchor — the remote cmd+L.
The consistency rule: `/ask` and `/edit` always operate on the document (the
issue body or the PR description); `/build` operates on code, on a PR
(iterate on the branch — on an issue it names the assignment that drives
the plan); `/learn` always operates
on memory (learning proposal PRs), never the surface's code.


| Command                     | One line                                                                                                                                                                                                             |
| --------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `/ask <question>`           | Read-only Q&A against the document + repo; standalone gets a reply, in a batch it lands in place.                                                                                                                    |
| `/edit <instruction>`       | Edits the document as a file through one agent pass and one guarded PATCH, with interleaved results and a collapsed diff.                                                                                            |
| `/split [--apply]`          | `dev plan split`: the agent proposes the plan's nodes from its body and dev stages them in the plan's `## Subtasks`; `--apply` creates them as sub-issues with their edges and ends on the plan checks.              |
| `/build` (issue)            | Builds nothing: answers `assign @d3mlabs-buildhost to drive this plan` — a plan is driven by the identity it is assigned to, and assigning the org's build user is what hands it to the org's relays.               |
| `/build [instruction]` (PR) | Iterates on the head branch, sweeping unresolved threads + fresh comments; replies per thread with disposition + commit link.                                                                                        |
| `/learn [statement]`        | Captures durable learnings into a proposal PR — dictated, or a bare sweep of the surface's threads; never touches the surface's code.                                                                                |
| `/learn --scan [context…]`  | Surveys the codebase + docs instead of a discussion: seeds/refreshes architecture digests and distills visible practices.                                                                                            |
| `/learn --promote <slug>`   | Promotes a repo-local learning to the org knowledge repo — paired drafts: the org addition plus the repo-local removal.                                                                                              |


The normative reference — every command per surface, flags, decision
tables, and each refusal message verbatim — is
[docs/commands.md](docs/commands.md). The end-to-end story (author,
canonize, split, build, iterate, close) with all body conventions is
[docs/plan-lifecycle.md](docs/plan-lifecycle.md).

Batches: one comment may hold several quote+command pairs (`/ask`//`/edit`
only) — the review work unit. Noise protocol: acting commands never reply;
the dispatcher edits the command comment in place (👀 reaction while
running); the one exception is a standalone `/ask`, which gets a reply.
While a command runs, the linked Actions run page streams the agent's
activity live — one line per assistant message and tool call.

## The learning loop

LLM weights are frozen pattern-matching: at inference time, in-context
learning is the only learning channel left,[^brown2020] and it evaporates
when the session ends. A skill is in-context learning made durable —
externalized memory that re-enters the context window on demand. ai-flow closes the loop
around that memory, a full learning system with the weights never moving:

1. **Experience.** Learning starts with exposure, and exposure is the cheap
  part — most of what any learner encounters teaches nothing. The loop
   doesn't manufacture experience; it taps the surfaces where the work
   already happens: review threads, build passes, codebase scans.
2. **Credit assignment.** The learning-theory term for the step between
  experience and memory: given a pile of raw experience and an outcome,
   decide which part of it deserves the credit — which specific thing
   caused the result, as opposed to everything that merely happened
   alongside it.[^minsky1961] In RL it's "which of my actions earned this
   reward"; in animal learning, "which of the things I did got me the
   treat."[^thorndike1911] Every learning system has to solve it, because
   raw experience is almost entirely noise. Here the raw experience is a whole review thread or
   build pass — dozens of comments, fixes, renames, decisions — and most of
   it must *not* become memory: a typo fix or a one-off rename is a
   consequence of this diff's circumstances, and writing it down would
   pollute the index. But occasionally a correction reflects a general
   rule — "raise typed errors, never bare strings" — a lesson that would
   have prevented the same mistake in any future PR. The distillation
   rubric every capture pass carries draws exactly that line: does this
   generalize beyond the diff at hand? Most passes yield nothing, by design.
3. **Memory write.** Brains don't archive raw experience; they consolidate
  the distilled trace into durable form while it's fresh.[^mcgaugh2000]
   Same here,
   literally: capture runs while the context is hot — a
   `[/learn](docs/commands.md#learn)` pass, or `/build`'s build-time capture
   in the very pass that held the discussion (on by default;
   `learn: { on_build: false }` in `.github/ai-flow.yml` opts out) — never
   as a cold re-ingest step. The written form is an index line (one
   sentence: the retrieval cue) plus a detail skill (the full lesson),
   landed as a proposal PR.
4. **Behavior change.** A memory only counts if it's retrieved at the
  moment it applies.[^tulving1973] The always-on index rides in every
   session's context
   as the cue list; a detail skill loads on demand when its cue fires; and
   fresh `/build` checkouts get the org's invariants injected into the
   prompt. Retrieval is also observable: every run reports which knowledge
   it actually read (the `knowledge:` lines in the job log and the
   step-summary list) — the usage signal auto-retirement will one day feed
   on, because a memory that is never retrieved is a memory worth
   forgetting.[^bjork1992]

The human gate — every learning lands as a *proposal* PR, merged by a person —
is not training wheels; it is the missing half of learning, supplied from
outside. Humans learn the way the model was trained: by mimicry. An infant
imitates speech and gesture long before understanding either,[^meltzoff1977]
and pre-training is the same move at scale — imitation of human work, frozen
into the weights. But human mimicry never runs open-loop. Every imitation
is scored by a fitness function the learner didn't choose: social cues, a
caregiver's reaction, dopamine's reward-prediction error,[^schultz1997]
gravity when a first step fails — and only imitations that score well get
reinforced. The
model has the mimicry half and none of the scoring: no dopamine, no social
echo, no falling over; its only contact with reality here is CI and review.
The merge gate is that fitness function, abstracted — a person scores each
drafted learning, and only what passes selection becomes durable memory the
next session loads. And because the weights never move, the reinforcement
is selection over external memories rather than synaptic change: closer to
how a culture accumulates knowledge than to how a brain does.[^tomasello1999]

The autonomy trajectory is therefore not "remove the gate" but *replace its
verdicts with cheaper fitness signals as they come online*:
telemetry-driven auto-retirement first (deleting an unused memory is
self-correcting; adding a wrong one is not), tier-scoped auto-merge for
low-blast-radius detail skills behind CI later, convergent evolution — the
same lesson captured independently in two repos — as a self-generated
confidence signal. The always-on index and the org-invariants tier stay
human-merged indefinitely, because taste ("this is how *we* want software
built") is the one fitness signal the loop cannot synthesize. The gate
doesn't disappear; it concentrates where taste lives. (v1 ships only the
full gate; the trajectory is this paragraph, not code.)

Learnings graduate: `/learn --promote <slug>` lifts a repo-local learning to
the org tier — `knowledge_repo:` in `.github/ai-flow.yml` names the org's
knowledge repo — as paired proposals, the org addition and the repo-local
removal that merges after it. Capture passes can initiate the same move
themselves by declaring `PROMOTE: <slug>` in their output — routing changes,
the human gate doesn't. The forms, branch conventions, and the
proposal-tracking rules live in [docs/commands.md](docs/commands.md#learn).

## Layout

Architecture (system diagram, job lifecycle, module map, command flows):
see [docs/architecture.md](docs/architecture.md).

- `.github/workflows/ai-commands.yml` — the reusable workflow (`workflow_call`):
a shell whose contract holds across a major (check out the adopter, `dev
up`, `dev runner status --check`, `ai-flow dispatch`); the dispatcher it
runs is the one the adopter's lock installed. `origin-firing.yml` is the
same shell around `ai-flow gate`.
- `.github/workflows/ai-commands-caller.yml` — this repo's own caller: ai-flow
is an adopter of itself (the template under the only free name); see
*Shareability* under the adoption checklist for the one way it differs.
- `exe/ai-flow` — the `ai-flow` executable. `ai-flow dispatch` is the
ai-commands job entry point (parses the event, gates, routes), `ai-flow
gate` the origin-firing check, `ai-flow adopt <owner/repo>` runs the
adoption checklist's derivable steps on a repo (below). In a deployed tree
`bin/` holds dev's generated wrappers, which is why the executable lives
in `exe/`.
- `VERSION`, `dev.yml`, `dependencies.rb` — what makes ai-flow a released
tool rather than a checkout: the version every consumer follows by its
major, the `ai-flow` build target with its `release:` and `deploy: gh`
channel, the two runner roles (`agent`, `orchestrator`) a host enrolls
in and the `ai-flow-roles` target that publishes them as data
(`bin/build_roles.rb` is its builder), beside the Ruby toolchain and
gems. No agent CLI: every agent pass is `dev agent run`, so the provider
is dev's and ai-flow names no vendor. See *Releasing and deploying* under
Development.
- `lib/ai_flow/` — comment parsing, anchor resolution, the `Agent#launch`
seam (the one place that runs `dev agent run --json` and renders its stream),
GitHub API access via `gh`, the five command implementations, `Cli` (the
executable's four commands), and `Adoption` (what `ai-flow adopt`
converges and reports).
- `templates/caller-workflow.yml` — the ~10-line workflow each repo copies;
`ai-flow adopt` writes it at the series tag.
- `templates/hooks.json` — the Cursor `afterFileEdit` auto-push hook for
repos using `dev plan`.
- `docs/` — [commands.md](docs/commands.md) (the normative command
reference), [plan-lifecycle.md](docs/plan-lifecycle.md) (the end-to-end
narrative and body conventions), [architecture.md](docs/architecture.md)
(how it's put together), [security.md](docs/security.md) (what is at
stake, who can act, which control closes each gap), and
[attribution.md](docs/attribution.md) (who authors what, and why).



## Identity: the ai-flow GitHub App

All GitHub writes (pushes, PRs, comments, body PATCHes) act as the org's
`ai-flow` GitHub App — a per-job token mint, no hosted component. The
comparison that settled it:


|                       | default `GITHUB_TOKEN` | dev PAT                                 | GitHub App                                                                                           |
| --------------------- | ---------------------- | --------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| /build PRs trigger CI | no (by design)         | yes                                     | yes                                                                                                  |
| Acting identity       | `github-actions[bot]`  | the PAT's human — overclaims authorship | `ai-flow[bot]` — truthful                                                                            |
| Expiry / rotation     | per-job, automatic     | 90d ceremony per dev                    | non-expiring key; 1h installation tokens minted lazily per call (long runs outlive any single token) |
| Scope                 | the one repo           | the dev's whole account                 | exactly the repos the App is installed on                                                            |
| Audit trail           | anonymous-ish          | indistinguishable from the human        | first-class bot actor                                                                                |


The App is the **owner's**: one per organization or user account, acting
only on the repos it is installed on. An organization registers it once
(permissions: contents, issues, pull requests — read/write; **never**
`workflows`, a deliberate security wall — see
[docs/attribution.md](docs/attribution.md)), installs it on participating
repos, and stores `AI_FLOW_APP_ID` / `AI_FLOW_APP_PRIVATE_KEY` as org
secrets. A user account gets the same App from `ai-flow adopt`: the
command creates it through GitHub's App manifest flow (one confirm click
in the browser), keeps its id, slug, client id and private key in dev's
credential store (`dev cred get ai-flow app/<owner>/…`, macOS keychain or
a 0600 file) and sets them as repository secrets on each repo the owner
adopts — nobody's key is ever copied between owners. Lost the key? Mint a
new one on the App's settings page and `dev cred set ai-flow
app/<owner>/private_key < key.pem`; the next `adopt` reports the secret as
present (rotate it with `gh secret set`). Those three grants are required:
the first token mint of a job checks the installation holds them and fails
closed naming the gap, rather than surfacing a missing grant as a push
failure at the end of a long `/build`. One grant is optional — **Packages:
Read-only**, needed only if a participating repo pins an `image` floor in
its `dependencies.rb`: relocking it (`dev deps update`) pulls the image
manifest from GHCR, and the agent's token carries `packages: read` exactly
when the installation grants it. GHCR reaches a package through its
linked repository, so that repo must be among the installation's selected
repos (a package linked to no repo is out of any App token's reach;
cross-org floors need a runner credential of their own). The App is
intrinsic to the attribution model, so a job without the secrets fails
loudly. Adopters who want to try ai-flow before registering an App can set
`allow_token_fallback: true` to knowingly run degraded on `github.token`
(writes act as `github-actions[bot]`, /build PRs don't trigger CI, and
`image` floors relock only when the package is linked to the triggering
repo itself).

GitHub caps App installation tokens at 1 hour — shorter than a long
`/build` — so the dispatcher never trusts a pre-minted token: the private
key enters the Dispatch step, a `TokenProvider` mints lazily with an age
check on every subprocess spawn, and the write phase (push, comments)
re-mints unconditionally. The key is scrubbed from the environment before
the agent (or any subprocess) starts; the agent only ever sees short-lived
installation tokens, and its own token is downscoped to read-only — every
GitHub write (push, PR, comment) is the dispatcher's, so the agent's token
covers discovery reads across the installation and nothing else. Because
the App lacks the `workflows` scope, `/build`
excludes `.github/workflows/**` from its commits, labels the PR
`workflows-patch`, and panels the diff in a marked block for a human —
with a human's credential — to apply: `dev plan apply-workflows <pr>`.

Attribution model (who authors what, and why): see
[docs/attribution.md](docs/attribution.md). Short form — local Cursor work is
dev-authored; web-initiated code work (`/build` on issues and PRs) is
authored by `ai-flow[bot]` with a `Co-authored-by` trailer crediting the
requesting human, whose accountability lives on the PR (`Requested by @login`, PR assignee, merge record).

## Adoption checklist (per repo)

Adoption is one commit, one command, two clicks and one line in the
owner's fleet. The commit is the repo's `ai-flow` pin in
`dependencies.rb` (step 1 below), followed by `dev deps update ai-flow
&& dev up`, which installs ai-flow and puts `ai-flow adopt` on the
repo's PATH. The command, from the checkout, with a gh login that
administers the owner (`repo` scope for a user account):

```sh
cd ~/src/my-repo
ai-flow adopt my-owner/my-repo --knowledge-repo my-org/knowledge
```

It prints one line per step — `changed`, `settled`, or `finding` with the
remedy under it — and exits 1 while any finding remains. It writes the
caller workflow when absent and re-pins a caller that calls the same
workflow at another ref (`@main`, an old series, a sha) to `@v1`, writes
`.github/ai-flow.yml` when absent (commit and push the written files
yourself), and reports the `ai-flow` pin when it is missing rather than
choosing its placement. It writes nothing about runners: the repo's
`dev.yml` carries no `runner_roles:` for ai-flow, since the pool that
serves a repo is its owner's fleet's line (below). What it does for the
identity depends on who owns the repo, read from GitHub:

- **An organization.** The repo goes on each org secret's
  selected-repositories list. A secret the org lacks is reported with the
  `gh secret set` command; the App not being installed on the repo is
  reported with the settings page where it is added (click one). Pass
  `--app <slug>` when the org registered the App under a name other than
  `ai-flow`; pass `--create-app` to have `adopt` register the org's App
  through the manifest flow instead.
- **A user account.** Org secrets do not exist and d3mlabs' App is not
  yours, so `adopt` wires the owner's own: the App from dev's credential
  store, or — on the first repo — created through GitHub's manifest flow,
  the browser opening on the confirm page (click one); then the three
  repository secrets set from the store (`CURSOR_API_KEY` from the
  environment, the store, or a hidden prompt the first time). The App's
  slug is written as `app:` in `.github/ai-flow.yml`. **One finding is
  expected and stays until you act on it**: *whether the App is installed
  cannot be read with a user account's gh login*, with the one-click
  install link (click two). The second repo under the same owner asks
  nothing: the store answers.

The line in the fleet gives the repo runners. The repo declares nothing
about them — its workflows' `runs-on` is the fact — and the owner of the
machines declares where they land, in the owner's fleet repo
(`<owner>/fleet`: `d3mlabs/fleet` for a d3mlabs repo). Ask the fleet's
owner for the repo's name in the `repos:` of the pool carrying the agent
labels, or for a lane of the repo's own under its key, and a `dev deploy
runners` there; `dev ci lint` from the checkout then says which pools
reach the repo and names the fleet and the pool to ask for when none
does. *Choosing your runner setup*, below, says which applies; the fleet
itself is dev's
([dev's docs/runners.md, *The fleet*](https://github.com/d3mlabs/dev/blob/main/docs/runners.md#the-fleet)).

Re-running is safe; every step settles once done (a present secret is
never overwritten — rotate with `gh secret set`). The by-hand equivalents:

1. Copy `templates/caller-workflow.yml` to `.github/workflows/ai-commands.yml`
  (works for code repos and the org plans repo alike), and declare ai-flow
   as a dependency of the repo so its hosts install it. Under dev that is
   `gh "d3mlabs/ai-flow", "^1", assets: "ai-flow-[0-9]*.zip"` in
   `dependencies.rb`, then `dev deps update ai-flow` and commit `deps.lock`
   with it; a job's `dev up` installs the release the lock names, like
   every other tool the repo declares. The pattern selects the tool's
   archive alone: a release also carries `ai-flow-roles-<version>.zip`
   (the runner roles as data, for a fleet to pin; see *The roles archive*
   under Development), which a bare `ai-flow-*.zip` would extract into the
   tool's tree as well. The caller's `@v1` is the shell of
   that 1.x dispatcher, and every job checks the two agree — a major bump
   is an edit to both.
2. Ensure the three secrets reach the repo: `CURSOR_API_KEY`
   (authenticates the headless `agent` CLI on the runner) and
   `AI_FLOW_APP_ID` / `AI_FLOW_APP_PRIVATE_KEY` (the owner's ai-flow GitHub
   App — required unless the caller sets `allow_token_fallback: true`). In
   an organization they are org secrets; on a user account they are
   repository secrets of the owner's own App (`adopt` sets them; by hand,
   `gh secret set <name> --repo <owner/repo>` from a file, never an
   argument). The App that signs must be the one installed on the repo —
   another owner's key does not reach it. Install
   the App on the repo — and, if the repo pins an `image` floor, on the
   package's source repo too, with Packages: Read-only granted on the App
   (see the identity section). Our org secrets use `selected` visibility, so add
   the adopting repo to each secret's repository list (org settings →
   secrets, or `gh secret set <name> --org <org> --visibility selected --repos <list>`). Note `private` visibility excludes public repos entirely — a public caller's job fails at the "Require the ai-flow App" step until the secret is shared with it.
3. Register self-hosted runners with the labels the workflow routes on —
   the **ai-flow label vocabulary**: the per-command labels `ai-ask`,
   `ai-edit`, `ai-split`, `ai-build`, `ai-learn` (the reusable workflow's
   authorize job routes each command to `ai-<command>`), plus
   `ai-orchestrator`, the one label that names a host capability rather
   than a command — `/build` on an issue routes to it (below). The defining
   source of the vocabulary is this repo's `dev.yml`, under
   `runner_roles:`: the `agent` role carries the five command labels, the
   `ai-flow` runner group pinned to the two reusable workflows and
   `confined: true` (its work step runs as a separate non-admin identity,
   which the host names — the declaration never carries the name); the
   `orchestrator` role carries `ai-orchestrator` and its own group, open
   to every repo. Each role has an address, `d3mlabs/ai-flow:<name>`,
   that dev's three runner verbs take from any directory: `dev runner up`
   converges the machine as a runner host (the runner user, the data
   root, the confined identity under the name the host gives it,
   `ai-agent`; root-owned, run by the operator), `dev runner register
   --role d3mlabs/ai-flow:agent --slots N` enrolls N slots of this host
   in the role (at the org, in the `ai-flow` group — `--role
   d3mlabs/ai-flow:orchestrator` the same for the thin pool), and `dev
   runner grant <owner/repo> --role d3mlabs/ai-flow:agent` lets a repo's
   jobs use the group. `register` runs `up` first, so a cold host needs
   one command. dev reads the declaration at the series tag `v<major>`
   of this repo's `VERSION` (below, *Releasing*), the same ref the
   group's workflow pins name; a host records no version of ai-flow
   beyond that. The topology is a deployment
   choice — one box can carry all five labels, or a beefy box takes
   `ai-build` alone (/build runs the full agent loop including tests, so it
   needs a real dev machine, not a bare runner) while a light box takes the
   rest. One registered runner instance = one concurrent job; register N
   instances for N parallel jobs — `--slots N` does exactly that (one
   host, N *slots*) and writes each slot's
   number into its runner service env as `AI_FLOW_RUNNER_SLOT`. ai-flow
   keys per-slot state by it — the persistent workspace (`<repo>-<n>`) —
   so two slots running as the same agent user never share a working
   tree; slot 1 keeps the unsuffixed path it had before slots existed.
   Unset means slot 1. The agent's gems need no per-slot state: they
   install into dev's per-project, per-Ruby gem home under the data root,
   which the agent user writes through the shared group, and the spawn
   exports no gem or bundler key of its own. A `/learn` that finds its
   persistent workspace held anyway reports busy and exits clean (re-run
   when free).
   `/build` on an issue routes to **`ai-orchestrator`** — a pool for an
   always-on thin box, many slots per host, no agent, no agent user, no
   adopter checkout; what it needs is what every dev runner host has
   (dev, shadowenv, `gh`, brew on the runner user's PATH) — and gets a
   six-hour job timeout where an agent run gets two. The job there once
   ran `dev plan build` for the plan's whole critical path; it now
   answers the command with the assignment that drives the plan (`assign
   @d3mlabs-buildhost to drive this plan` — the driver is dev's, a relay
   driving as the org's build user, never a command's job). Without
   such a runner a `/build` on an issue queues until one appears: GitHub
   shows only `Requested labels: self-hosted, ai-orchestrator` and
   *Waiting for a runner to pick up this job…* — the same lines whether
   the runners are busy, offline, in a group that does not select the
   repo, or never enrolled — and cancels after 24 hours. Check the org's
   Runners page for an Idle runner carrying the label in the
   `ai-orchestrator` group the first time
   ([plans#53](https://github.com/d3mlabs/plans/issues/53)). That group
   is the pool's own, open to every repo in the org (dev creates it at
   `register`) — unlike the `ai-flow` group of the agent slots, which
   admits a repo only when the fleet's pool names it in its `repos:`
   (`dev runner grant` is the primitive the fleet's deploy writes it
   with).
4. Make sure `dev` and shadowenv are on the runner service's PATH. The
   agent is dev's: every agent pass runs through `dev agent run`, whose
   provider and install are dev's own (`brew install d3mlabs/d3mlabs/dev`
   brings a dev that has the verb; a dev without it is refused with that
   line on the result comment). ai-flow declares no agent CLI. Ruby
   itself and the dispatcher's gems are not prerequisites, and nothing of
   ai-flow's is read from the runner's environment: the job runs `dev up`
   in the adopter's checkout, which installs what the adopter declared —
   the ai-flow release among it, self-contained with the Ruby and gems
   that release ships — and puts the tree's `bin` on the project PATH,
   where `ai-flow dispatch` runs. The
   dispatcher a job runs is therefore the one the adopter installed, and
   the adopter moves it as it moves any dependency (under dev, `dev deps
   update ai-flow`). Every command that spawns
   the agent in a checkout carrying a `dev.yml` provisions that checkout
   the same way, dispatcher-side, before the agent spawns — /build its
   worktrees and clones, /edit the job checkout, /learn its worktree and
   clone — and a checkout that cannot be provisioned fails the run with
   dev's stderr on the comment rather than handing the agent a
   half-equipped workspace (ai-flow#99, ai-flow#140). After installing,
   the workflow runs `dev runner status --check`: the ledger goes to the
   job log, and when the host has drifted the command's reply carries one
   line naming the runner and the remedy (`dev runner up` there, as the
   operator; a job rewrites no host state). Drift never fails a run.
   A leftover `~/.rbenv/shims` on the service's
   PATH must go: its `gem` shim shadows the keg's once rbenv is gone.
5. Recommended on any box that also holds a human's credentials (a
  workstation doubling as a runner, or a dedicated box with the owner's gh
  login): keep the agent away from the runner user's identity. The
  agent's `--force` shell must not read the runner user's home, gh auth
  state or process env, and there are two ways a host arranges that —
  two *spawn strategies*, chosen per slot. `dev runner register` picks
  one from the platform and, for a repo's own lane, the checkout it runs
  in, and writes the choice into the slot's runner service env (a
  LaunchAgent plist on a Mac, a systemd unit drop-in on Linux); nothing
  is configured in ai-flow.
   - **On the host, as its own OS user** — every Mac slot, every slot
     registered by address (`--role d3mlabs/ai-flow:agent`), and a Linux
     lane for a repo whose commands run on the host (dev, plans,
     knowledge, the gems). The dispatcher re-executes `dev agent run`
     through a non-interactive sudo as `ai-agent`. The host needs that
     user, a group spanning both users (`AI_FLOW_AGENT_GROUP` — the data
     root's group, `dev`), and one sudoers rule with the `SETENV` tag from
     the *runner user* (the operator on a Mac, dev's `runner` on a Linux
     box) to the agent; `dev runner up` converges all three and register
     writes `AI_FLOW_AGENT_USER`, `AI_FLOW_AGENT_GROUP` and
     `AI_FLOW_RUNNER_SLOT`. On a Mac, a repo whose lock pins an `image`
     builds in the agent user's own colima VM, which `up` also converges.
   - **Inside the project's container** — a Linux slot for a repo whose
     lock pins an `image` (snappy). A Linux host has no container engine
     it can give a second user, so the dispatcher spawns the agent inside
     the persistent container dev keeps for the agent's checkout, where
     `dev test` and `dev build` run natively. The agent sees the data
     root, its checkout and the Linuxbrew prefix volume, and nothing else
     of the host: no docker socket, no sudo, no runner home. No OS user
     and no sudoers rule are created for such a slot; register writes
     `AI_FLOW_AGENT_SPAWN=container`, `AI_FLOW_AGENT_GROUP` and
     `AI_FLOW_RUNNER_SLOT`. Such a slot is a lane of the repo's own —
     declared under the repo's key in its owner's fleet, registered from
     the repo's checkout on the host — since the image is the checkout's
     fact; `/learn`'s capture workspace is a persistent clone there, and
     `/learn --promote` is refused.

   The two are the same for the dispatcher — token minting, git, the PR
   and the panel stay on the host — and the agent is told which wall it
   is behind. A service env naming neither runs dispatcher and agent as
   one user (local dev and tests); naming both fails the run before any
   spawn. The full account, including the per-host facts, is in
   [docs/architecture.md](docs/architecture.md#agent-hosts).
6. Optional: copy `templates/ai-flow.yml` to `.github/ai-flow.yml` (what
   `ai-flow adopt` writes, with `knowledge_repo:` filled from
   `--knowledge-repo`) to set
   model policy (`models.default`, per-command overrides — see
   [docs/architecture.md](docs/architecture.md#per-repo-config-githubai-flowyml));
   the name is passed to `dev agent run --model`, so valid names are
   whatever dev's agent accepts, and a name it cannot resolve fails the
   pass with dev's error in the run. Without the file, the provider's
   default applies. The same file carries the learning-loop keys:
   `knowledge_repo:` (the org knowledge repo `--promote` targets) and
   `learn: { on_build: false }` (opt out of `/build`'s capture pass). The
   MCP allowlist is not here: it is `agent: mcp: allow:` in the repo's
   `dev.yml`, read by dev (an `mcp.allow` key left in this file is
   ignored with a notice naming the new key); see
   [docs/architecture.md](docs/architecture.md#mcp-policy-devs-from-the-checkouts-devyml).
7. Optional: copy `templates/hooks.json` to `.cursor/hooks.json` for plan
  auto-push via `dev plan`.

Configuration inputs (set in the caller workflow's `with:`): `command_prefix`
(default none; set e.g. `ai-` if you run other slash-command bots),
`per_actor_runners` (multi-dev orgs: route every job to the commenter's own
runner, labeled `dev-<login>`, instead of the shared pools — compute scoping
without shared hardware; per-dev runner registration tooling is deliberately
deferred), and `allow_token_fallback` (explicit opt-in to run without the
App). Runner labels are deliberately not configurable (convention over
configuration), and model policy lives in `.github/ai-flow.yml`, not in
workflow inputs — inputs are scalar-only, and the config file keeps the
caller workflow an untouched copy-paste.

Why self-hosted runners are the contract (not just our preference): (a) warm
machines — engine toolchains, derived-data caches, checkouts, and the agent
CLI stay resident, where ephemeral hosted runners start cold every command;
(b) billing — GitHub's standard hosted runners are free on public repos but
too small for build workloads (2-core/7GB/14GB SSD), and larger runners bill
even on public repos (Linux 8-core $0.032/min, 16-core $0.064/min — a 30-min
/build on 16-core is ~$1.92/run, ~$288/mo at 150 runs, vs $0 marginal on
boxes we already own); (c) model control — dev's agent exposes the
provider's full model menu, where hosted agent products run a curated
subset at API pricing. Hosted-runner mode (a dev install step plus a
routing escape hatch) is a possible future feature
([ai-flow#142](https://github.com/d3mlabs/ai-flow/issues/142)), not a
current one — today a job on a runner whose dev lacks `dev agent run`
is refused at the first agent invocation, with the install line.

Shareability: if this repo is public, any org can reference
`d3mlabs/ai-flow/.github/workflows/ai-commands.yml@v1` with its own secret
and runner pool (same distribution model as action repos, one level up).

`@v1` is the series tag: `dev deploy gh` moves it to each deployed 1.x
release, only on deploy from an immutable release, never on a merge to
`main`. The YAML at that ref is a shell whose contract holds across the
major; the dispatcher a job actually runs is the one the adopter
installed, by the job's own `dev up`, and it advances when the adopter
updates its dependency, not when ai-flow deploys. Each job checks the two
are the same series and fails with the remedy when they are not. Deploying
the previous release rolls the shell back for every caller at once; a
dispatcher rolls back per adopter, by installing the previous release.
Inside ai-flow's own checkout, ai-flow *is* the checkout: it cannot
install itself, so `ai-flow gate` and `ai-flow dispatch` there resolve to
`exe/ai-flow`, the tree under test.

### Choosing your runner setup

Which runner setup works depends on who owns the repo and whether it is
public. Self-hosted runners on a public repo need a workflow pin, and
only org runner groups carry one; see
[docs/security.md](docs/security.md) for what each control protects.

The way in is the fleet owner's pool. An adopter declares nothing about
runners: its workflows' `runs-on` — the agent labels the reusable
workflow routes on at `@v1` — is the fact, and where those labels are
served is declared once, by the owner of the machines, in the owner's
**fleet repo** (`<owner>/fleet`). Its pools file names each pool's
role, the hosts that carry it and, for an org's pool, the `repos:` it
serves; `dev deploy runners` there writes the runner group and enrolls
the slots. The line an adopter needs is one of two, and both are the
fleet owner's to write:

```yaml
d3mlabs:
  ai-flow:
    agent:
      role: ai-flow:agent                       # ai-flow's agent role, from the pinned roles archive
      repos: [d3mlabs/dev, d3mlabs/my-repo]     # ← the org pool: ask for your repo here
      hosts: { JPSFF: 3 }
d3mlabs/my-repo:                                # ← or a lane of the repo's own, under its key
  agent:
    role: ai-flow:agent
    hosts: { jpd-mbp: 1 }
```

`dev ci lint` from the repo's checkout reads the fleet's last deploy and
says, per job, which pool serves its labels — or names the fleet and the
pool to ask for. Nothing in the repo's `dev.yml` says which; a
`runner_roles: … from:` line from before the fleet is the adopter's to
delete. The pools file, the deploy and the lint are dev's, stated in
[dev's docs/runners.md, *The fleet*](https://github.com/d3mlabs/dev/blob/main/docs/runners.md#the-fleet);
the table below says what ai-flow needs in each case.

| | **Private repo** | **Public repo** |
|---|---|---|
| **Organization** | The repo in the `repos:` of the org pool carrying the agent labels, or a lane of its own under the repo's key — both in `<org>/fleet`'s pools file, deployed by its owner. | The org pool only: the repo in its `repos:`. A lane is refused (a repo-scoped runner has no workflow pin). The settings below are required. |
| **User account** | A lane under the repo's key in `<user>/fleet`'s pools file. A user account has no runner groups; none is needed for a private repo. | Self-hosted runners are not supported. Move the repo into an organization — free for public repos, and nothing else about the setup changes — or wait for hosted-runner mode ([ai-flow#142](https://github.com/d3mlabs/ai-flow/issues/142), not yet available). |

**Organization, private repo.** The org pool's slots take jobs from
every repo its `repos:` names, through the workflows the group admits;
the line in `repos:` is how a repo gets build capacity, once per repo,
written by the fleet's owner and shipped by its deploy. A lane takes
that one repo's jobs through any of its workflows, which is fine while
the repo is private.

**Organization, public repo.** The pinned runner group is the control
that holds when a fork PR's workflow is approved by mistake, so a public
repo may only reach the org pool, through its `repos:`; a lane under
the repo's key is refused when the fleet builds. See *Public repos*
below for the three settings.

**User account, private repo.** The lane is the repo's whatever the
role, since a user account has no org to hold a group; its owner's fleet
declares it under the repo's key. Jobs come from that repo through any
of its workflows.

**User account, public repo.** Nothing pins which workflows may reach a
runner here, and GitHub's fork-approval policy is a human gate alone.
The fleet refuses the lane. An organization is free for public repos
and gives you runner groups and the pin; moving the repo there is the
recommended path. Running ai-flow on GitHub-hosted runners would remove
the exposed host entirely and is the subject of
[ai-flow#142](https://github.com/d3mlabs/ai-flow/issues/142).

**Where the agent runs.** The second axis is the agent host's platform
and whether the repo's lock pins an `image`; together they decide which
of the two spawn strategies a slot uses (step 5 above). The choice is
made per slot from the platform and the checkout a lane runs — the org
pool's slots have no checkout — so it is also a choice between the pool
and a lane.

| | **Repo whose commands run on the host** | **Repo whose lock pins an `image`** |
|---|---|---|
| **Mac agent host** | On the host as `ai-agent`. The org pool or a lane. | On the host as `ai-agent`, building in the agent user's own colima VM. The org pool or a lane. |
| **Linux agent host** | On the host as `ai-agent`. The org pool or a lane. | Inside the project's persistent container, as the runner's own ids. A lane only, under the repo's key — the org pool's slots spawn on the host, where such a repo's agent has no engine. |

An org whose image-built repo lives on a Linux box therefore declares
that repo's lane under its key and puts the repos that build on the host
in the org pool's `repos:`, in the same pools file. One box serves both.
A *public* image-built repo on a Linux host has no setup today: it needs
the pinned runner group, which only the org pool carries, and those
slots spawn on the host.

### Public repos

A public caller repo on self-hosted runners is the configuration GitHub
cautions against. d3mlabs runs it live (`d3mlabs/dev`), with three
guards the reusable workflow ships for every adopter and three settings
the adopter makes.

Shipped in the workflow: a hosted `authorize` job checks the command
author's repo permission on free hosted seconds before any self-hosted
second; a Bot-type filter keeps the bot's own replies from starting
runs; and a provenance filter keeps auto-ingested text (review threads,
discussion comments, origin replays) to write-authorized authors — a
maintainer includes third-party feedback by quoting it. Every assembled
prompt prints in the run log.

Required settings, the adopter's half:

- **Fork-PR approval: "Require approval for all external contributors"**
  (org or repo Actions setting). Some event types run the *head*
  branch's workflow file, so unreviewed fork YAML must never execute.
- **Runner group restriction**: visibility `selected` with only adopting
  repos, and `restricted_to_workflows` pinned to
  `d3mlabs/ai-flow/.github/workflows/ai-commands.yml@v1` (jobs defined
  in a reusable workflow are checked against the reusable workflow's
  path/ref — the series tag callers use). An approved malicious fork
  workflow then gets no self-hosted runner. The fleet's `dev deploy
  runners` writes both from its pools file — the group's pins from the
  `workflows:` the group admits, its selection from the pool's `repos:`
  — and refuses a public repo into a group without the pin, as `dev
  runner grant` does for a selection written by hand.
- **CODEOWNERS + required review on the workflow path**: the pin makes
  `ai-commands.yml@v1` the runner group's root of trust, so
  `.github/workflows/**` needs a required human review. PR authors
  can't approve their own PRs but *can* approve bot-authored ones, which
  is exactly the case that matters (a `/build` proposing workflow
  changes must not become runner-trusted on a casual merge). Mirror the
  same entry on your own `.github/workflows/` to guard the caller's
  conditions from quiet loosening.

Rotation note: the App private key transits the runner host in the
token-mint step, so treat a runner-host compromise as an App-key rotation
event.

The mechanics behind each guard — what it protects, and why the approval
policy alone is not the control for self-hosted runners — are in
[docs/security.md](docs/security.md).

## Development

```sh
dev up         # provision the pinned Ruby + install locked gems
dev style      # rubocop
dev typecheck  # gem RBIs current, then sorbet static typecheck
dev test       # run the suite; writes coverage/lcov.info
dev coverage   # every line the branch adds or changes ran under a test
```

CI is exactly these commands (`.github/workflows/ci.yml`), so a check
exists when `dev.yml` defines its verb, and a `dependencies.rb` edit
without `dev deps update` fails CI at the first dev command. The `test`
job runs `dev coverage` after the suite (with a shallow fetch of `main`
for the base), so a PR leaving one added or changed line uncovered turns
`test` red, with the line annotated on the diff; locally the same verb
prints each such line as `path:line`. `/build` passes run both before
they report done.

The runtime dependency surface is deliberately thin: `sorbet-runtime` (the
sigs and sealed hierarchies check at runtime too) plus shell-outs to `gh`,
`git`, and `agent`; everything else is development- or test-only. Tests fake
exactly those subprocess boundaries and exercise everything else for real.

### Releasing and deploying

ai-flow is its own deployment, released and followed the way dev is
([plans#76](https://github.com/d3mlabs/plans/issues/76)). The repo carries
a `VERSION` (semver; the first deployed version is 1.0.0), and `dev.yml`
declares two targets. `ai-flow` is the tool: no `build:` — the checkout is
the stage — and an `archive` packager whose `files:` lists what ships:
`exe/`, `lib/`, `templates/`, `VERSION`, `dependencies.rb`, `deps.lock`,
`Gemfile` and `Gemfile.lock`, at their checkout paths. The list is
positive on purpose: a new top-level directory is a deliberate addition
to the asset, and a forgotten one fails `dev package` or the first run,
loudly. `ai-flow-roles` is the runner roles as data: its builder
(`bin/build_roles.rb`) writes one file per role under `runner_roles:`
into the stage, and the archive packager zips them (below).

```sh
dev release 1.0.0            # tag, package at the tag, attach ai-flow-1.0.0.zip and ai-flow-roles-1.0.0.zip; the head does not move
dev deploy gh --release 1.0.0   # move the series tag v1 (and latest) to that release
dev deploy gh --dry-run      # report the heads as they stand and the candidate
dev build ai-flow-roles      # stage the role files locally (agent.yml, orchestrator.yml)
```

A release is immutable bytes; which one is live is the gh channel's
**head** — the series tag `v<major>` — moved only by `dev deploy gh` from an
immutable release, never by a merge to `main`. Every consumer follows the
same constraint, this major and any minor or patch: an adopter twice, as
`uses: …@v1` in its caller workflow (the shell) and as `gh
"d3mlabs/ai-flow", "^1"` in its `dependencies.rb` (the dispatcher, locked
in `deps.lock` and installed by the job's `dev up`); the runner group's
pin as `…@refs/tags/v1`, written at `dev runner register --role
d3mlabs/ai-flow:agent` from the `VERSION` on this repo's default
branch. Deploying the previous release rolls the shell and
the group pin back at once; an adopter's dispatcher rolls back when it
re-locks. A host records no version of ai-flow.

#### The roles archive

Every release also carries `ai-flow-roles-<version>.zip`: the runner
roles as data, for a fleet repository to pin at a version (`gh
"d3mlabs/ai-flow", "^1", assets: "ai-flow-roles-*.zip"`) instead of
reading them from `dev.yml` at the series tag. The archive holds one
YAML file per role at its root, named for the role — `agent.yml`,
`orchestrator.yml` — each a mapping of exactly three keys:

```yaml
labels:           # what the project's workflows route on
- ai-ask
workflows:        # the project's workflow files a group admitting the role pins
- ".github/workflows/ai-commands.yml"
confined: true    # whether the work step runs as a separate non-admin identity
```

A role file says what the project's jobs need from a runner and nothing
about where the runners sit: the `group:` (and its visibility) a
`runner_roles:` declaration carries in `dev.yml` is a fleet owner's
placement and is not published. `dev build ai-flow-roles` writes the
same files into the local stage; a `dev.yml` declaring no roles, or a
role referenced from another project (`from:`), fails the build.

The released tree ships its manifest and lock, so dev installs it
self-contained: the tree's dependencies are converged into the tree, a
launcher is written per `exe/<name>` under `bin/`, and the tree exports
nothing into any project's environment (how, per ecosystem, is dev's:
[dependencies.md](https://github.com/d3mlabs/dev/blob/HEAD/docs/dependencies.md)).
`exe/ai-flow` selects the tree's gems in-process, by position, so the
dispatcher's children inherit the caller's environment untouched; a source
checkout has no installed gems of its own and runs on the ones `dev up`
installed.

[^brown2020]: Tom B. Brown et al., "Language Models are Few-Shot Learners,"
    *Advances in Neural Information Processing Systems 33* (2020) — the
    demonstration that a frozen-weights model learns tasks from examples in
    its context window, and only for as long as they stay there.
[^minsky1961]: Marvin Minsky, "Steps Toward Artificial Intelligence,"
    *Proceedings of the IRE* 49:1 (1961), which names the credit-assignment
    problem; its temporal form is a central thread of Richard S. Sutton and
    Andrew G. Barto, *Reinforcement Learning: An Introduction*, 2nd ed.
    (MIT Press, 2018).
[^thorndike1911]: Edward L. Thorndike, *Animal Intelligence: Experimental
    Studies* (Macmillan, 1911) — the law of effect: responses followed by
    satisfaction are strengthened, which presupposes knowing *which*
    response to strengthen.
[^mcgaugh2000]: James L. McGaugh, "Memory — a Century of Consolidation,"
    *Science* 287:5451 (2000): new memories are labile and consolidate over
    time. On why the durable store is written *from* the fresh trace rather
    than by re-ingesting raw experience, see James L. McClelland, Bruce L.
    McNaughton, and Randall C. O'Reilly, "Why There Are Complementary
    Learning Systems in the Hippocampus and Neocortex," *Psychological
    Review* 102:3 (1995).
[^tulving1973]: Endel Tulving and Donald M. Thomson, "Encoding Specificity
    and Retrieval Processes in Episodic Memory," *Psychological Review*
    80:5 (1973) — what a memory does for you depends on the retrieval cues
    available when you need it.
[^bjork1992]: Robert A. Bjork and Elizabeth L. Bjork, "A New Theory of
    Disuse and an Old Theory of Stimulus Fluctuation," in *From Learning
    Processes to Cognitive Processes: Essays in Honor of William K. Estes*,
    vol. 2 (Erlbaum, 1992) — retrieval strength decays with disuse, and
    that decay is adaptive, not a defect.
[^meltzoff1977]: Andrew N. Meltzoff and M. Keith Moore, "Imitation of
    Facial and Manual Gestures by Human Neonates," *Science* 198:4312
    (1977); the broader observational-learning framework is Albert Bandura,
    *Social Learning Theory* (Prentice Hall, 1977).
[^schultz1997]: Wolfram Schultz, Peter Dayan, and P. Read Montague, "A
    Neural Substrate of Prediction and Reward," *Science* 275:5306 (1997) —
    midbrain dopamine neurons encode reward-prediction error, the same
    quantity temporal-difference learning formalizes.
[^tomasello1999]: Michael Tomasello, *The Cultural Origins of Human
    Cognition* (Harvard University Press, 1999) — cumulative culture (the
    "ratchet effect"): knowledge accumulates through transmission and
    selection across individuals, without any individual brain rewiring to
    hold it all.