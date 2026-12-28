---
name: panel-tallies-every-write
description: >-
  MUST be used when a command gains a new GitHub write at apply time (an
  edge, an assignee, a relationship, a label) or when designing a result
  panel — the panel is the run's only observability, so every class of
  write it owns is tallied there, zero included.
---

# The panel tallies every write a command owns

A run in the GitHub zone leaves one human-facing record: the result panel.
Every class of fact a command writes is tallied on it — count, including
zero — so a run that never attempted a write renders differently from one
that made it; an attempt the run skipped is a warning, not an absent
line. Add the tally in the same change that adds the write: a write
reported only when it fails is invisible when it is never tried.

```ruby
# WRONG: the refusal is a warning, the attempt is unreported — a
# dispatcher that records no edge at all renders a clean success panel.
rescue GitHub::Error => e
  report.warnings << "could not record #{ref.ref} as blocked by #{dep.ref}"
end

# RIGHT: every outcome is counted and the panel ends with the tally; a
# spec with dependencies and nothing recorded or present is a warning.
report.edges.recorded += 1
# …
lines << "edges: #{edges.recorded} recorded, #{edges.present} already present, #{edges.refused} refused"
```

The shape recurs: the `/build` outcome trailer exists so a crashed child
reads differently from one still running (ai-flow#115); the `Intended
repo:` warning exists so a reroute is never silent; the edges line exists
because nineteen unrecorded edges once read as success (ai-flow#234).

learned-from: ai-flow#234 — plans#95's `/split --apply` on a dispatcher
pinned before edge recording created every sub-issue, recorded no
`blocked_by` edge, and rendered the same panel as a full success.
date: 2026-12-15
