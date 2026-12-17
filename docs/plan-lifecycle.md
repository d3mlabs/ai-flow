# The plan lifecycle

The end-to-end narrative: how a plan travels from a Cursor session to
merged PRs, and which command moves it at each step. Per-command semantics,
flags, and refusal messages live in [commands.md](commands.md); internals
in [architecture.md](architecture.md).

## The shape of the system

An issue is the canonical plan. The local plan file
(`.cursor/plans/*.plan.md`) is a transient working copy synced by
`dev plan` ([d3mlabs/dev](https://github.com/d3mlabs/dev)); sub-issues are
the plan's decomposition; PRs are the plan's output. The slash commands are
the remote controls that move a plan between those states without leaving
GitHub.

```mermaid
stateDiagram-v2
    direction LR
    authoring: Authoring in Cursor
    canonical: Canonical plan issue
    staged: Staged Subtasks spec
    decomposed: Sub-issues (applied)
    building: PRs in flight
    closed: Plan closed

    authoring --> canonical: dev plan new / link
    canonical --> canonical: /ask, /edit (refine the body)
    canonical --> staged: /split --dry
    staged --> staged: human edits the yaml spec
    staged --> decomposed: /split --apply
    canonical --> decomposed: /split (bare, one shot)
    canonical --> building: /build (simple plan, one PR)
    decomposed --> building: /build --split (waves) or per-sub-issue /build
    building --> building: /build on the PR (iterate, sweep feedback)
    building --> closed: PRs merge, Closes owner/repo#n
```

## Step by step

1. **Author in Cursor.** The plan takes shape as a local plan file during a
   planning conversation.
2. **Canonize.** `dev plan new` (start remote-first) or `dev plan link`
   (push an existing file) makes the GitHub issue the single source of
   truth. Repo-local plans live on the repo they concern; org plans
   (meta-plans orchestrating consistency across org areas) live on the org
   plans repo via `--org`. A `Target repos:` line declares intended scope
   for multi-repo plans — optional everywhere, and worth adding whenever
   the plan's work lands outside its own repo.
3. **Refine remotely.** `/ask` and `/edit` on the issue (or from anyone
   reviewing it) evolve the body; `dev plan pull` brings it back to Cursor
   whenever local editing is more comfortable.
4. **Split, in two phases.** `/split --dry` stages the proposal as an
   editable `## Subtasks` yaml section in the plan body — title-only
   entries (the plan is the spec; sub-issues are thin tracking shards of
   it) with routing per-subtask (`repo:`), dependency indices, `existing:`
   adoptions, and Ruby-suggested `# possible match:` comments. The
   proposal is read from the implementation table and the Tech design's
   Rollout section: an act the Rollout names that no row carries is staged
   too (`manual: true` for a human's), or listed on the panel as *named in
   Rollout, not staged*. The human
   reviews and edits the section like any other body content (it
   round-trips through `dev plan pull/push`). `/split --apply` executes
   exactly what the section says — no agent, no drift between what was
   reviewed and what runs. Bare `/split` does both in one shot when staging
   review isn't needed. At apply, canonicity transfers to the sub-issues
   (created with thin `Part of owner/repo#n.` bodies — add bespoke context
   directly on a sub-issue, it survives later reconciliations), each
   `depends_on` becomes a native *blocked by* edge, each `manual:` entry is
   assigned to the plan's champion, and the section is deleted. The
   sub-issues panel is the record from here on; `dev plan pull` renders it
   into the local file as a read-only section.
5. **Build.** Either `/build` on the plan for one whole-plan PR (the
   simple-plan path stays first-class — splitting is a scoping choice for
   blast radius and reviewability, never an obligation), `/build` on
   individual sub-issues (the prompt reconstructs the subtask's scope: the
   parent plan body rides along and sibling titles are fenced out of
   scope), or `/build --split` on the parent to orchestrate all of them in
   dependency waves with a live checklist. Nodes the orchestrator does not
   drive (intended-repo fallbacks, human-held steps) are listed with their
   reason and their dependents reported blocked.
6. **Iterate.** On each PR, review feedback accumulates as threads and
   comments; `/build` on the PR sweeps and addresses it, replying in each
   thread with its disposition and the commit link. Humans resolve threads
   and merge.
7. **Close.** Merged PRs carry `Closes owner/repo#n`, so sub-issues and
   eventually the plan close from the merge record.

## Body conventions

Everything ai-flow reads from or writes into issue bodies, in one place:

| Convention | Where | Written by | Read by |
|---|---|---|---|
| `Target repos: owner/a, owner/b` | plan body | human (or `dev plan new --org` scaffold) | `/split` (narrows the repo menu), `/build` on an issue (every entry gets a checkout and, when changed, a PR; the first is the primary — working directory, learning capture, the `Closes` PR) |
| `Champion: login` (under `## Team`) | plan body | human (plan template) | `/split --apply` (the assignee of a `manual:` entry) |
| `## Subtasks` + fenced yaml spec | plan body | `/split --dry` | human (edit freely), `/split --apply` (executes it, then deletes the section), `/build` (refuses while staged) |
| `existing: owner/repo#n` | spec entry | agent or human | `/split --apply` (adopt parentless / reference parented, never create) |
| `# possible match: owner/repo#n "title"` | spec entry | `/split --dry` (deterministic title search) | human — promote into `existing:` or delete |
| `manual: true` | spec entry | agent or human | `/split --apply` (assigns the champion) |
| `Part of owner/repo#n.` | sub-issue body | `/split` at apply (thin templated body) | humans — decoration only; `/build` locates the parent via the native sub-issue relationship, not prose |
| `Intended repo: owner/repo` | sub-issue body | `/split` fallback (App not installed on the target) | `/build --split` (skips the node), humans (install the App there, re-run `/split`) |
| `<!-- ai-flow:build #n base:<sha> -->` | PR body | `/build` (the sha on a stacked build: the dependency head the branch was cut from; rewritten with the base head after each `/build` rebase) | Projects automation, humans; `/build` on the PR (the sha is its rebases' fork point) |

After apply, the decomposition is not in any body. It is three GitHub
facts, read at run time and rendered where needed:

| Fact | Written by | Read by |
|---|---|---|
| Sub-issue relationship | `/split --apply` (create, adopt) | `/build` (the parent is the spec), `/build --split` (the set to drive), `dev plan pull` (the render) |
| *Blocked by* edge | `/split --apply` (one per `depends_on`), `/build --split` (the integration issue's) | `/build --split` (wave ordering; an open out-of-set blocker holds its dependents), `dev plan pull` |
| Assignee | `/split --apply` (the champion, for `manual:`), humans | `/build --split` (a held sub-issue is a human's step), the sub-issues panel, `dev plan pull` |

## Where commands run — adoption vs. routing

Receiving sub-issues needs only the ai-flow App installation on a repo;
**running** commands on a repo's own issues additionally needs the caller
workflow and runner access. Non-adopted repos are therefore valid routing
targets for tracking, driven from the parent plan.

**ai-flow itself deliberately does not adopt its own commands**: the
product repo stays command-free so it remains easy to reason about (no
reusable-workflow-plus-caller in one repo, no self-triggering surface).
ai-flow's own plans live on the org plans repo with
`Target repos: d3mlabs/ai-flow`; sub-issues route into ai-flow for tracking
and are driven from the parent.
