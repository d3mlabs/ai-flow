# typed: true
# frozen_string_literal: true

require "test_helper"
require "json"

transform!(RSpock::AST::Transformation)
class AiFlow::PlanPanelTest < Minitest::Test
  PLAN = "d3mlabs/plans#104"
  SUB_PLAN = "d3mlabs/dev#1105"

  def row(ref, plan: PLAN, state:, glyph:, blocked_by: [], reason: nil, pr: nil, run: nil, sub_plan: false,
    external: false, manual: false)
    {
      "ref" => ref, "title" => "Node #{ref}", "plan" => plan, "state" => state, "glyph" => glyph,
      "reason" => reason, "manual" => manual, "sub_plan" => sub_plan, "external" => external,
      "blocked_by" => blocked_by, "pr" => pr, "run" => run
    }
  end

  def graph(plan: PLAN, rows:, checks: [])
    AiFlow::PlanGraph.parse(JSON.generate("schema" => "dev-plan-graph/1", "plan" => plan, "nodes" => rows, "checks" => checks))
  end

  def render(graph)
    AiFlow::PlanPanel.new(graph: graph).render
  end

  test "a blocker outside the plan is labelled with its plan; one inside is not; a built blocker blocks nothing" do
    Given "a node blocked by an external issue, a sibling, and a built sibling"
    panel = render(graph(rows: [
      row("d3mlabs/ai-flow#251", state: "done", glyph: "✅", pr: "https://github.com/d3mlabs/ai-flow/pull/290"),
      row("d3mlabs/ai-flow#255", state: "ready", glyph: "🟢"),
      row("d3mlabs/ai-flow#256", state: "blocked", glyph: "⛔",
        blocked_by: ["d3mlabs/ai-flow#252", "d3mlabs/ai-flow#255", "d3mlabs/ai-flow#251"],
        reason: "blocked by d3mlabs/ai-flow#252 (open), d3mlabs/ai-flow#255 (ready)"),
      row("d3mlabs/ai-flow#252", plan: "d3mlabs/plans#105", state: "ready", glyph: "🟢", external: true),
    ]))

    Expect "the external blocker names its plan, the internal one does not, the built one is omitted, the external is no row"
    panel.end_with?("- ⛔ – d3mlabs/ai-flow#256\n  - blocked by d3mlabs/ai-flow#252 (d3mlabs/plans#105)\n  - blocked by d3mlabs/ai-flow#255")
    !panel.include?("blocked by d3mlabs/ai-flow#251")
    !panel.include?("- 🟢 – d3mlabs/ai-flow#252")
    panel.include?("- ✅ – d3mlabs/ai-flow#251 – [PR](https://github.com/d3mlabs/ai-flow/pull/290)")
  end

  test "a held node says `/build` lifts it, and a node blocked by a held one says held by" do
    Given "a held sub-plan and a node waiting on it"
    panel = render(graph(rows: [
      row(SUB_PLAN, state: "held", glyph: "⏸️", reason: "held", sub_plan: true),
      row("d3mlabs/ai-flow#260", state: "blocked", glyph: "⛔", blocked_by: [SUB_PLAN], reason: "blocked by #{SUB_PLAN} (held)"),
    ]))

    Expect
    panel.include?("- ⏸️ – #{SUB_PLAN}\n  - held — `/build` lifts it\n")
    panel.include?("- ⛔ – d3mlabs/ai-flow#260\n  - held by #{SUB_PLAN}")
    panel.start_with?("⚠️ **/build** — #{PLAN} · 2 nodes · blocked 2")
  end

  test "a sub-plan's descendants nest under its row, read from their `plan` field" do
    Given "a root's deep graph"
    panel = render(graph(rows: [
      row("d3mlabs/ai-flow#255", state: "ready", glyph: "🟢"),
      row(SUB_PLAN, state: "done", glyph: "✅", sub_plan: true),
      row("d3mlabs/dev#1106", plan: SUB_PLAN, state: "done", glyph: "✅", pr: "https://github.com/d3mlabs/dev/pull/1110"),
      row("d3mlabs/dev#1107", plan: SUB_PLAN, state: "done", glyph: "✅"),
    ]))

    Expect "the sub-plan row, its descendants indented beneath it, and the count over every member"
    panel.include?(<<~ROWS.chomp)
      - 🟢 – d3mlabs/ai-flow#255
      - ✅ – #{SUB_PLAN}
        - ✅ – d3mlabs/dev#1106 – [PR](https://github.com/d3mlabs/dev/pull/1110)
        - ✅ – d3mlabs/dev#1107
    ROWS
    panel.start_with?("🔄 **/build** — #{PLAN} · 4 nodes · built 3 · processing 1")
  end

  test "a leaf's graph renders one row — the leaf ⏳ with its run link — whatever its plan" do
    Given "a dispatched leaf and its external blocker"
    leaf = graph(plan: "d3mlabs/ai-flow#255", rows: [
      row("d3mlabs/ai-flow#255", state: "running", glyph: "⏳", run: "https://github.com/d3mlabs/ai-flow/actions/runs/9"),
      row("d3mlabs/ai-flow#252", plan: "d3mlabs/plans#105", state: "done", glyph: "✅", external: true),
    ])

    Expect
    render(leaf) == <<~PANEL.chomp
      🔄 **/build** — d3mlabs/ai-flow#255 · 1 node · processing 1

      - ⏳ – d3mlabs/ai-flow#255 – ⚙️ [workflow run](https://github.com/d3mlabs/ai-flow/actions/runs/9)
    PANEL
  end

  test "the headline names the nodes that need a human and turns ✅ once the tally is in and nothing is outstanding" do
    Given "a failed node, a manual step, and a tally"
    finished = graph(rows: [
      row("d3mlabs/ai-flow#255", state: "built", glyph: "✅"),
      row("d3mlabs/ai-flow#256", state: "failed", glyph: "❌", reason: "run failed: tests red"),
      row("d3mlabs/ai-flow#257", state: "manual", glyph: "🧑", manual: true),
    ])
    done = graph(rows: [row("d3mlabs/ai-flow#255", state: "built", glyph: "✅")])
    done.apply("event" => "tally", "plan" => PLAN, "built" => ["d3mlabs/ai-flow#255"], "failed" => [])

    Expect
    render(finished).start_with?("⚠️ **/build** — #{PLAN} · 3 nodes · built 1 · needs you 2 (d3mlabs/ai-flow#256, d3mlabs/ai-flow#257)")
    render(finished).include?("- ❌ – d3mlabs/ai-flow#256\n  - run failed: tests red\n")
    render(finished).include?("- 🧑 – d3mlabs/ai-flow#257\n  - a human's step; close it when done")
    render(done) == "✅ **/build** — #{PLAN} · 1 node · built 1\n\n- ✅ – d3mlabs/ai-flow#255"
  end

  test "notices from the checks render above the rows; failures never reach the panel (the build refused first)" do
    Given "a graph with a notice"
    panel = render(graph(
      rows: [row("d3mlabs/ai-flow#255", state: "ready", glyph: "🟢")],
      checks: [{ "level" => "notice", "ref" => "d3mlabs/ai-flow#255", "message" => "waits on d3mlabs/ai-flow#252 outside the plan" }],
    ))

    Expect
    panel.include?("Notices from `dev plan graph --check`:\n- d3mlabs/ai-flow#255 waits on d3mlabs/ai-flow#252 outside the plan\n\n- 🟢")
  end

  test "the renderer keeps nothing across renders: the same graph renders the same, and a change renders the change" do
    Given "a graph rendered twice around a dispatch"
    g = graph(rows: [row("d3mlabs/ai-flow#255", state: "ready", glyph: "🟢")])
    panel = AiFlow::PlanPanel.new(graph: g)
    first = panel.render
    g.apply("event" => "dispatch", "ref" => "d3mlabs/ai-flow#255", "run" => "https://github.com/d3mlabs/ai-flow/actions/runs/9")

    Expect
    first == panel.render.sub(/⏳ – d3mlabs\/ai-flow#255 – ⚙️ \[workflow run\]\([^)]+\)/, "🟢 – d3mlabs/ai-flow#255")
    panel.render.include?("- ⏳ – d3mlabs/ai-flow#255 – ⚙️ [workflow run](https://github.com/d3mlabs/ai-flow/actions/runs/9)")
  end
end
