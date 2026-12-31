# The plan lifecycle

The end-to-end narrative: how a plan travels from a Cursor session to
merged PRs, and which command moves it at each step. Per-command semantics,
flags, and refusal messages live in [commands.md](commands.md); internals
in [architecture.md](architecture.md).

## The shape of the system

An issue is the canonical plan. The local plan file
(`.cursor/plans/*.plan.md`) is a transient working copy synced by
`dev plan` ([d3mlabs/dev](https://github.com/d3mlabs/dev)); the plan's
nodes — its sub-issues, and the sub-plans among them — are its
decomposition; PRs are the plan's output. dev owns every transition of a
plan: `dev plan split` decomposes it, `dev plan graph` derives what each
node's state is and checks the plan's contracts, `dev plan build`
dispatches the nodes and drives them to a tally. The slash commands are
the remote controls over those verbs: `/split` is `dev plan split`, and
`/ask`, `/edit` and `/build` on a PR run an agent pass through `dev
agent run` — all without leaving GitHub. Driving is not a command: a
plan is driven by the identity it is assigned to, and assigning
`@d3mlabs-buildhost` hands it to the org's relays; `/build` on an issue
answers with that assignment and builds nothing.

```mermaid
stateDiagram-v2
    direction LR
    authoring: Authoring in Cursor
    canonical: Canonical plan issue
    staged: Staged split
    held: Nodes, held
    building: Nodes building, PRs in flight
    closed: Plan closed

    authoring --> canonical: dev plan new / link
    canonical --> canonical: /ask, /edit (refine the body; checks run)
    canonical --> staged: /split (stages in the plan's ## Subtasks)
    staged --> staged: human edits the body (dev plan pull / push)
    staged --> held: /split --apply
    held --> building: assign @d3mlabs-buildhost; dev plan build (lifts held, dispatches the subtree)
    building --> held: dev plan hold
    building --> building: /build on a PR (iterate, sweep feedback)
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
   whenever local editing is more comfortable. Every `/edit` on an issue
   ends by running `dev plan graph <ref> --check` and renders its
   findings on the result comment and the job summary, so a body edit
   that breaks one of the plan's contracts is seen where it was made.
4. **Split.** `/split` runs `dev plan split <ref>`: the agent proposes
   the decomposition from the plan's body and dev stages it in the plan's
   own `## Subtasks` section, one line per node, where the team reads it
   on the issue; the reply links the issue and lists the section. `/split
   --apply` runs `dev plan split <ref> --apply`: the staged nodes are
   created as sub-issues with their `blocked_by` edges, a human's step is
   labelled `manual` and assigned to the champion, the section becomes
   the map of slugs to issues, and the checks run on the result. What a
   node's body carries, how a re-run reconciles and what each label means
   are dev's contract.
5. **Hold, until the first build.** A plan is `held` from its creation:
   its nodes exist, nothing dispatches. `dev plan build <n>` lifts the
   `held` label as it starts and `dev plan resume <n>` lifts it alone;
   `dev plan hold <n>` pauses it again. `/build` on the plan lifts
   nothing (next step). `dev plan graph <n>` shows a held node or
   sub-plan as ⏸️, and a node blocked by one as ⛔ `held by owner/repo#n`.
6. **Hand the plan to its driver.** A plan is driven by the identity it
   is assigned to ([plans#139](https://github.com/d3mlabs/plans/issues/139#key-decisions),
   *the driver is the assignee*): assign `@d3mlabs-buildhost`, the org's
   build user — in the web UI, with `gh issue edit <n> --add-assignee
   d3mlabs-buildhost`, or through `dev plan open` — and a relay of the
   org's, a `dev plan build` driving as that identity, drives it: the
   plan's **subtree** — every node under it, sub-plans included — and
   nothing above it, dev deriving the graph, dispatching what is ready as
   one job per node on the node's own repo's runners and stacking each
   dependent's PR on its dependencies' heads. Assign yourself instead and
   your laptop's `dev plan build <n>` or `dev plan open <n>` drives it;
   an unassigned plan is not driven. `/build` on the plan builds nothing
   and answers with the assignment to make — `assign @d3mlabs-buildhost
   to drive this plan` — in place on the command comment, writing nothing
   else ([commands.md](commands.md#on-an-issue--the-assignment-to-make)).
   The build's checks, its `--reach` into other plans and its tally are
   dev's: `dev plan build --help` and the dev-plan skill.
7. **Iterate.** On each PR, review feedback accumulates as threads and
   comments; `/build` on the PR sweeps and addresses it, replying in each
   thread with its disposition and the commit link. Humans resolve threads
   and merge.
8. **Close.** Merged PRs carry `Closes owner/repo#n`, so nodes and
   eventually the plan close from the merge record.

## Body conventions

Everything ai-flow reads from or writes into issue and PR bodies, in one
place. The body is the spec: a node's job reads the issue's body and
nothing posted under it, so issue comments are not context and a
correction is a body edit, never a comment.

| Convention | Where | Written by | Read by |
|---|---|---|---|
| `Target repos: owner/a, owner/b` | plan body | human (or `dev plan new --org` scaffold) | `dev plan split` and `dev plan build` (where a node's work lands) |
| `Champion: login` (under `## Team`) | plan body | human (plan template) | `dev plan split` (the assignee of a `manual` node) |
| `## Subtasks` under `<!-- dev-plan:subtasks staged \| applied -->` | plan body | `dev plan split` (the staged proposal, one line per node; the map of slugs to issues once applied) | `dev plan split --apply` and its re-runs; `dev plan graph --check` (a staged section fails until applied); `/split`'s reply |
| `<!-- ai-flow:build #n base:<sha> -->` | PR body | `dev plan build-node`, opening the PR (the sha on a stacked build: the dependency head the branch was cut from); `/build` on the PR rewrites the sha with the base head after each rebase | Projects automation, humans; `/build` on the PR (the sha is its rebases' fork point) |

The decomposition's edges are not in any body. They are GitHub facts dev
writes at apply and reads at build — the sub-issue relationship, the
*blocked by* edge, the `held` and `manual` labels, the assignee —
derived into a graph by `dev plan graph` and rendered by the panel and by
`dev plan pull`; the `## Subtasks` map names the nodes, nothing more.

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
