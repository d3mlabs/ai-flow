# typed: true
# frozen_string_literal: true

require "test_helper"
require "support/fakes"
require "json"
require "tmpdir"
require "fileutils"

transform!(RSpock::AST::Transformation)
class AiFlow::PlanChecksTest < Minitest::Test
  def graph_json(checks)
    JSON.generate("schema" => "dev-plan-graph/1", "plan" => "d3mlabs/plans#104", "nodes" => [], "checks" => checks)
  end

  FINDINGS = [
    { "level" => "notice", "ref" => "d3mlabs/ai-flow#256", "message" => "waits on d3mlabs/ai-flow#252 outside the plan" },
    { "level" => "failure", "ref" => "d3mlabs/ai-flow#255", "message" => "body lacks Provides" },
  ].freeze

  test "the report runs the checks once, renders failures before notices, and writes the same section to the job summary" do
    Given "a summary file and findings of both levels"
    dir = Dir.mktmpdir("ai-flow-checks-test-")
    summary = File.join(dir, "summary.md")
    File.write(summary, "earlier\n")
    executor = FakeDevExecutor.new(graph: graph_json(FINDINGS), graph_ok: false)
    checks = AiFlow::PlanChecks.new(
      reader: AiFlow::PlanGraphReader.new(executor: executor, workdir: dir), summary_path: summary,
    )

    When "reporting"
    section = checks.report("d3mlabs/plans#104")

    Then "one --check read; the comment section; the summary appended under a heading"
    executor.captured_commands == ["dev plan graph d3mlabs/plans#104 --json --check"]
    section == <<~SECTION.chomp
      **Plan checks (`dev plan graph --check`)**

      - ❌ d3mlabs/ai-flow#255 body lacks Provides
      - ℹ️ d3mlabs/ai-flow#256 waits on d3mlabs/ai-flow#252 outside the plan
    SECTION
    File.read(summary) == "earlier\n### Plan checks (`dev plan graph --check`)\n\n#{section}\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "nothing found renders nothing and leaves the summary alone; no summary path writes nowhere" do
    Given "a clean graph"
    dir = Dir.mktmpdir("ai-flow-checks-test-")
    summary = File.join(dir, "summary.md")
    executor = FakeDevExecutor.new(graph: graph_json([]))
    reader = AiFlow::PlanGraphReader.new(executor: executor, workdir: dir)

    Expect
    AiFlow::PlanChecks.new(reader: reader, summary_path: summary).report("d3mlabs/plans#104") == ""
    !File.exist?(summary)
    AiFlow::PlanChecks.new(reader: reader, summary_path: nil).report("d3mlabs/plans#104") == ""

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a summary path outside a job (nil) still renders the section for the comment" do
    Given "findings and no summary"
    executor = FakeDevExecutor.new(graph: graph_json(FINDINGS.take(1)))
    checks = AiFlow::PlanChecks.new(
      reader: AiFlow::PlanGraphReader.new(executor: executor, workdir: "/work"), summary_path: nil,
    )

    Expect
    checks.report("d3mlabs/plans#104").end_with?("- ℹ️ d3mlabs/ai-flow#256 waits on d3mlabs/ai-flow#252 outside the plan")
  end
end
