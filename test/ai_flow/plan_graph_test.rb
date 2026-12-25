# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "json"

transform!(RSpock::AST::Transformation)
class AiFlow::PlanGraphTest < Minitest::Test
  PLAN = "d3mlabs/plans#104"

  # A root's deep graph as dev prints it: two nodes of the plan, a sub-plan
  # row with one descendant (its `plan` is the sub-plan), and a blocker
  # outside the plan carrying its own plan.
  def graph_json(checks: [])
    JSON.generate(
      "schema" => "dev-plan-graph/1",
      "plan" => PLAN,
      "nodes" => [
        row("d3mlabs/ai-flow#255", state: "ready", glyph: "🟢", blocked_by: []),
        row("d3mlabs/ai-flow#256", state: "blocked", glyph: "⛔", blocked_by: ["d3mlabs/ai-flow#252"],
          reason: "blocked by d3mlabs/ai-flow#252 (open)"),
        row("d3mlabs/dev#1105", state: "done", glyph: "✅", sub_plan: true),
        row("d3mlabs/dev#1106", plan: "d3mlabs/dev#1105", state: "done", glyph: "✅",
          pr: "https://github.com/d3mlabs/dev/pull/1110"),
        row("d3mlabs/ai-flow#252", plan: "d3mlabs/plans#105", state: "ready", glyph: "🟢", external: true),
      ],
      "ready" => ["d3mlabs/ai-flow#255"],
      "critical_path" => [],
      "checks" => checks,
    )
  end

  def row(ref, plan: PLAN, state:, glyph:, blocked_by: [], reason: nil, pr: nil, run: nil, sub_plan: false,
    external: false, manual: false)
    {
      "ref" => ref, "title" => "Node #{ref}", "repo" => ref.split("#").first, "plan" => plan,
      "state" => state, "glyph" => glyph, "reason" => reason, "depth" => 1, "manual" => manual,
      "templated" => true, "sub_plan" => sub_plan, "external" => external, "blocked_by" => blocked_by,
      "pr" => pr, "run" => run, "assignees" => []
    }
  end

  def event(kind, **fields)
    JSON.generate({ "schema" => "dev-plan-build/1", "event" => kind }.merge(fields.transform_keys(&:to_s)))
  end

  test "a graph parses to full refs, externals apart from members, and the leaf test false" do
    When "parsing a root's deep graph"
    graph = AiFlow::PlanGraph.parse(graph_json)

    Then "every ref is the one dev wrote; externals are not members"
    graph.plan == PLAN
    graph.nodes.size == 5
    graph.members.map(&:ref) == ["d3mlabs/ai-flow#255", "d3mlabs/ai-flow#256", "d3mlabs/dev#1105", "d3mlabs/dev#1106"]
    graph.node("d3mlabs/ai-flow#252")&.external == true
    graph.node("d3mlabs/ai-flow#252")&.plan == "d3mlabs/plans#105"
    graph.node("d3mlabs/dev#1105")&.sub_plan == true
    graph.leaf?("d3mlabs/ai-flow#255") == false

    Cleanup
    nil
  end

  test "a leaf's graph — the leaf and its external blockers — is a leaf's" do
    Given "what `dev plan graph <leaf>` prints"
    json = JSON.generate(
      "schema" => "dev-plan-graph/1", "plan" => "d3mlabs/ai-flow#255",
      "nodes" => [
        row("d3mlabs/ai-flow#255", plan: PLAN, state: "ready", glyph: "🟢"),
        row("d3mlabs/ai-flow#252", plan: "d3mlabs/plans#105", state: "ready", glyph: "🟢", external: true),
      ],
      "checks" => [],
    )

    Expect
    AiFlow::PlanGraph.parse(json).leaf?("d3mlabs/ai-flow#255") == true
  end

  test "checks split into failures and notices" do
    Given "a graph with one of each"
    graph = AiFlow::PlanGraph.parse(graph_json(checks: [
      { "level" => "failure", "ref" => "d3mlabs/ai-flow#256", "message" => "body lacks Provides" },
      { "level" => "notice", "ref" => "d3mlabs/ai-flow#256", "message" => "waits on d3mlabs/ai-flow#252 outside the plan" },
    ]))

    Expect
    graph.failures.map(&:to_line) == ["d3mlabs/ai-flow#256 body lacks Provides"]
    graph.notices.map(&:to_line) == ["d3mlabs/ai-flow#256 waits on d3mlabs/ai-flow#252 outside the plan"]
  end

  test "text that is not a graph of the schema is a SchemaError: #{name}" do
    When "parsing it"
    AiFlow::PlanGraph.parse(text)

    Then
    raises AiFlow::PlanGraph::SchemaError

    Where
    name              | text
    "not JSON"        | "dev: Command 'plan graph' not found\n"
    "another schema"  | JSON.generate("schema" => "dev-plan-build/1", "nodes" => [])
    "a JSON array"    | "[]"
  end

  test "a stream line parses to an event of the build schema, anything else to nil" do
    Expect
    AiFlow::PlanGraph.parse_event(event("dispatch", ref: "d3mlabs/ai-flow#255"))&.fetch("ref") == "d3mlabs/ai-flow#255"
    AiFlow::PlanGraph.parse_event("plain text from the driver").nil?
    AiFlow::PlanGraph.parse_event(JSON.generate("schema" => "dev.agent.stream/1", "event" => "start")).nil?
  end

  test "a dispatch marks the node ⏳ running with its run; a state replaces the row's facts; a repeat changes nothing" do
    Given "the snapshot"
    graph = AiFlow::PlanGraph.parse(graph_json)
    node = T.must(graph.node("d3mlabs/ai-flow#255"))

    When "the driver dispatches it, then reports its state"
    dispatched = graph.apply(JSON.parse(event("dispatch", ref: "d3mlabs/ai-flow#255", plan: PLAN, id: "abc",
      run: "https://github.com/d3mlabs/ai-flow/actions/runs/9")))
    stated = graph.apply(JSON.parse(event("state", ref: "d3mlabs/ai-flow#255", plan: PLAN, title: "Node", state: "built",
      glyph: "✅", reason: nil, pr: "https://github.com/d3mlabs/ai-flow/pull/300",
      run: "https://github.com/d3mlabs/ai-flow/actions/runs/9", external: false, sub_plan: false)))
    repeated = graph.apply(JSON.parse(event("state", ref: "d3mlabs/ai-flow#255", plan: PLAN, title: "Node", state: "built",
      glyph: "✅", reason: nil, pr: "https://github.com/d3mlabs/ai-flow/pull/300",
      run: "https://github.com/d3mlabs/ai-flow/actions/runs/9", external: false, sub_plan: false)))

    Then
    dispatched == true
    stated == true
    repeated == false
    node.state == "built"
    node.glyph == "✅"
    node.pr == "https://github.com/d3mlabs/ai-flow/pull/300"
    node.run == "https://github.com/d3mlabs/ai-flow/actions/runs/9"
    node.built? == true

    Cleanup
    nil
  end

  test "a state for a row the snapshot lacked appends it; a dispatch for one does nothing" do
    Given "the snapshot"
    graph = AiFlow::PlanGraph.parse(graph_json)

    Expect
    graph.apply(JSON.parse(event("dispatch", ref: "d3mlabs/ai-flow#999"))) == false
    graph.apply(JSON.parse(event("state", ref: "d3mlabs/ai-flow#999", plan: PLAN, state: "queued", glyph: "⏳"))) == true
    graph.node("d3mlabs/ai-flow#999")&.active? == true
  end

  test "a check event appends a finding; a tally ends the run; an unknown event changes nothing" do
    Given "the snapshot"
    graph = AiFlow::PlanGraph.parse(graph_json)

    Expect
    graph.apply(JSON.parse(event("check", plan: PLAN, level: "notice", ref: "d3mlabs/ai-flow#256", message: "waits outside"))) == true
    graph.notices.size == 1
    graph.apply(JSON.parse(event("tally", plan: PLAN, built: ["d3mlabs/ai-flow#255"], failed: [], busy: [], held: [],
      not_planned: [], manual: []))) == true
    graph.tally&.built == ["d3mlabs/ai-flow#255"]
    graph.tally&.plan == PLAN
    graph.apply(JSON.parse(event("heartbeat"))) == false
  end

  test "a node's predicates follow dev's state names: #{state}" do
    Given "a row in that state"
    node = AiFlow::PlanGraph::Node.from_row(row("d3mlabs/ai-flow#1", state: state, glyph: "x"))

    Expect
    [node.built?, node.active?, node.needs_human?, node.held?, node.blocked?] == flags

    Where
    state         | flags
    "done"        | [true, false, false, false, false]
    "no_changes"  | [true, false, false, false, false]
    "built"       | [true, false, false, false, false]
    "running"     | [false, true, false, false, false]
    "queued"      | [false, true, false, false, false]
    "ready"       | [false, true, false, false, false]
    "failed"      | [false, false, true, false, false]
    "manual"      | [false, false, true, false, false]
    "busy"        | [false, false, true, false, false]
    "placeholder" | [false, false, true, false, false]
    "held"        | [false, false, false, true, false]
    "blocked"     | [false, false, false, false, true]
  end
end
