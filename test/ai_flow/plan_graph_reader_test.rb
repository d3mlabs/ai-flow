# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "support/fakes"
require "json"

transform!(RSpock::AST::Transformation)
class AiFlow::PlanGraphReaderTest < Minitest::Test
  GRAPH = JSON.generate(
    "schema" => "dev-plan-graph/1", "plan" => "d3mlabs/plans#104",
    "nodes" => [{ "ref" => "d3mlabs/ai-flow#255", "plan" => "d3mlabs/plans#104", "state" => "ready", "glyph" => "🟢" }],
    "checks" => [{ "level" => "failure", "ref" => "d3mlabs/ai-flow#255", "message" => "body lacks Provides" }],
  )

  test "the snapshot runs `dev plan graph <ref> --json` in the workdir with the flags asked for: #{name}" do
    Given "an executor canning the graph"
    executor = FakeDevExecutor.new(graph: GRAPH)
    reader = AiFlow::PlanGraphReader.new(executor: executor, workdir: "/work")

    When "reading"
    graph = reader.snapshot("d3mlabs/plans#104", deep: deep, check: check)

    Then
    executor.captured_commands == [argv]
    executor.captures.first.chdir == "/work"
    graph.plan == "d3mlabs/plans#104"

    Where
    name        | deep  | check | argv
    "bare"      | false | false | "dev plan graph d3mlabs/plans#104 --json"
    "deep"      | true  | false | "dev plan graph d3mlabs/plans#104 --json --deep"
    "checked"   | false | true  | "dev plan graph d3mlabs/plans#104 --json --check"
    "both"      | true  | true  | "dev plan graph d3mlabs/plans#104 --json --deep --check"
  end

  test "a failing exit with a graph on stdout still reads — the checks carry the verdict" do
    Given "dev refusing on a check failure, the graph printed regardless"
    executor = FakeDevExecutor.new(graph: GRAPH, graph_ok: false, graph_err: "dev: d3mlabs/plans#104: 1 check failure\n")

    When "reading with --check"
    graph = AiFlow::PlanGraphReader.new(executor: executor, workdir: "/work").snapshot("d3mlabs/plans#104", check: true)

    Then
    graph.failures.map(&:to_line) == ["d3mlabs/ai-flow#255 body lacks Provides"]

    Cleanup
    nil
  end

  test "no graph on stdout is a ReadError carrying dev's stderr, or the schema complaint when dev said nothing" do
    Given "an older dev without the verb, and a dev that printed nothing"
    verbless = FakeDevExecutor.new(graph: "dev: Command 'plan graph' not found\n", graph_ok: true)
    silent = FakeDevExecutor.new(graph: "", graph_ok: false, graph_err: "dev: d3mlabs/plans#104: not an issue\n")

    When "reading from each"
    verbless_error = assert_raises(AiFlow::PlanGraphReader::ReadError) do
      AiFlow::PlanGraphReader.new(executor: verbless, workdir: "/work").snapshot("d3mlabs/plans#104")
    end
    silent_error = assert_raises(AiFlow::PlanGraphReader::ReadError) do
      AiFlow::PlanGraphReader.new(executor: silent, workdir: "/work").snapshot("d3mlabs/plans#104")
    end

    Then
    verbless_error.message.start_with?("`dev plan graph d3mlabs/plans#104 --json` printed no graph: not JSON")
    silent_error.message == "`dev plan graph d3mlabs/plans#104 --json` failed: dev: d3mlabs/plans#104: not an issue"

    Cleanup
    nil
  end
end
