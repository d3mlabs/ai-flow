# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "support/fakes"
require "json"
require "tmpdir"
require "fileutils"

transform!(RSpock::AST::Transformation)
class AiFlow::Commands::PlanBuildTest < Minitest::Test
  REPO = "d3mlabs/plans"
  PLAN = "d3mlabs/plans#104"
  NODE = "d3mlabs/ai-flow#255"
  RUN = "https://github.com/d3mlabs/ai-flow/actions/runs/9"

  def row(ref, plan: PLAN, state:, glyph:, blocked_by: [], reason: nil, run: nil, external: false)
    {
      "ref" => ref, "title" => "Node #{ref}", "plan" => plan, "state" => state, "glyph" => glyph,
      "reason" => reason, "manual" => false, "sub_plan" => false, "external" => external,
      "blocked_by" => blocked_by, "pr" => nil, "run" => run
    }
  end

  def graph_json(plan: PLAN, rows:, checks: [])
    JSON.generate("schema" => "dev-plan-graph/1", "plan" => plan, "nodes" => rows, "checks" => checks)
  end

  def event(kind, **fields)
    JSON.generate({ "schema" => "dev-plan-build/1", "event" => kind }.merge(fields.transform_keys(&:to_s)))
  end

  PLAN_ROWS = [
    { "ref" => NODE, "title" => "Node", "plan" => PLAN, "state" => "ready", "glyph" => "🟢", "manual" => false,
      "sub_plan" => false, "external" => false, "blocked_by" => [], "pr" => nil, "run" => nil },
    { "ref" => "d3mlabs/ai-flow#256", "title" => "Node", "plan" => PLAN, "state" => "blocked", "glyph" => "⛔",
      "manual" => false, "sub_plan" => false, "external" => false, "blocked_by" => [NODE], "pr" => nil, "run" => nil },
  ].freeze

  def run_build(body: "/build", executor:, github: FakeGitHub.new, owner_repo: REPO, number: 104, summary_path: nil,
    workdir: "/work")
    context = ContextBuilder.issue_comment(owner_repo: owner_repo, number: number, body: body)
    segment = AiFlow::CommentParser.new.parse(body).fetch(0)
    command = AiFlow::Commands::PlanBuild.new(
      context: context, github: github, result_writer: AiFlow::ResultWriter.new(github: github),
      executor: executor, workdir: workdir, summary_path: summary_path,
    )
    command.run(segment)
    github
  end

  test "/build on a plan: the deep checked snapshot first, then `dev plan build <ref> --json --watch` with the requester on its env" do
    Given "a plan whose driver dispatches one node and ends on a tally"
    executor = FakeDevExecutor.new(graph: graph_json(rows: PLAN_ROWS), stream_lines: [
      "dev: driving #{PLAN}",
      event("dispatch", ref: NODE, plan: PLAN, id: "abc", run: RUN),
      event("state", ref: NODE, plan: PLAN, title: "Node", state: "built", glyph: "✅", pr: "https://github.com/d3mlabs/ai-flow/pull/300", run: RUN),
      event("state", ref: "d3mlabs/ai-flow#256", plan: PLAN, title: "Node", state: "failed", glyph: "❌", reason: "run failed"),
      event("tally", plan: PLAN, built: [NODE], failed: ["d3mlabs/ai-flow#256"], busy: [], held: [], not_planned: [], manual: []),
    ])

    When "running"
    github = run_build(executor: executor)

    Then "one snapshot read, one driver run, not isolated, the requester on the driver's env; the panel edited in " \
         "place under the command on each change (snapshot, dispatch, two states; the tally renders the same); one " \
         "comment, to the requester"
    executor.captured_commands.include?("dev plan graph #{PLAN} --json --deep --check")
    executor.streamed_commands == ["dev plan build #{PLAN} --json --watch"]
    executor.streams.first.env == { "DEV_PLAN_REQUESTER" => "jpduchesne" }
    executor.streams.first.isolate == false
    executor.streams.first.chdir == "/work"
    github.comment_edit_history.size == 4
    github.comment_edit_history.first.include?("> - 🟢 – #{NODE}\n> - ⛔ – d3mlabs/ai-flow#256\n>   - blocked by #{NODE}")
    github.comment_edit_history.fetch(1).include?("> - ⏳ – #{NODE} – ⚙️ [workflow run](#{RUN})")
    github.comment_edit_history.last.include?("> - ✅ – #{NODE} – [PR](https://github.com/d3mlabs/ai-flow/pull/300), ⚙️ [workflow run](#{RUN})")
    github.comment_edit_history.last.start_with?("/build\n\n> ⚠️ **/build** — #{PLAN} · 2 nodes · built 1 · needs you 1 (d3mlabs/ai-flow#256)")
    github.comment_edit_history.last.include?("> - ❌ – d3mlabs/ai-flow#256\n>   - run failed")
    github.comments == ["@jpduchesne build of #{PLAN} finished: 1 built, 1 failed (d3mlabs/ai-flow#256)"]

    Cleanup
    nil
  end

  test "a render that did not change is not re-edited" do
    Given "a driver that repeats the snapshot's state"
    executor = FakeDevExecutor.new(graph: graph_json(rows: PLAN_ROWS.take(1)), stream_lines: [
      event("state", ref: NODE, plan: PLAN, title: "Node #{NODE}", state: "ready", glyph: "🟢"),
      event("heartbeat"),
    ])

    When "running"
    github = run_build(executor: executor)

    Then "the first render only"
    github.comment_edit_history.size == 1
    github.comments.empty?

    Cleanup
    nil
  end

  test "/build on a leaf: no --watch, a one-row ⏳ panel with the run link, and no comment — the node's mark completes it" do
    Given "a leaf's graph and a driver that dispatches and exits"
    leaf = graph_json(plan: NODE, rows: [
      row(NODE, plan: PLAN, state: "ready", glyph: "🟢"),
      row("d3mlabs/ai-flow#252", plan: "d3mlabs/plans#105", state: "done", glyph: "✅", external: true),
    ])
    executor = FakeDevExecutor.new(graph: leaf, stream_lines: [event("dispatch", ref: NODE, plan: PLAN, id: "abc", run: RUN)])

    When "running on the node's own repo"
    github = run_build(executor: executor, owner_repo: "d3mlabs/ai-flow", number: 255)

    Then
    executor.streamed_commands == ["dev plan build #{NODE} --json"]
    github.comment_edit_history.last.include?("> 🔄 **/build** — #{NODE} · 1 node · processing 1\n>\n> - ⏳ – #{NODE} – ⚙️ [workflow run](#{RUN})")
    github.comments.empty?

    Cleanup
    nil
  end

  test "--model is passed to the driver; --split is accepted as the bare verb" do
    Given "a plan and a quiet driver"
    executor = FakeDevExecutor.new(graph: graph_json(rows: PLAN_ROWS))

    When "running with both flags"
    run_build(body: "/build --split --model claude-fable-5-1", executor: executor)

    Then
    executor.streamed_commands == ["dev plan build #{PLAN} --json --watch --model claude-fable-5-1"]

    Cleanup
    nil
  end

  test "an instruction or a quote is refused before anything runs — the body is the spec: #{name}" do
    Given "a command carrying text"
    executor = FakeDevExecutor.new(graph: graph_json(rows: PLAN_ROWS))

    When "running"
    run_build(body: body, executor: executor)

    Then
    e = raises AiFlow::Commands::PlanBuild::InstructionError
    e.message.include?("issue comments are not context")
    executor.captures.empty?
    executor.streams.empty?

    Where
    name | body
    "an instruction" | "/build make it faster"
    "a quote"        | "> the carve system\n\n/build"
    "text after --model" | "/build --model m and hurry"
  end

  test "check failures refuse the build, quoted, before the driver runs; notices do not" do
    Given "a graph whose checks failed"
    executor = FakeDevExecutor.new(graph_ok: false, graph: graph_json(rows: PLAN_ROWS, checks: [
      { "level" => "failure", "ref" => NODE, "message" => "body lacks Provides" },
      { "level" => "failure", "ref" => "d3mlabs/ai-flow#256", "message" => "blocked_by names a closed issue" },
      { "level" => "notice", "ref" => NODE, "message" => "waits outside the plan" },
    ]))

    When "running"
    run_build(executor: executor)

    Then
    e = raises AiFlow::Commands::PlanBuild::CheckFailureError
    e.message == "`dev plan graph #{PLAN} --check` found 2 failures — the plan does not build until fixed:\n\n" \
                 "- #{NODE} body lacks Provides\n- d3mlabs/ai-flow#256 blocked_by names a closed issue"
    executor.streams.empty?
  end

  test "a driver that exits red is an Error naming dev's first stderr line; the panel keeps what it showed" do
    Given "a driver failing after one dispatch"
    executor = FakeDevExecutor.new(
      graph: graph_json(rows: PLAN_ROWS), stream_lines: [event("dispatch", ref: NODE, plan: PLAN, id: "abc", run: RUN)],
      stream_ok: false, stream_err: "\ndev: d3mlabs/ai-flow: workflow_dispatch refused (403)\n",
    )
    github = FakeGitHub.new

    When "running"
    run_build(executor: executor, github: github)

    Then
    e = raises AiFlow::Commands::PlanBuild::Error
    e.message == "`dev plan build #{PLAN}` failed: dev: d3mlabs/ai-flow: workflow_dispatch refused (403)"
    github.comment_edit_history.last.include?("- ⏳ – #{NODE}")
    github.comments.empty?
  end

  test "a workdir that is not a repository is made one with the issue's repo as origin, for dev to resolve refs" do
    Given "an executor whose git says the workdir is not a work tree and has no origin"
    executor = Class.new(FakeDevExecutor) do
      def capture(*argv, stdin: nil, chdir: nil, env: {})
        result = super
        return ["", "fatal: not a git repository", false] if argv.take(2) == %w[git rev-parse]
        return ["", "error: No such remote 'origin'", false] if argv.take(3) == %w[git remote get-url]

        result
      end
    end.new(graph: graph_json(rows: PLAN_ROWS))

    When "running"
    run_build(executor: executor)

    Then "init, then the remote, before the graph read"
    executor.captured_commands.take(4) == [
      "git rev-parse --is-inside-work-tree",
      "git init --quiet",
      "git remote get-url origin",
      "git remote add origin https://github.com/d3mlabs/plans.git",
    ]
    executor.captured_commands.fetch(4).start_with?("dev plan graph")

    Cleanup
    nil
  end

  test "the job summary holds the latest panel" do
    Given "a summary file"
    dir = Dir.mktmpdir("ai-flow-plan-build-test-")
    summary = File.join(dir, "summary.md")
    executor = FakeDevExecutor.new(graph: graph_json(rows: PLAN_ROWS.take(1)), stream_lines: [
      event("dispatch", ref: NODE, plan: PLAN, id: "abc", run: RUN),
    ])

    When "running"
    run_build(executor: executor, summary_path: summary)

    Then
    File.read(summary).include?("- ⏳ – #{NODE} – ⚙️ [workflow run](#{RUN})")
    !File.read(summary).include?("🟢")

    Cleanup
    FileUtils.rm_rf(dir)
  end
end
