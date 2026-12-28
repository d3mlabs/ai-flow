---
name: Tech design
about: A project plan born at brief stage — fill in the Tech design section once accepted.
---
<!-- mirrored from dev share/plan-templates/tech-design.md — do not hand-edit; run `dev plan init` to update -->

## Problem / Opportunity

What is the current situation, and what problem or opportunity does it present?
Why now? Include just enough history for a newcomer to follow. For a leaf under
a plan, one paragraph: the goal, and what exists when this is done.

## Why is this worth solving?

What changes if this succeeds, and for whom? A plan with a parent that adds no
reason of its own says so in one line, or links the parent's anchor.

## Why shouldn't you do this?

Steelman the case against: risks, costs, and what this could break or crowd out.
A plan with a parent that adds no risk of its own says so in one line.

## Success criteria

How do we know the project is done, and how do we measure that it worked?
Testable for this plan alone; a PR that closes a leaf quotes them.

## Tripwires

What observations would make us pause, correct course, or reset the project —
and what we'll do when one trips. Only those local to this plan.

## Team

Champion:
Contributors:
Stakeholders:

## Implementation plan

High-level milestones with timelines. The technical "how" belongs in the tech
design below; decomposition into buildable subtasks happens later via /split.
Never a checklist of deliverables: the Provides list under Scope is those, and
the sub-issues are the checklist once the plan is split. Empty for a leaf.

## Tech design

Filled in once the project is accepted and resources are allocated. Empty
sections below mean this plan is still at the brief stage.

### TL;DR

A few lines describing the recommended solution.

### Background

What does a reader need to know to understand the solutions proposed? Current
architecture, constraints, relevant user flows. A high-level design paragraph
and an overall system diagram (mermaid) usually pay for themselves. Skip
anything the brief sections above already cover. A plan with a parent links
the parent's and related plans' section anchors, plus the two sentences a
newcomer needs; never a copy.

### Scope

One template at every level: a root plan, a node under it and a sub-plan fill
the same four subsections. Their headings are fixed — `dev plan graph --check`
and `dev plan build-node` read them by name. A body without them is opaque: it
builds and orders by edge, but nothing can consume it by name.

#### In

What this plan changes.

#### Out

What it leaves to others, by title and ref: for a node, the siblings that
touch nearby; for a scope deferred on purpose, the issue that holds it.

#### Provides

The contracts this plan exposes to anything that consumes it, one per line as
`` `name` — what it is ``. An entry names something a consumer pins, calls,
runs or reads at a release: a type, a signature, a CLI verb or flag, a target,
a file schema, a config key, an event, a behaviour, a release. The state of
another document is never one — an edit to another plan is an `### Amends`
entry below. The backticked name is the identity `graph --check` matches: a
Consumes across a `blocked_by` edge names it, and after a split a child
realizes its root's entry by carrying the same name. The name is the entry's
*leading* code span, followed by the dash — an entry that starts any other
way (prose first, the code span further in) has no name and is one check
failure naming the line. For a root plan the list is its deliverables and the
split's acceptance test.

#### Consumes

What this plan takes from other issues, as `` `name` — <ref> ``: each name a
Provides entry of the issue it names, each issue a `blocked_by` edge of this
one; the same leading-code-span grammar as Provides. A plan that stands alone
writes "Nothing".

### Amends

Optional. One entry per edit this plan made to another plan's body, as
`<plan> § <anchor> — <what changed> (done <date>)`. The edit is made through
`dev plan` (pull, edit, push) when this plan is written, never as a node of
it: a plan's body is read by every node of that plan when it is dispatched,
so whatever writes the body precedes them all, and only authoring does.
Delete the heading when this plan amends nothing.

### Key decisions

The most important section. Most projects have a few decisions that are hard
to change and need alignment. One subsection per decision; under it, the
recommendation plus one Rejected entry for every alternative seriously
considered — with the trade-offs that decided it. Only decisions made here; a
parent's are cited by anchor. Repeat the pattern; delete what does not apply.

#### Decision: <name>

**Recommendation: <solution A>** — why it wins over the alternatives.

**Rejected: <solution B>** — why not, and what it would have bought.

**Rejected: <solution C>** — one entry per alternative considered.

### Rollout

Who has to do what, where, when this lands. A change to a lock-digest input,
a runner contract, a shipped workflow file, or a host-layer convention is one
adopters must act on, and this plan is where that is known first. Answer each:

- What adopters (repos, hosts, runners) have to do when this lands, and the
  command that does it.
- What breaks for an adopter that does nothing, and how they find out — the
  message they see.
- Order: does dev release first, or the adopter PR? Which adopter PRs ship
  with this (link them).
- Retired spellings: every spelling this plan deprecates — the spelling, its
  replacement, the release that deprecates it, and the first release that may
  remove it (the next one). A plan that retires nothing writes "none".
- Release: the plan's release node, and the `## [Unreleased]` entries the plan
  adds to `CHANGELOG.md` — the bucket and one line each. A plan that ships
  nothing writes "none".

Guidance for the author, in the order the answers come; delete it once they
are written:

1. **Order is a release question, not a merge question.** Every checkout
   runs the released dev, not `main`, and a `dev.yml` or lock is read by
   devs older than the key it just gained — on every host between a release
   and its `dev up`. Say what must be *released* before an adopter can move
   without breaking, and what an adopter on the previous release sees in
   between: a no-op, a warning, or a refusal naming the fix. "Nothing —
   fully backward compatible" is a valid answer; write it out rather than
   leaving the section empty.
2. **A human step is a step.** A release gate, an "every adopter done"
   check, a secret, a repository setting, an App install: each is its own
   subtask, never a sentence inside another one. `/split` then proposes it
   `manual: true`, and `/build --split` holds its dependents until a human
   closes it ([ai-flow `manual:`](https://github.com/d3mlabs/ai-flow/blob/HEAD/docs/commands.md)).
3. **The usual shape** for a change to an artifact every checkout carries
   (the lock, `dev.yml`, a host-layer file):
   1. the feature — reads the old shape, writes the new; the old spelling
      stays one release as an alias, recorded under `### Deprecated` in
      `CHANGELOG.md` with its replacement;
   2. release *(human)*;
   3. one sub-issue per adopter, mergeable in any order;
   4. all adopters done *(human)*;
   5. the cleanup — deletes the alias in a release after the one whose
      `### Deprecated` entry named it, and records it under `### Removed`
      in `CHANGELOG.md`. The reader is closed over its keys, so an old key
      is refused by the reader's generic unknown-key refusal; no by-name
      refusal is written for a key. A by-name refusal exists only for a
      retired *value* a closed reader cannot catch, and only where nothing
      legitimate can spell it afterwards; where something can, say where
      the un-migrated case surfaces instead.

   Example: the root group rename `group: app` → `project`,
   [dev#778](https://github.com/d3mlabs/dev/issues/778), steps 1–3; its
   cleanup refuses nothing, because `app` is an ordinary group name again
   and an un-relocked lock surfaces as drift naming `dev deps update`.

### Other considerations

Data model, security, performance, observability — anything reviewers should
weigh that is not a key decision.

### Appendix

Links to supporting material: decision log, prior designs, related plans.
