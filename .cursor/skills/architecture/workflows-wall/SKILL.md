---
name: workflows-wall
description: >-
  MUST be used when a change touches .github/workflows anywhere ai-flow
  writes — why the App cannot push workflow files and what the fallback
  is.
---

# The workflows wall: the App cannot push workflow files

The ai-flow App deliberately lacks the `workflows` permission
(docs/attribution.md). Two reasons:

1. GitHub rejects any App push touching workflow files wholesale — the
   whole push fails, not just the workflow file.
2. A workflow pushed to a branch could execute on `pull_request` events
   before any human merges it — the permission gap is a safety boundary,
   not an oversight.

Consequences, and the pattern to preserve:

- **`Commands::Build` excludes `WorkflowsPatch::DIR` from every commit**
  (`extract_workflows_patch`): the staged workflow diff is captured, then
  unstaged and reverted, and surfaces in the result panel plus a
  `::group::` block in the run log. `WorkflowsPatch` is the one type that
  spells the contract dev reads (dev#1181): the `workflows-patch` label
  (`LABEL`), the `<!-- dev-plan:workflows-patch -->` block (`section`)
  that `dev plan apply-workflows <pr>` applies under an operator's
  credential. `Build#workflows_notes` writes both halves — a label
  without a block or a block without a label is drift. `ResultWriter`
  lands the block outside its `> ` blockquote so the fence reads at line
  start.
- **A rebase re-proposes the branch's own workflow changes.** Every
  rewritten commit is the App's push, so `withhold_carried_workflows`
  strips the directory from the rebased commit (diff against the base
  head *after* the rebase, never before) and `workflow_commits` credits
  the commits that carried it — a human who applied an earlier patch is
  named, not the agent.
- **Caller-workflow rollout is human work by construction.** Changes to
  adopting repos' `.github/workflows/ai-commands.yml` callers (new event
  types, filters, labels) ride a human-pushed credential — plan for a
  manual rollout step whenever the reusable workflow's interface grows.
- **Callers pin the series tag, never a branch.** An adopter reads one
  head twice — `uses: …@v1` in its caller workflow and `gh
  "d3mlabs/ai-flow", "^1"` in its `dependencies.rb` — and `dev deploy gh`
  moves `v1` only from an immutable release. The reusable workflow is a
  shell (checkout → `dev up` → `dev runner status --check` → `ai-flow
  dispatch`) whose contract holds across the major, so the two never
  split within it; `ai-flow adopt` is what keeps the two lines agreeing,
  and a major bump is an edit to both. A caller at `@main` would run
  tomorrow's YAML against today's locked dispatcher.

Wrong: teaching /build to commit workflow files when the diff "looks
safe", or letting a rebase carry a human's workflow commit because a
human wrote it. Right: keep the exclusion absolute; the labelled, marked
patch block is the only channel.

Depth: docs/attribution.md (App permissions), lib/ai_flow/workflows_patch.rb
(the contract), lib/ai_flow/commands/build.rb (`extract_workflows_patch`,
`withhold_carried_workflows`, `workflows_notes`).

origin: seeded by ai-flow#13; callers moved from `@main` to the series
tag by ai-flow#186; label, marker and rebase attribution by ai-flow#268
date: 2026-11-25
