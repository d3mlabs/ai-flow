# typed: true
# frozen_string_literal: true

require "test_helper"
require "support/fakes"
require "fileutils"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class AiFlow::DispatcherTest < Minitest::Test
  REPO = "d3mlabs/demo"

  def build_dispatcher(github:, agent:, context:, workdir: Dir.pwd, executor: AiFlow::Executor.new,
    host_posture: AiFlow::HostPosture.from_env({}))
    AiFlow::Dispatcher.new(
      context: context, workdir: workdir, github: github, agent: agent, executor: executor,
      host_posture: host_posture,
    )
  end

  # A git executor that records command lines and reports one staged
  # learning file, so a routed /learn reaches its draft-PR write phase
  # without touching a real repo. Subclasses the real class so
  # sorbet-runtime's sig checks accept it at the injection seam.
  class LearnExecutor < AiFlow::Executor
    attr_reader :command_lines

    def initialize
      @command_lines = []
    end

    def refresh_auth!; end

    def capture(*argv, stdin: nil, chdir: nil, env: {})
      @command_lines << argv.join(" ")
      out = argv.take(4) == %w[git diff --cached --name-only] ? ".cursor/skills/learnings/x/SKILL.md\n" : ""
      [out, "", true]
    end
  end

  # An executor for a job checkout that is a dev project which cannot be
  # provisioned: `dev deps install` fails — the ai-flow#99 shape, seen end
  # to end through the dispatcher's failure reporting.
  class UnprovisionableExecutor < FakeDevExecutor
    def stream(*argv, stdin: nil, chdir: nil, env: {}, isolate: false)
      return ["Error: brew: sudo -n refused (a password is required)", false] if argv.take(3) == %w[dev deps install]

      super
    end
  end

  test "an unauthorized commenter is ignored entirely" do
    Given "a command comment from a non-member without repo access"
    github = FakeGitHub.new
    context = ContextBuilder.issue_comment(body: "/ask anything?", association: "NONE")

    When "dispatching"
    build_dispatcher(github: github, agent: FakeAgent.new([]), context: context).run

    Then "the only API call is the fail-closed permission probe — no writes"
    github.calls == [[:collaborator_permission, REPO, "jpduchesne"]]

    Cleanup
    nil
  end

  test "an under-reported association falls back to the permission API and runs" do
    Given "a CONTRIBUTOR payload (review-comment under-reporting) whose author has write access"
    github = FakeGitHub.new
    github.seed_permission("jpduchesne", "write")
    context = ContextBuilder.issue_comment(body: "looks good, no command here", association: "CONTRIBUTOR")

    When "dispatching"
    build_dispatcher(github: github, agent: FakeAgent.new([]), context: context).run

    Then "the gate passed via the API (the comment itself is a clean no-op)"
    github.calls == [[:collaborator_permission, REPO, "jpduchesne"]]

    Cleanup
    nil
  end

  test "a non-command comment is a clean no-op" do
    Given "plain conversation"
    github = FakeGitHub.new
    context = ContextBuilder.issue_comment(body: "looks good, the /build passed earlier")

    When "dispatching"
    build_dispatcher(github: github, agent: FakeAgent.new([]), context: context).run

    Then
    github.calls.empty?

    Cleanup
    nil
  end

  ACTIONS_ENV = {
    "GITHUB_SERVER_URL" => "https://github.com",
    "GITHUB_REPOSITORY" => "d3mlabs/demo",
    "GITHUB_RUN_ID" => "42",
  }.freeze
  RUN_URL = "https://github.com/d3mlabs/demo/actions/runs/42"
  # What `dev plan graph d3mlabs/demo#7 --json` prints for a one-node plan.
  PLAN_GRAPH = '{"schema":"dev-plan-graph/1","plan":"d3mlabs/demo#7","nodes":[' \
               '{"ref":"d3mlabs/demo#8","plan":"d3mlabs/demo#7","state":"ready","glyph":"🟢","blocked_by":[]}],"checks":[]}'

  test "a parsed command gets the ⏳ status line while running" do
    Given "a batch /edit inside Actions"
    dir = Dir.mktmpdir("ai-flow-dispatcher-test-")
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n\nBody.\n")
    context = ContextBuilder.issue_comment(body: "/edit tighten the plan", env: ACTIONS_ENV)
    agent = FakeAgent.new(["<<<AI-FLOW:SEGMENT 1>>>\nTightened."]) do
      File.write(File.join(dir, "ai-flow-plan-7.md"), "# Plan\n\nTighter body.\n")
    end

    When "dispatching"
    build_dispatcher(github: github, agent: agent, context: context, workdir: dir).run

    Then "the first comment edit is the follow-along line with the predicted model; the results replace it with the footer"
    github.comment_edit_history.first ==
      "/edit tighten the plan\n\n> ⏳ ai-flow is running — [follow the run](#{RUN_URL}) · model: `fake-model`"
    !github.comment_edit_history.last.include?("⏳")
    github.comment_edit_history.last.include?("⚙️ [workflow run](#{RUN_URL})")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "with no model policy the status line predicts the provider default" do
    Given "an /ask inside Actions with an agent that resolves no model"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n")
    context = ContextBuilder.issue_comment(body: "/ask why?", env: ACTIONS_ENV)
    agent = FakeAgent.new(["<<<AI-FLOW:SEGMENT 1>>>\nBecause."], model: nil)

    When "dispatching"
    build_dispatcher(github: github, agent: agent, context: context).run

    Then
    github.comment_edit_history.first ==
      "/ask why?\n\n> ⏳ ai-flow is running — [follow the run](#{RUN_URL}) · model: `provider default`"

    Cleanup
    nil
  end

  test "a mixed batch predicts the /edit model — the single pass runs under the edit policy" do
    Given "an /ask + /edit batch with distinct per-command models"
    dir = Dir.mktmpdir("ai-flow-dispatcher-test-")
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n\nBody.\n")
    comment = "/ask why?\n\n/edit tighten the plan"
    context = ContextBuilder.issue_comment(body: comment, env: ACTIONS_ENV)
    models = { AiFlow::Command::Ask.new => "cheap-ask-model", AiFlow::Command::Edit.new => "strong-edit-model" }
    agent = FakeAgent.new(
      ["<<<AI-FLOW:SEGMENT 1>>>\nBecause.\n<<<AI-FLOW:SEGMENT 2>>>\nTightened."],
      models_by_command: models,
    ) { File.write(File.join(dir, "ai-flow-plan-7.md"), "# Plan\n\nTighter body.\n") }

    When "dispatching"
    build_dispatcher(github: github, agent: agent, context: context, workdir: dir).run

    Then "the ⏳ prediction and the ⚙️ footer both carry the edit model, never the ask model"
    github.comment_edit_history.first ==
      "#{comment}\n\n> ⏳ ai-flow is running — [follow the run](#{RUN_URL}) · model: `strong-edit-model`"
    github.comment_edit_history.last.include?("model: `strong-edit-model`")
    !github.comment_edit_history.last.include?("cheap-ask-model")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a drifted host posture reaches the command's reply as one line; the command still runs (ai-flow#140)" do
    Given "a batch /edit inside Actions on a host whose posture check went red"
    dir = Dir.mktmpdir("ai-flow-dispatcher-test-")
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n\nBody.\n")
    context = ContextBuilder.issue_comment(body: "/edit tighten the plan", env: ACTIONS_ENV)
    agent = FakeAgent.new(["<<<AI-FLOW:SEGMENT 1>>>\nTightened."]) do
      File.write(File.join(dir, "ai-flow-plan-7.md"), "# Plan\n\nTighter body.\n")
    end
    posture = AiFlow::HostPosture.from_env("AI_FLOW_HOST_POSTURE" => "drifted", "RUNNER_NAME" => "mac1-agent")

    When "dispatching"
    success = build_dispatcher(
      github: github, agent: agent, context: context, workdir: dir, host_posture: posture,
      executor: FakeDevExecutor.new(graph: PLAN_GRAPH),
    ).run

    Then "the pass ran and succeeded; the final comment carries the drift line and the footer"
    success == true
    agent.prompts.size == 1
    github.comment_edit_history.last.include?("host posture drifted on `mac1-agent` — `dev runner up` there; the job log's ledger names each red fact")
    github.comment_edit_history.last.include?("⚙️ [workflow run](#{RUN_URL})")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a workspace that cannot be provisioned fails as the ⚠️ panel with dev's stderr, no agent pass (ai-flow#99)" do
    Given "an /edit whose job checkout is a dev project that will not provision"
    dir = Dir.mktmpdir("ai-flow-dispatcher-test-")
    File.write(File.join(dir, "dev.yml"), "name: demo\n")
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Carve system", body: "# Carve system\n")
    context = ContextBuilder.issue_comment(number: 7, body: "/edit tighten", env: ACTIONS_ENV)
    agent = FakeAgent.new(["done"])

    When "dispatching"
    result = build_dispatcher(
      github: github, agent: agent, context: context, workdir: dir, executor: UnprovisionableExecutor.new(graph: PLAN_GRAPH),
    ).run

    Then "the run fails, the comment names the provisioning failure and carries dev's stderr, no pass ran"
    result == false
    github.comment_edits.fetch(55).include?("ai-flow failed")
    github.comment_edits.fetch(55).include?("dev deps install")
    github.comment_edits.fetch(55).include?("sudo -n refused")
    agent.prompts.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a malformed repo config fails as the ⚠️ panel, not a crash" do
    Given "a real Agent over a workdir whose .github/ai-flow.yml is invalid YAML"
    dir = Dir.mktmpdir("ai-flow-dispatcher-test-")
    FileUtils.mkdir_p(File.join(dir, ".github"))
    File.write(File.join(dir, ".github", "ai-flow.yml"), "models: [unclosed\n")
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n")
    context = ContextBuilder.issue_comment(body: "/ask why?", env: ACTIONS_ENV)
    agent = AiFlow::Agent.new

    When "dispatching"
    result = build_dispatcher(github: github, agent: agent, context: context, workdir: dir).run

    Then "the dispatch reports failure and the comment carries the config error"
    result == false
    github.comment_edits.fetch(55).include?("ai-flow failed")
    github.comment_edits.fetch(55).include?(".github/ai-flow.yml is not valid YAML")
    !github.comment_edits.fetch(55).include?("ai-flow:outcome")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "outside Actions there is no status line" do
    Given "the same command without a run id in the env"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n")
    context = ContextBuilder.issue_comment(body: "/ask why?")
    agent = FakeAgent.new(["<<<AI-FLOW:SEGMENT 1>>>\nBecause."])

    When "dispatching"
    build_dispatcher(github: github, agent: agent, context: context).run

    Then "the command comment was never edited"
    github.comment_edit_history.empty?

    Cleanup
    nil
  end

  test "/split routes to dev's split — the retired --dry surfaces the two spellings as the ⚠️ panel" do
    Given "a plan and the stage's old spelling"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n")
    context = ContextBuilder.issue_comment(body: "/split --dry", env: ACTIONS_ENV)
    executor = FakeDevExecutor.new(graph: PLAN_GRAPH)

    When "dispatching"
    result = build_dispatcher(github: github, agent: FakeAgent.new([]), context: context, executor: executor).run

    Then "the dispatch reports failure, the comment names `/split` and `/split --apply`, dev never ran, the ⏳ line named no model"
    result == false
    github.comment_edits.fetch(55).include?("`/split` stages the proposal in the plan's `## Subtasks`, and `/split --apply` applies it")
    executor.streams.empty?
    github.comment_edit_history.first == "/split --dry\n\n> ⏳ ai-flow is running — [follow the run](#{RUN_URL})"

    Cleanup
    nil
  end

  test "/build on an issue routes to dev's plan build: the panel from the graph, the driver's stream, no agent of ai-flow's" do
    Given "a plan whose driver dispatches its one node"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n")
    context = ContextBuilder.issue_comment(body: "/build", env: ACTIONS_ENV)
    agent = FakeAgent.new([])
    executor = FakeDevExecutor.new(graph: PLAN_GRAPH, stream_lines: [
      '{"schema":"dev-plan-build/1","event":"dispatch","ref":"d3mlabs/demo#8","run":"https://github.com/d3mlabs/demo/actions/runs/9"}',
    ])

    When "dispatching"
    result = build_dispatcher(github: github, agent: agent, context: context, executor: executor).run

    Then "the ⏳ line predicted no model; the driver ran watched; the panel shows the node ⏳; no agent launch"
    result == true
    github.comment_edit_history.first == "/build\n\n> ⏳ ai-flow is running — [follow the run](#{RUN_URL})"
    executor.streamed_commands == ["dev plan build d3mlabs/demo#7 --json --watch"]
    github.comment_edits.fetch(55).include?("> - ⏳ – d3mlabs/demo#8 – ⚙️ [workflow run](https://github.com/d3mlabs/demo/actions/runs/9)")
    agent.launches.empty?

    Cleanup
    nil
  end

  test "/build on an issue refuses on a check failure, quoted in the ⚠️ panel, before the driver runs" do
    Given "a plan whose checks fail"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n")
    context = ContextBuilder.issue_comment(body: "/build")
    graph = PLAN_GRAPH.sub('"checks":[]', '"checks":[{"level":"failure","ref":"d3mlabs/demo#8","message":"body lacks Provides"}]')
    executor = FakeDevExecutor.new(graph: graph, graph_ok: false)

    When "dispatching"
    result = build_dispatcher(github: github, agent: FakeAgent.new([]), context: context, executor: executor).run

    Then
    result == false
    github.comment_edits.fetch(55).include?("- d3mlabs/demo#8 body lacks Provides")
    executor.streams.empty?

    Cleanup
    nil
  end

  test "a graph dev cannot read is the ⚠️ panel, not a crash" do
    Given "an older dev without the verb"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n")
    context = ContextBuilder.issue_comment(body: "/build")
    executor = FakeDevExecutor.new(graph: "dev: Command 'plan graph' not found\n")

    When "dispatching"
    result = build_dispatcher(github: github, agent: FakeAgent.new([]), context: context, executor: executor).run

    Then
    result == false
    github.comment_edits.fetch(55).include?("printed no graph")

    Cleanup
    nil
  end

  test "a soft segment failure reports run failure — the caller owns the red exit" do
    Given "an /ask whose agent pass returns no answer for the segment"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n")
    context = ContextBuilder.issue_comment(body: "/ask why?")
    agent = FakeAgent.new(["output with no segment markers at all"])

    When "dispatching"
    result = build_dispatcher(github: github, agent: agent, context: context).run

    Then "the ⚠️ landed as the reply and the dispatch reports failure"
    result == false
    github.comments.first.include?("⚠️")

    Cleanup
    nil
  end

  test "a command comment is acknowledged with the eyes reaction and routed" do
    Given "a standalone /ask on a plan issue"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n")
    context = ContextBuilder.issue_comment(body: "/ask why?")
    agent = FakeAgent.new(["<<<AI-FLOW:SEGMENT 1>>>\nBecause."])

    When "dispatching"
    build_dispatcher(github: github, agent: agent, context: context).run

    Then "eyes reaction, then the answer reply"
    github.calls.first == [:react_to_comment, 55, "eyes"]
    github.comments.size == 1

    Cleanup
    nil
  end

  test "a review summary dispatches with no reaction — the review panel is the ack" do
    Given "an /ask in a submitted review's summary text, inside Actions"
    github = FakeGitHub.new
    github.seed_issue(REPO, 3, title: "Carve system", body: "# Carve system\n")
    context = ContextBuilder.review_summary(body: "/ask why LOD0 only?", env: ACTIONS_ENV)
    agent = FakeAgent.new(["<<<AI-FLOW:SEGMENT 1>>>\nBecause carving happens at runtime."])

    When "dispatching"
    build_dispatcher(github: github, agent: agent, context: context).run

    Then "no reaction; the ⏳ panel is posted once, then edited into the answer"
    !github.calls.map(&:first).include?(:react_to_comment)
    github.comments.size == 1
    github.comments.first.include?("In reply to jpduchesne's [review]")
    github.comments.first.include?("> /ask why LOD0 only?")
    github.comments.first.include?("⏳ ai-flow is running — [follow the run](#{RUN_URL})")
    github.comment_edits.fetch(1001).include?("Because carving happens at runtime.")
    !github.comment_edits.fetch(1001).include?("⏳")

    Cleanup
    nil
  end

  test "/learn routes to the learn command and opens a learning proposal PR" do
    Given "a dictated /learn on an issue, inside an Actions run"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n")
    context = ContextBuilder.issue_comment(number: 7, body: "/learn prefer factories over class methods",
      env: ACTIONS_ENV)
    agent = FakeAgent.new(["drafted design/factory"])

    When "dispatching"
    build_dispatcher(github: github, agent: agent, context: context, executor: LearnExecutor.new).run

    Then "the status line predicted the lifecycle command's own model; the pass ran; an ordinary (non-GitHub-draft) proposal PR was created"
    github.comment_edit_history.first.include?("⏳ ai-flow is running")
    agent.launches.first[:command] == AiFlow::Command::Learn.new
    github.calls.map(&:first).include?(:create_pull_request)
    github.pull_request_drafts.first == false

    Cleanup
    nil
  end

  test "a command-less review submission is a no-op — reviews only dispatch on explicit commands" do
    Given "a plain review with no command"
    github = FakeGitHub.new
    context = ContextBuilder.review_summary(body: "LGTM — one pattern here keeps recurring.")
    agent = FakeAgent.new([])

    When "dispatching"
    build_dispatcher(github: github, agent: agent, context: context).run

    Then "no agent pass and nothing written"
    agent.launches.empty?
    github.comments.empty?

    Cleanup
    nil
  end

  test "the run appends the agent's knowledge-applied list to the step summary" do
    Given "an authorized /ask and an agent that consulted two learnings"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n")
    dir = Dir.mktmpdir("ai-flow-dispatch-")
    summary = File.join(dir, "summary.md")
    previous = ENV["GITHUB_STEP_SUMMARY"]
    ENV["GITHUB_STEP_SUMMARY"] = summary
    agent = FakeAgent.new(
      ["<<<AI-FLOW:SEGMENT 1>>>\nBecause."],
      knowledge_applied: ["typed-errors", "learnings-index"],
    )
    context = ContextBuilder.issue_comment(body: "/ask why?")

    When "dispatching"
    build_dispatcher(github: github, agent: agent, context: context).run

    Then "the summary carries the deduped list under its heading"
    File.read(summary).include?("### Knowledge applied")
    File.read(summary).include?("- typed-errors")
    File.read(summary).include?("- learnings-index")

    Cleanup
    previous ? ENV["GITHUB_STEP_SUMMARY"] = previous : ENV.delete("GITHUB_STEP_SUMMARY")
    FileUtils.rm_rf(dir)
  end

  test "the run appends boundary wants to the step summary with resolution lines (plans#33)" do
    Given "an authorized /ask and an agent that surfaced one want"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n")
    dir = Dir.mktmpdir("ai-flow-dispatch-")
    summary = File.join(dir, "summary.md")
    previous = ENV["GITHUB_STEP_SUMMARY"]
    ENV["GITHUB_STEP_SUMMARY"] = summary
    agent = FakeAgent.new(
      ["<<<AI-FLOW:SEGMENT 1>>>\nBecause."],
      wants: [AiFlow::Denials::Want.new(subject: "shellcheck", reason: "CI lints with it", channel: :declared)],
    )
    context = ContextBuilder.issue_comment(body: "/ask why?")

    When "dispatching"
    build_dispatcher(github: github, agent: agent, context: context).run

    Then "the summary carries the want and its triage resolution"
    File.read(summary).include?("### Boundary wants")
    File.read(summary).include?("`shellcheck` — CI lints with it _(declared)_")
    File.read(summary).include?("Brewfile")

    Cleanup
    previous ? ENV["GITHUB_STEP_SUMMARY"] = previous : ENV.delete("GITHUB_STEP_SUMMARY")
    FileUtils.rm_rf(dir)
  end

  test "no step summary section when the agent consulted nothing" do
    Given "an authorized /ask and an agent with no knowledge reads"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Plan", body: "# Plan\n")
    dir = Dir.mktmpdir("ai-flow-dispatch-")
    summary = File.join(dir, "summary.md")
    previous = ENV["GITHUB_STEP_SUMMARY"]
    ENV["GITHUB_STEP_SUMMARY"] = summary
    agent = FakeAgent.new(["<<<AI-FLOW:SEGMENT 1>>>\nBecause."])
    context = ContextBuilder.issue_comment(body: "/ask why?")

    When "dispatching"
    build_dispatcher(github: github, agent: agent, context: context).run

    Then "nothing was written"
    !File.exist?(summary)

    Cleanup
    previous ? ENV["GITHUB_STEP_SUMMARY"] = previous : ENV.delete("GITHUB_STEP_SUMMARY")
    FileUtils.rm_rf(dir)
  end
end
