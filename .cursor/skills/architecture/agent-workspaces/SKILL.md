---
name: agent-workspaces
description: >-
  MUST be used when adding or changing a checkout the agent spawns in — a
  new command's workspace, a worktree, a clone, a tmpdir: the spawn
  strategy decides the workspace's form, never the command.
---

# Agent workspaces: the spawn strategy owns the form

A command never chooses the shape of the tree it launches the agent in.
It asks the strategy on the executor — `AgentIsolation#containerized_checkout?`
and `#separate_identity?` — and the answer fixes everything around the
checkout:

- **Host-user / no isolation** — disposable worktrees of the job checkout
  (`Dir.mktmpdir(…, executor.workspace_base)` + `share_workspace` +
  `release_workspace`), or the `PersistentWorkspace` worktree when the repo
  opts in; `dev deps install` equips it.
- **Container** (plans#61) — dev keeps one persistent container per
  checkout path and mounts exactly that tree, so the only tree the agent
  can enter is the slot's `PersistentWorkspace` in its *clone form*: a
  repository of its own at the stable per-slot path (a linked worktree's
  `.git` file points outside the mount), implied without the opt-in,
  shared by `/build` and `/learn` under one lock, equipped with `dev up`.
  Anything else — a second target's clone, the knowledge repo's clone, a
  fresh tmpdir — has no container and is refused with a typed error
  (`Build::UncontainedTargetError`, `Learn::UncontainedRepoError`), never
  spawned host-side.

Wrong: a new command does `Dir.mktmpdir` + `git worktree add` + `@agent.launch`
— it works on the Mac and dies on the box with dev's "not a containerized
checkout" at the spawn. Right: branch on `@executor.isolation&.containerized_checkout?`
first; under the container strategy go through `PersistentWorkspace#acquire(base_ref:)`
(or refuse with a typed error when the tree is not the slot's repo), and let
`release_workspace` decide the group dance from `separate_identity?`.

Depth: docs/architecture.md (*Persistent workspaces → Under the container
strategy*), lib/ai_flow/persistent_workspace.rb (the two forms, the
form-aware health check).

origin: ai-flow#207 — the container strategy's workspace form
date: 2026-12-11
