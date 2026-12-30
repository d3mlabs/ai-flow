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
  URL = "https://github.com/d3mlabs/demo/issues/7"
  PLAN = "# Plan\n\n## Problem / Opportunity\n\nSplit me.\n"
  STAGED = "#{PLAN}\n## Subtasks\n<!-- dev-plan:subtasks staged -->\n" \
    "- base: The base — repo d3mlabs/demo\n- dependent: The dependent — repo d3mlabs/demo — manual — consumes base\n".freeze
  APPLIED = "#{PLAN}\n## Subtasks\n<!-- dev-plan:subtasks applied -->\n" \
    "- base: d3mlabs/demo#8 — The base\n- dependent: d3mlabs/demo#9 — The dependent\n".freeze

  def graph_json(checks = [])
    JSON.generate("schema" => "dev-plan-graph/1", "plan" => REF, "nodes" => [], "checks" => checks)
  end

  # A plan seeded with `body`; `after` is what dev's split leaves as the
  # issue's body — written on the verb's timeline, as dev writes it
  # through `push` before the job reads it back.
  def plan_github(body: PLAN)
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: body)
    github
  end

  def dev_leaving(github, after, **options)
    FakeDevExecutor.new(**options) { github.update_issue_body(REPO, 7, body: after) }
  end

  def run_split(executor:, github: plan_github, comment: "/split", summary_path: nil, workdir: "/checkout")
    context = ContextBuilder.issue_comment(number: 7, body: comment)
    segment = AiFlow::CommentParser.new.parse(comment).fetch(0)
    reader = AiFlow::PlanGraphReader.new(executor: executor, workdir: workdir)
    AiFlow::Commands::Split.new(
      context: context, github: github, result_writer: AiFlow::ResultWriter.new(github: github), executor: executor,
      workdir: workdir, checks: AiFlow::PlanChecks.new(reader: reader, summary_path: summary_path),
    ).run(segment)
    github
  end

  test "bare /split shells to `dev plan split <ref>` in the checkout and replies with the section staged on the issue, no checks" do
    Given "dev staging two nodes in the plan's ## Subtasks and printing its report"
    github = plan_github
    executor = dev_leaving(github, STAGED, graph: graph_json, stream_lines: ["create — The base", "create — The dependent (manual)"])

    When "splitting"
    run_split(executor: executor, github: github)

    Then "the verb ran in the checkout, not isolated; the reply links the issue and lists the section; the checks never ran"
    executor.streamed_commands == ["dev plan split #{REF}"]
    executor.streams.first.chdir == "/checkout"
    executor.streams.first.isolate == false
    executor.captures.empty?
    github.comment_edits.fetch(55) == <<~BODY.chomp
      /split

      > ✅ **/split** — `dev plan split #{REF}` staged 2 nodes in [#{REF}](#{URL})'s `## Subtasks` — review the section there, then `/split --apply`.
      >
      > - base: The base — repo d3mlabs/demo
      > - dependent: The dependent — repo d3mlabs/demo — manual — consumes base
      >
      > <details><summary>dev plan split</summary>
      >
      > ```
      > create — The base
      > create — The dependent (manual)
      > ```
      >
      > </details>
    BODY

    Cleanup
    nil
  end

  test "/split --apply shells to `dev plan split <ref> --apply` and replies with the map off the issue, then the checks" do
    Given "a staged plan dev applies, and a graph with one notice afterwards"
    github = plan_github(body: STAGED)
    executor = dev_leaving(
      github, APPLIED,
      graph: graph_json([{ "level" => "notice", "ref" => "d3mlabs/demo#8", "message" => "waits on d3mlabs/other#1 outside the plan" }]),
      stream_lines: ["✔ created d3mlabs/demo#8 — The base", "✔ created d3mlabs/demo#9 — The dependent"],
    )

    When "applying"
    run_split(executor: executor, github: github, comment: "/split --apply")

    Then "the refs come from the issue's section, not dev's stdout; the checks follow"
    executor.streamed_commands == ["dev plan split #{REF} --apply"]
    executor.captured_commands == ["dev plan graph #{REF} --json --check"]
    github.comment_edits.fetch(55) == <<~BODY.chomp
      /split --apply

      > ✅ **/split** — `dev plan split #{REF} --apply` applied [#{REF}](#{URL})'s `## Subtasks` — 2 nodes:
      >
      > - base: d3mlabs/demo#8 — The base
      > - dependent: d3mlabs/demo#9 — The dependent
      >
      > <details><summary>dev plan split</summary>
      >
      > ```
      > ✔ created d3mlabs/demo#8 — The base
      > ✔ created d3mlabs/demo#9 — The dependent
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

  test "--model rides through to dev; a silent split renders no transcript; one node reads singular" do
    Given "a quiet dev staging one node"
    github = plan_github
    executor = dev_leaving(github, "#{PLAN}\n## Subtasks\n<!-- dev-plan:subtasks staged -->\n- base: The base — repo d3mlabs/demo\n", graph: graph_json)

    When "splitting with a model"
    run_split(executor: executor, github: github, comment: "/split --model claude-fable-5-1")

    Then
    executor.streamed_commands == ["dev plan split #{REF} --model claude-fable-5-1"]
    github.comment_edits.fetch(55) == <<~BODY.chomp
      /split --model claude-fable-5-1

      > ✅ **/split** — `dev plan split #{REF} --model claude-fable-5-1` staged 1 node in [#{REF}](#{URL})'s `## Subtasks` — review the section there, then `/split --apply`.
      >
      > - base: The base — repo d3mlabs/demo
    BODY

    Cleanup
    nil
  end

  test "an apply's checks land in the job summary too, from the same JSON; clean checks render nothing" do
    Given "a summary file, a failing check after one apply and a clean graph after another"
    dir = Dir.mktmpdir("ai-flow-split-test-")
    summary = File.join(dir, "summary.md")
    failing_github = plan_github(body: STAGED)
    failing = dev_leaving(
      failing_github, APPLIED,
      graph: graph_json([{ "level" => "failure", "ref" => "d3mlabs/demo#8", "message" => "body lacks Provides" }]), graph_ok: false,
    )
    clean_github = plan_github(body: STAGED)
    clean = dev_leaving(clean_github, APPLIED, graph: graph_json)

    When "applying on each"
    run_split(executor: failing, github: failing_github, comment: "/split --apply", summary_path: summary, workdir: dir)
    run_split(executor: clean, github: clean_github, comment: "/split --apply", summary_path: summary, workdir: dir)

    Then
    failing_github.comment_edits.fetch(55).include?("> - ❌ d3mlabs/demo#8 body lacks Provides")
    !clean_github.comment_edits.fetch(55).include?("Plan checks")
    File.read(summary) == "### Plan checks (`dev plan graph --check`)\n\n**Plan checks (`dev plan graph --check`)**\n\n- ❌ d3mlabs/demo#8 body lacks Provides\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a failed split is an Error carrying dev's last lines; nothing is read back, no checks run" do
    Given "dev failing with a long stderr"
    github = plan_github
    executor = FakeDevExecutor.new(
      graph: graph_json, stream_lines: ["Proposing"], stream_ok: false,
      stream_err: (1..10).map { |i| "line #{i}" }.join("\n"),
    )

    When "splitting"
    run_split(executor: executor, github: github)

    Then
    e = raises AiFlow::Commands::Split::Error
    e.message == "`dev plan split #{REF}` failed:\n```\n…\nline 3\nline 4\nline 5\nline 6\nline 7\nline 8\nline 9\nline 10\n```"
    executor.captures.empty?
    github.comment_edits.empty?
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

  test "dev ending well with the section #{state} after #{comment} is a SectionError naming both states" do
    Given "a dev whose split leaves the issue as it stands"
    github = plan_github(body: body)
    executor = FakeDevExecutor.new(graph: graph_json)

    When "splitting"
    run_split(executor: executor, github: github, comment: comment)

    Then
    e = raises AiFlow::Commands::Split::SectionError
    e.message == "`dev plan split #{REF}#{" --apply" if comment.include?("--apply")}` finished, but #{REF}'s `## Subtasks` is #{state}, not #{expected} — see the job log."
    executor.captures.empty?

    Where
    comment          | body    | state     | expected
    "/split"         | PLAN    | "absent"  | "staged"
    "/split"         | APPLIED | "applied" | "staged"
    "/split --apply" | STAGED  | "staged"  | "applied"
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

  test "--dry is refused naming the two spellings; no dev verb runs: #{name}" do
    Given "the stage's old spelling"
    executor = FakeDevExecutor.new(graph: graph_json)

    When "splitting"
    run_split(executor: executor, comment: comment)

    Then
    e = raises AiFlow::Commands::Split::DryFlagError
    e.message == "/split --dry is gone: `/split` stages the proposal in the plan's `## Subtasks`, and `/split --apply` applies it."
    executor.streams.empty?
    executor.captures.empty?

    Where
    name                  | comment
    "alone"               | "/split --dry"
    "before --apply"      | "/split --dry --apply"
    "after --apply"       | "/split --apply --dry"
  end
end
