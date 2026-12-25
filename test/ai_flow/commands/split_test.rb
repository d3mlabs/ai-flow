# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "support/fakes"
require "json"
require "tmpdir"
require "fileutils"

transform!(RSpock::AST::Transformation)
class AiFlow::Commands::SplitTest < Minitest::Test
  REPO = "d3mlabs/demo"
  REF = "d3mlabs/demo#7"

  def graph_json(checks = [])
    JSON.generate("schema" => "dev-plan-graph/1", "plan" => REF, "nodes" => [], "checks" => checks)
  end

  def run_split(executor:, comment: "/split", summary_path: nil, workdir: "/checkout")
    github = FakeGitHub.new
    context = ContextBuilder.issue_comment(number: 7, body: comment)
    segment = AiFlow::CommentParser.new.parse(comment).fetch(0)
    reader = AiFlow::PlanGraphReader.new(executor: executor, workdir: workdir)
    AiFlow::Commands::Split.new(
      context: context, result_writer: AiFlow::ResultWriter.new(github: github), executor: executor, workdir: workdir,
      checks: AiFlow::PlanChecks.new(reader: reader, summary_path: summary_path),
    ).run(segment)
    github
  end

  test "bare /split shells to `dev plan split <ref>` in the checkout and renders its transcript, then the checks" do
    Given "dev's split printing two lines and a graph with one notice"
    executor = FakeDevExecutor.new(
      graph: graph_json([{ "level" => "notice", "ref" => "d3mlabs/demo#8", "message" => "waits on d3mlabs/other#1 outside the plan" }]),
      stream_lines: ["Proposing 3 nodes", "Applied: d3mlabs/demo#8, d3mlabs/demo#9, d3mlabs/demo#10"],
    )

    When "splitting"
    github = run_split(executor: executor)

    Then "the verb ran in the checkout, not isolated; the comment carries the headline, the transcript, the checks"
    executor.streamed_commands == ["dev plan split #{REF}"]
    executor.streams.first.chdir == "/checkout"
    executor.streams.first.isolate == false
    executor.captured_commands == ["dev plan graph #{REF} --json --check"]
    github.comment_edits.fetch(55) == <<~BODY.chomp
      /split

      > ✅ **/split** — `dev plan split #{REF}` finished.
      >
      > <details><summary>dev plan split</summary>
      >
      > ```
      > Proposing 3 nodes
      > Applied: d3mlabs/demo#8, d3mlabs/demo#9, d3mlabs/demo#10
      > ```
      >
      > </details>
      >
      > **Plan checks (`dev plan graph --check`)**
      >
      > - ℹ️ d3mlabs/demo#8 waits on d3mlabs/other#1 outside the plan
    BODY

    Cleanup
    nil
  end

  test "--dry and --model ride through to dev; a silent split renders no transcript and clean checks render nothing" do
    Given "a quiet dev"
    executor = FakeDevExecutor.new(graph: graph_json)

    When "splitting dry with a model"
    github = run_split(executor: executor, comment: "/split --dry --model claude-fable-5-1")

    Then
    executor.streamed_commands == ["dev plan split #{REF} --dry --model claude-fable-5-1"]
    github.comment_edits.fetch(55) ==
      "/split --dry --model claude-fable-5-1\n\n> ✅ **/split** — `dev plan split #{REF} --dry --model claude-fable-5-1` finished."

    Cleanup
    nil
  end

  test "the checks land in the job summary too, from the same JSON" do
    Given "a summary file and a failing check after the split"
    dir = Dir.mktmpdir("ai-flow-split-test-")
    summary = File.join(dir, "summary.md")
    executor = FakeDevExecutor.new(
      graph: graph_json([{ "level" => "failure", "ref" => "d3mlabs/demo#8", "message" => "body lacks Provides" }]), graph_ok: false,
    )

    When "splitting"
    github = run_split(executor: executor, summary_path: summary, workdir: dir)

    Then
    github.comment_edits.fetch(55).include?("> - ❌ d3mlabs/demo#8 body lacks Provides")
    File.read(summary) == "### Plan checks (`dev plan graph --check`)\n\n**Plan checks (`dev plan graph --check`)**\n\n- ❌ d3mlabs/demo#8 body lacks Provides\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a failed split is an Error carrying dev's last lines; no checks run" do
    Given "dev failing with a long stderr"
    executor = FakeDevExecutor.new(
      graph: graph_json, stream_lines: ["Proposing"], stream_ok: false,
      stream_err: (1..10).map { |i| "line #{i}" }.join("\n"),
    )

    When "splitting"
    run_split(executor: executor)

    Then
    e = raises AiFlow::Commands::Split::Error
    e.message == "`dev plan split #{REF}` failed:\n```\n…\nline 3\nline 4\nline 5\nline 6\nline 7\nline 8\nline 9\nline 10\n```"
    executor.captures.empty?
  end

  test "a failure with silent stderr quotes what dev printed; nothing at all points at the log" do
    Given "two failing devs"
    talkative = FakeDevExecutor.new(graph: graph_json, stream_lines: ["Proposing", "agent: refused"], stream_ok: false)
    mute = FakeDevExecutor.new(graph: graph_json, stream_ok: false)

    When "splitting on each"
    talkative_error = assert_raises(AiFlow::Commands::Split::Error) { run_split(executor: talkative) }
    mute_error = assert_raises(AiFlow::Commands::Split::Error) { run_split(executor: mute) }

    Then
    talkative_error.message.end_with?("```\nProposing\nagent: refused\n```")
    mute_error.message.end_with?("failed:\nsee the job log")

    Cleanup
    nil
  end

  test "an instruction or a quote is refused — the body is the spec: #{name}" do
    Given "a command carrying text"
    executor = FakeDevExecutor.new(graph: graph_json)

    When "splitting"
    run_split(executor: executor, comment: comment)

    Then
    e = raises AiFlow::Commands::Split::InstructionError
    e.message.include?("the plan's body is the spec")
    executor.streams.empty?

    Where
    name                 | comment
    "an instruction"     | "/split into three"
    "a quote"            | "> the streaming section\n\n/split"
    "text after --model" | "/split --model m finely"
  end

  test "/split --apply is refused: the bare verb applies dev's stage" do
    Given "the retired second verb"
    executor = FakeDevExecutor.new(graph: graph_json)

    When "splitting"
    run_split(executor: executor, comment: "/split --apply")

    Then
    e = raises AiFlow::Commands::Split::ApplyFlagError
    e.message.include?("bare /split applies the staged split")
    executor.streams.empty?
  end
end
