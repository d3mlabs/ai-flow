# typed: true
# frozen_string_literal: true

require "test_helper"
require "support/acp"
require "tmpdir"
require "fileutils"
require "stringio"

# Reports an isolation posture without real sudo or env, so the launch's
# spawn-user log line and the prompt contract are observable.
class IsolationReportingAcpExecutor < AcpFakeExecutor
  def isolation
    AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: "ai")
  end
end unless defined?(IsolationReportingAcpExecutor)

# Reports the container strategy the same way (plans#61).
class ContainerReportingAcpExecutor < AcpFakeExecutor
  def isolation
    AiFlow::AgentIsolation::Container.new
  end
end unless defined?(ContainerReportingAcpExecutor)

# A spawn under the container strategy that dies before it speaks.
class DyingContainerAcpExecutor < DyingAcpExecutor
  def isolation
    AiFlow::AgentIsolation::Container.new
  end
end unless defined?(DyingContainerAcpExecutor)

# Overrides the agent's auth overlay with a recognizable marker, so the
# launch's env plumbing is observable without real minting.
class ReadOnlyAcpExecutor < AcpFakeExecutor
  def agent_auth_env
    { "GH_TOKEN" => "read-only-marker" }
  end
end unless defined?(ReadOnlyAcpExecutor)

# The transport-failure double: duplex fails before the conversation ever
# starts (the popen3 ENOENT path), so the block never runs.
class EnoentAcpExecutor < AcpFakeExecutor
  def duplex(*argv, chdir: nil, env: {}, isolate: false, reap_timeout: 10)
    ["No such file or directory - agent", false]
  end
end unless defined?(EnoentAcpExecutor)

# Scripts the `agent mcp` CLI surface for the policy pass: `mcp list`
# yields the seeded "name: status" lines, enable/disable record. `fail_on`
# substrings make matching stream calls fail — the warn-and-proceed paths.
class McpAcpExecutor < AcpFakeExecutor
  attr_reader :stream_calls

  def initialize(list_lines: [], fail_on: [], **kwargs)
    super(**kwargs)
    @list_lines = list_lines
    @fail_on = fail_on
    @stream_calls = []
  end

  def stream(*argv, stdin: nil, chdir: nil, env: {}, isolate: false, &blk)
    @stream_calls << { argv: argv, chdir: chdir, isolate: isolate }
    return ["simulated mcp failure", false] if @fail_on.any? { |needle| argv.join(" ").include?(needle) }

    @list_lines.each(&blk) if argv.include?("list")
    ["", true]
  end
end unless defined?(McpAcpExecutor)

transform!(RSpock::AST::Transformation)
class AiFlow::AgentTest < Minitest::Test
  def write_config(dir, content)
    FileUtils.mkdir_p(File.join(dir, ".github"))
    File.write(File.join(dir, ".github", "ai-flow.yml"), content)
  end

  # Swap $stdout for a StringIO around the launch — the progress lines are
  # the observable behavior here, and the agent writes them directly.
  def capture_agent_stdout
    original = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end

  test "no repo config: no session/set_model (CLI account default)" do
    Given "a workdir without .github/ai-flow.yml"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = AcpFakeExecutor.new

    When "launching"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "the session rides the account default"
    !executor.server.requests.include?("session/set_model")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a per-command model applies to that command only" do
    Given "a config with a build model and nothing else"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "models:\n  build: opus\n")
    build_executor = AcpFakeExecutor.new
    ask_executor = AcpFakeExecutor.new

    When "launching /build and /ask"
    AiFlow::Agent.new(executor: build_executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new)
    AiFlow::Agent.new(executor: ask_executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "/build selects the model through the catalog and /ask stays on the CLI default"
    build_executor.server.set_model_ids == ["opus[test]"]
    ask_executor.server.set_model_ids.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the command key wins over the default blanket" do
    Given "a config with default and build models"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "models:\n  default: gpt-5\n  build: opus\n")
    build_executor = AcpFakeExecutor.new
    ask_executor = AcpFakeExecutor.new

    When "launching /build and /ask"
    AiFlow::Agent.new(executor: build_executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new)
    AiFlow::Agent.new(executor: ask_executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then
    build_executor.server.set_model_ids == ["opus[test]"]
    ask_executor.server.set_model_ids == ["gpt-5[test]"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "blank links fall through and never select a blank model" do
    Given "a config where the command model is blank and default is set"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "models:\n  default: gpt-5\n  build: \"\"\n")
    executor = AcpFakeExecutor.new

    When "launching /build"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new)

    Then "the blank command link falls through to the default"
    executor.server.set_model_ids == ["gpt-5[test]"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a blank default falls through to the CLI account default" do
    Given "a config whose only value is a blank default"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "models:\n  default: \"\"\n")
    executor = AcpFakeExecutor.new

    When "launching /ask"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then
    executor.server.set_model_ids.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "AI_FLOW_MODEL env is the ops escape hatch and wins over the file" do
    Given "a config with models and a runner-level env override"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "models:\n  default: gpt-5\n  build: opus\n")
    ENV["AI_FLOW_MODEL"] = "env-model"
    executor = AcpFakeExecutor.new

    When "launching /build"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new)

    Then
    executor.server.set_model_ids == ["env-model[test]"]

    Cleanup
    ENV.delete("AI_FLOW_MODEL")
    FileUtils.rm_rf(dir)
  end

  test "invalid YAML in the repo config fails loudly, naming the file" do
    Given "an unparseable .github/ai-flow.yml"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "models: [unclosed\n")
    executor = AcpFakeExecutor.new

    When "launching"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then
    raises AiFlow::RepoConfig::Error

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a non-mapping config file fails loudly" do
    Given "a config file that is a YAML list"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "- not\n- a\n- mapping\n")
    executor = AcpFakeExecutor.new

    When "launching"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then
    raises AiFlow::RepoConfig::Error

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "models_used records every launch's resolved model, grouped per command" do
    Given "a config with a default model and two launches of the same command"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "models:\n  default: gpt-5\n")
    executor = AcpFakeExecutor.new
    agent = AiFlow::Agent.new(executor: executor)

    When "launching /ask twice and /build once"
    agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
    agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
    agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new)

    Then
    agent.models_used == {
      AiFlow::Command::Ask.new => [AiFlow::ModelSelection::Named.new("gpt-5")] * 2,
      AiFlow::Command::Build.new => [AiFlow::ModelSelection::Named.new("gpt-5")],
    }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a later launch under the same command never erases an earlier selection (#49)" do
    Given "a configured source checkout and a bare clone, both launched under /learn"
    source = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(source, "models:\n  default: gpt-5\n")
    clone = Dir.mktmpdir("ai-flow-agent-test-")
    agent = AiFlow::Agent.new(executor: AcpFakeExecutor.new)

    When "launching in the source, then in the unconfigured clone"
    agent.launch(prompt: "p", workdir: source, command: AiFlow::Command::Learn.new)
    agent.launch(prompt: "p", workdir: clone, command: AiFlow::Command::Learn.new)

    Then "both selections survive, in launch order"
    agent.models_used == {
      AiFlow::Command::Learn.new => [
        AiFlow::ModelSelection::Named.new("gpt-5"),
        AiFlow::ModelSelection::AccountDefault.new,
      ],
    }

    Cleanup
    FileUtils.rm_rf(source)
    FileUtils.rm_rf(clone)
  end

  test "models_used records AccountDefault when no policy resolved" do
    Given "a workdir without a config file"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = AcpFakeExecutor.new
    agent = AiFlow::Agent.new(executor: executor)

    When "launching /ask"
    agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then
    agent.models_used == { AiFlow::Command::Ask.new => [AiFlow::ModelSelection::AccountDefault.new] }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "policy_root resolves the model from the source checkout, not the execution workdir (#49)" do
    Given "a configured source checkout and a bare clone to execute in"
    source = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(source, "models:\n  default: gpt-5\n")
    clone = Dir.mktmpdir("ai-flow-agent-test-")
    executor = AcpFakeExecutor.new

    When "launching in the clone under the source's policy"
    AiFlow::Agent.new(executor: executor)
      .launch(prompt: "p", workdir: clone, command: AiFlow::Command::Learn.new, policy_root: source)

    Then "the launch carries the source's model and the session opens in the clone"
    executor.server.set_model_ids == ["gpt-5[test]"]
    executor.chdirs == [clone]

    Cleanup
    FileUtils.rm_rf(source)
    FileUtils.rm_rf(clone)
  end

  test "a models section that is not a mapping is treated as empty" do
    Given "a config where models is a scalar (user's file, unknown shapes ignored)"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "models: everything-on-default\n")
    executor = AcpFakeExecutor.new

    When "launching /ask"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then
    executor.server.set_model_ids.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the launch speaks ACP and the message chunks are the answer" do
    Given "a server scripted with an answer, and a PATH holding no agent CLI"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = AcpFakeExecutor.new(server: FakeAcpServer.new(result_text: "THE ANSWER"))

    When "launching"
    answer = AiFlow::Agent.new(executor: executor, path: dir).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "the accumulated chunks are the answer and the argv is the ACP subcommand of the binary the cask ships"
    answer == "THE ANSWER"
    executor.captures == [["cursor-agent", "acp"]]
    executor.server.prompt_texts == ["p"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The Linux box (plans#63): sudo resolves the command it is given
  # through sudoers' secure_path, which has no Linuxbrew bin, so a bare
  # `cursor-agent` died as `sudo: 'cursor-agent': command not found` while
  # the dispatcher's own PATH had it all along (#138). The dispatcher resolves
  # the name through its PATH before sudo sees it — a path, never a
  # lookup sudo performs.
  test "a bare binary name is resolved through the dispatcher's PATH into the path sudo will run" do
    Given "a PATH whose second entry holds an executable cursor-agent"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    empty = File.join(dir, "empty")
    bin = File.join(dir, "linuxbrew-bin")
    FileUtils.mkdir_p([empty, bin])
    cli = File.join(bin, "cursor-agent")
    File.write(cli, "#!/bin/sh\n")
    File.chmod(0o755, cli)
    executor = AcpFakeExecutor.new

    When "launching with that PATH"
    AiFlow::Agent.new(executor: executor, path: [empty, bin].join(File::PATH_SEPARATOR))
      .launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "the argv names the resolved path"
    executor.captures == [[cli, "acp"]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#61 D4: the host-PATH lookup exists only because sudo uses
  # secure_path. Under the container strategy docker exec resolves the
  # name in the container's PATH — the Linuxbrew prefix volume the lock
  # populated — and a path resolved on the host would name the
  # dispatcher's tree, which the container may not hold at that spelling.
  test "under the container strategy a bare binary name stays bare even when the dispatcher's PATH holds it" do
    Given "a PATH holding an executable cursor-agent, and an executor under the container strategy"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    bin = File.join(dir, "linuxbrew-bin")
    FileUtils.mkdir_p(bin)
    cli = File.join(bin, "cursor-agent")
    File.write(cli, "#!/bin/sh\n")
    File.chmod(0o755, cli)
    executor = ContainerReportingAcpExecutor.new

    When "launching with that PATH"
    AiFlow::Agent.new(executor: executor, path: bin).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "the argv names the bare CLI — the container's PATH resolves it"
    executor.captures == [["cursor-agent", "acp"]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "under the host-user strategy the same PATH resolves the name — sudo would not" do
    Given "a PATH holding an executable cursor-agent, and an executor under the host-user strategy"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    bin = File.join(dir, "linuxbrew-bin")
    FileUtils.mkdir_p(bin)
    cli = File.join(bin, "cursor-agent")
    File.write(cli, "#!/bin/sh\n")
    File.chmod(0o755, cli)
    executor = IsolationReportingAcpExecutor.new

    When "launching with that PATH"
    AiFlow::Agent.new(executor: executor, path: bin).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then
    executor.captures == [[cli, "acp"]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a name no PATH entry resolves stays bare — the spawn's own error says what is missing" do
    Given "a PATH with no cursor-agent on it"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = AcpFakeExecutor.new

    When "launching with that PATH"
    AiFlow::Agent.new(executor: executor, path: dir).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "the bare name is what spawns"
    executor.captures == [["cursor-agent", "acp"]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The cursor-cli cask installs exactly one binary, `cursor-agent`; a
  # fresh runner slot has nothing else on its PATH (#118). The env key
  # stays as the override for a host that keeps the CLI elsewhere, and a
  # path is taken as given.
  test "AI_FLOW_AGENT_BIN overrides the binary; unset, it is cursor-agent" do
    Given "a server, and the override set"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = AcpFakeExecutor.new
    ENV["AI_FLOW_AGENT_BIN"] = "/opt/elsewhere/agent"

    When "launching"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "the override is what spawns"
    executor.captures == [["/opt/elsewhere/agent", "acp"]]

    Cleanup
    ENV.delete("AI_FLOW_AGENT_BIN")
    FileUtils.rm_rf(dir)
  end

  test "message chunks concatenate in stream order" do
    Given "a server streaming the answer in two chunks"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(updates: [
      { "sessionUpdate" => "agent_message_chunk", "content" => { "type" => "text", "text" => "First. " } },
      { "sessionUpdate" => "agent_message_chunk", "content" => { "type" => "text", "text" => "Second." } },
    ])
    executor = AcpFakeExecutor.new(server: server)

    When "launching"
    answer = AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then
    answer == "First. Second."

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "unknown update kinds degrade to nothing, never a crash" do
    Given "a stream with an unrecognized update kind"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(updates: [
      { "sessionUpdate" => "something_new", "payload" => { "x" => 1 } },
      { "sessionUpdate" => "agent_message_chunk", "content" => { "type" => "text", "text" => "ok" } },
    ])
    executor = AcpFakeExecutor.new(server: server)

    When "launching"
    answer = AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then
    answer == "ok"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "skill and rule reads render as knowledge lines and accumulate deduped" do
    Given "a stream reading a skill twice, a rules file, and a plain file"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    skill_read = {
      "sessionUpdate" => "tool_call", "kind" => "read", "title" => "Read SKILL.md",
      "locations" => [{ "path" => "/Users/ci/.cursor/skills/typed-errors/SKILL.md" }],
    }
    server = FakeAcpServer.new(updates: [
      skill_read,
      skill_read,
      { "sessionUpdate" => "tool_call", "kind" => "read", "title" => "Read learnings-index.mdc",
        "locations" => [{ "path" => ".cursor/rules/learnings-index.mdc" }] },
      { "sessionUpdate" => "tool_call", "kind" => "read", "title" => "Read thing.rb",
        "locations" => [{ "path" => "lib/thing.rb" }] },
    ])
    executor = AcpFakeExecutor.new(server: server)
    agent = AiFlow::Agent.new(executor: executor)

    When "launching and capturing the progress lines"
    output = capture_agent_stdout { agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new) }

    Then "knowledge reads get their own line, plain reads stay generic, and the accumulator dedupes"
    output.include?("[/build] knowledge: typed-errors")
    output.include?("[/build] knowledge: learnings-index")
    output.include?("[/build] → Read thing.rb")
    agent.knowledge_applied == ["typed-errors", "learnings-index"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "non-read tool calls under knowledge-looking paths stay generic" do
    Given "a shell command that merely mentions a skill path"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(updates: [
      { "sessionUpdate" => "tool_call", "kind" => "execute",
        "title" => "$ ls ~/.cursor/skills/typed-errors/",
        "rawInput" => { "path" => "~/.cursor/skills/typed-errors/" } },
    ])
    executor = AcpFakeExecutor.new(server: server)
    agent = AiFlow::Agent.new(executor: executor)

    When "launching"
    output = capture_agent_stdout { agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new) }

    Then "no knowledge line, nothing accumulated"
    output.include?("[/build] → $ ls ~/.cursor/skills/typed-errors/")
    agent.knowledge_applied.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The agent's spawn-env hygiene (ai-flow#38) is Executor's job now (#46):
  # every spawn gets HarnessEnv.scrub at the seam, asserted with real
  # subprocesses in executor_test.

  test "the launch spawns the agent under the read-only auth overlay (plans#25)" do
    Given "an executor whose agent overlay is a recognizable marker"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = ReadOnlyAcpExecutor.new

    When "launching"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "the spawn env carries the agent overlay, not the dispatcher's default"
    executor.envs.fetch(0) == { "GH_TOKEN" => "read-only-marker" }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a turn that stops on anything but end_turn raises" do
    Given "a server whose turn ends in refusal"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = AcpFakeExecutor.new(server: FakeAcpServer.new(stop_reason: "refusal"))

    When "launching"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then
    raises AiFlow::Agent::Error

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # dev#860: the agent's key was refused ("Upgrade your plan to continue"),
  # the turn ended normally with that one sentence and no tool call, and
  # the pass went on to commit a rebase nobody had resolved. A pass
  # permitted to change the checkout that never reached for a tool changed
  # nothing; whatever the text says, that is a failed launch.
  test "a mutating pass whose turn made no tool call raises, carrying the agent's text" do
    Given "a server that answers a force launch with one sentence and no tool call"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = AcpFakeExecutor.new(server: FakeAcpServer.new(result_text: "Upgrade your plan to continue"))

    When "launching with force and capturing the failure"
    error = begin
      AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new, force: true)
      nil
    rescue AiFlow::Agent::Error => e
      e
    end

    Then "the error names the missing work and quotes what the agent said instead"
    T.must(error).message.include?("no tool call")
    T.must(error).message.include?("Upgrade your plan to continue")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a mutating pass that reached for a tool is a completed turn" do
    Given "a server whose force turn carries one tool call before its text"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(updates: [
      { "sessionUpdate" => "tool_call", "toolCallId" => "t1", "title" => "Edit `docs/DECISIONS.md`", "kind" => "edit" },
      { "sessionUpdate" => "agent_message_chunk", "content" => { "type" => "text", "text" => "resolved" } },
    ])
    executor = AcpFakeExecutor.new(server: server)

    When "launching with force"
    answer = AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new, force: true)

    Then
    answer == "resolved"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # ai-flow#219: the CLI lost its backend mid-turn, said so as one last
  # message chunk, and closed the turn normally; tools had been reached
  # for, so the pass went on and /build read the empty diff as nothing to
  # build. A turn the CLI ends on its own error line is a failed launch.
  # (#219's line was a RetriableError; that name is resumed in-session
  # now — #225, #227 — so this scripts one the CLI does not call
  # retriable.)
  test "a turn the agent CLI ends on its error line raises, carrying the error" do
    Given "a server whose every turn reads files, then ends on the CLI's error line"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(updates: [
      { "sessionUpdate" => "tool_call", "toolCallId" => "t1", "title" => "Read lib/dev/runner_role.rb", "kind" => "read" },
      { "sessionUpdate" => "agent_message_chunk", "content" => { "type" => "text", "text" => "I'll start by reading the files." } },
      { "sessionUpdate" => "agent_message_chunk",
        "content" => { "type" => "text", "text" => "\n\nError: ConnectError: [unavailable] PING timed out" } },
    ])
    executor = AcpFakeExecutor.new(server: server)

    When "launching with force and capturing the failure"
    error = begin
      AiFlow::Agent.new(executor: executor, sleeper: ->(_seconds) { nil })
        .launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new, force: true)
      nil
    rescue AiFlow::Agent::Error => e
      e
    end

    Then "the error names the CLI's own failure"
    T.must(error).message.include?("agent CLI reported an error")
    T.must(error).message.include?("ConnectError: [unavailable] PING timed out")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # ai-flow#225: the CLI's transport dropped sixteen minutes into a
  # snappy /build (`http/2 stream closed with error code CANCEL`); the
  # process and the session were still alive and the edits on disk, and
  # the failed run threw them away. A turn ended on the CLI's retriable
  # error is prompted again in the same session.
  test "a turn the agent CLI ends on a retriable error is resumed in the same session" do
    Given "a server whose first turn edits, then ends on the CLI's transport error, and whose second turn finishes"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    cancel = "Error: RetriableError: [canceled] http/2 stream closed with error code CANCEL (0x8)"
    server = FakeAcpServer.new(turns: [
      { updates: [
        { "sessionUpdate" => "tool_call", "toolCallId" => "t1", "title" => "Edit `lib/a.rb`", "kind" => "edit" },
        { "sessionUpdate" => "agent_message_chunk", "content" => { "type" => "text", "text" => "Now the resolver.\n\n#{cancel}" } },
      ] },
      { result_text: "Done: the resolver and its tests." },
    ])
    executor = AcpFakeExecutor.new(server: server)
    waits = []
    agent = AiFlow::Agent.new(executor: executor, sleeper: ->(seconds) { waits << seconds })

    When "launching with force and capturing the log"
    answer = T.let(nil, T.nilable(String))
    out = capture_agent_stdout do
      answer = agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new, force: true)
    end

    Then "the second prompt went into the open session after one wait, quoting the error and asking to continue; " \
         "the answer carries both turns as paragraphs; the resume is logged and counted"
    server.requests.count("session/new") == 1
    server.prompt_texts.length == 2
    server.prompt_texts.fetch(1).include?(cancel)
    server.prompt_texts.fetch(1).include?("Continue the task from where you stopped")
    waits == [AiFlow::Agent::RESUME_BACKOFF_SECONDS]
    answer == "Now the resolver.\n\n#{cancel}\n\nDone: the resolver and its tests."
    out.include?("[/build] transport error (#{cancel}) — resuming the turn in-session (resume 1) in #{waits.fetch(0)}s")
    agent.transport_resumes == [cancel]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The job's timeout-minutes is the bound on a launch, not a count of
  # resumes (#227): a host that drops the stream every hour would spend
  # a two-resume budget inside a long turn and lose the session for it.
  test "every retriable ending is resumed, however many, until the turn ends some other way" do
    Given "a server whose first three turns end on retriable errors and whose fourth finishes"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    ping = "Error: RetriableError: [unavailable] PING timed out"
    server = FakeAcpServer.new(turns: [
      { result_text: ping },
      { result_text: ping },
      { result_text: ping },
      { result_text: "Done." },
    ])
    executor = AcpFakeExecutor.new(server: server)
    waits = []
    agent = AiFlow::Agent.new(executor: executor, sleeper: ->(seconds) { waits << seconds })

    When "launching and capturing the log"
    answer = T.let(nil, T.nilable(String))
    out = capture_agent_stdout do
      answer = agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
    end

    Then "three resumes went into the one session, each after the same wait and each counted in the log; the answer is the fourth turn's"
    server.requests.count("session/new") == 1
    server.prompt_texts.length == 4
    waits == [AiFlow::Agent::RESUME_BACKOFF_SECONDS] * 3
    agent.transport_resumes == [ping, ping, ping]
    out.include?("resuming the turn in-session (resume 1) in")
    out.include?("resuming the turn in-session (resume 3) in")
    T.must(answer).end_with?("Done.")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a CLI error line the CLI does not call retriable is not resumed" do
    Given "a server whose turn ends on an authentication error"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(result_text: "Error: AuthenticationError: [unauthenticated] invalid API key")
    executor = AcpFakeExecutor.new(server: server)
    waits = []
    agent = AiFlow::Agent.new(executor: executor, sleeper: ->(seconds) { waits << seconds })

    When "launching and capturing the failure"
    error = begin
      agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
      nil
    rescue AiFlow::Agent::Error => e
      e
    end

    Then "one prompt, no wait, the CLI's error"
    server.prompt_texts.length == 1
    waits.empty?
    agent.transport_resumes.empty?
    T.must(error).message.include?("AuthenticationError: [unauthenticated] invalid API key")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a resumed turn that ends on a stop other than end_turn fails as that stop" do
    Given "a server whose first turn ends on the transport error and whose second is refused"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(turns: [
      { result_text: "Error: RetriableError: [unavailable] PING timed out" },
      { result_text: "", stop_reason: "refusal" },
    ])
    executor = AcpFakeExecutor.new(server: server)
    agent = AiFlow::Agent.new(executor: executor, sleeper: ->(_seconds) { nil })

    When "launching and capturing the failure"
    error = begin
      agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
      nil
    rescue AiFlow::Agent::Error => e
      e
    end

    Then
    server.prompt_texts.length == 2
    T.must(error).message.include?("(stop: refusal)")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an agent whose answer quotes an error earlier in its text is a completed turn" do
    Given "a turn whose text mentions an error line and goes on to a summary"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    text = "The log ended with:\n\nError: RetriableError: [unavailable] PING timed out\n\nI re-ran it and it passed."
    executor = AcpFakeExecutor.new(server: FakeAcpServer.new(result_text: text))

    When "launching"
    answer = AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then
    answer == text

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a mutating pass whose only silence is empty text still names the streamed log" do
    Given "a force turn with no text and no tool call"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = AcpFakeExecutor.new(server: FakeAcpServer.new(result_text: ""))

    When "launching with force and capturing the failure"
    error = begin
      AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Edit.new, force: true)
      nil
    rescue AiFlow::Agent::Error => e
      e
    end

    Then
    T.must(error).message.include?("see the streamed agent log above")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a protocol failure surfaces as an Agent::Error naming the broken method" do
    Given "a server that errors the prompt request"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(error_on: { "session/prompt" => "session exploded" })
    executor = AcpFakeExecutor.new(server: server)

    When "launching and capturing the failure"
    error = begin
      AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
      nil
    rescue AiFlow::Agent::Error => e
      e
    end

    Then
    T.must(error).message.include?("session/prompt")
    T.must(error).message.include?("session exploded")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # cursor-agent 2026.10.22 sends Edit/grep/Find tool_calls before their
  # arguments have streamed (bare title, empty rawInput) and the composed
  # title on a later tool_call_update; completions carry rawOutput counts
  # and exit codes (ai-flow#109 — captured via AcpClient, paths shortened).
  PROBED_TOOL_STREAM = [
    { "sessionUpdate" => "tool_call", "toolCallId" => "tc_AoWw", "title" => "Read <dir>/greeting.rb", "kind" => "read",
      "status" => "pending", "rawInput" => { "path" => "<dir>/greeting.rb" }, "locations" => [{ "path" => "<dir>/greeting.rb" }] },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_AoWw", "status" => "in_progress" },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_AoWw", "status" => "completed",
      "rawOutput" => { "content" => "class Greeting\n  def hello = \"hello\"\nend\n" } },
    { "sessionUpdate" => "tool_call", "toolCallId" => "tc_f9dk", "title" => "Edit File", "kind" => "edit", "status" => "pending", "rawInput" => {} },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_f9dk", "title" => "Edit `<dir>/greeting.rb`",
      "rawInput" => { "path" => "<dir>/greeting.rb" }, "locations" => [{ "path" => "<dir>/greeting.rb" }] },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_f9dk", "status" => "in_progress" },
    { "sessionUpdate" => "tool_call", "toolCallId" => "tc_s4gg", "title" => "Edit File", "kind" => "edit", "status" => "pending", "rawInput" => {} },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_f9dk", "status" => "completed",
      "content" => [{ "type" => "diff", "path" => "<dir>/greeting.rb", "oldText" => "class Greeting\n  def hello = \"hello\"\nend\n",
                      "newText" => "class Greeting\n  def hello = \"hello\"\n  def goodbye = \"goodbye\"\nend\n" }] },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_s4gg", "title" => "Edit `<dir>/farewell.rb`",
      "rawInput" => { "path" => "<dir>/farewell.rb" }, "locations" => [{ "path" => "<dir>/farewell.rb" }] },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_s4gg", "status" => "in_progress" },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_s4gg", "status" => "completed",
      "content" => [{ "type" => "diff", "path" => "<dir>/farewell.rb", "oldText" => "-- /dev/null",
                      "newText" => "++ b/<dir>/farewell.rb\nputs Greeting.new.goodbye" }] },
    { "sessionUpdate" => "tool_call", "toolCallId" => "tc_Upj4", "title" => "grep", "kind" => "search", "status" => "pending", "rawInput" => {} },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_Upj4", "title" => "grep \"goodbye\"",
      "rawInput" => { "pattern" => "goodbye", "path" => "<dir>" } },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_Upj4", "status" => "in_progress" },
    { "sessionUpdate" => "tool_call", "toolCallId" => "tc_8k6k", "title" => "Find", "kind" => "search", "status" => "pending", "rawInput" => {} },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_Upj4", "status" => "completed",
      "rawOutput" => { "totalMatches" => 3, "truncated" => false } },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_8k6k", "title" => "Find `*.rb`",
      "rawInput" => { "pattern" => "*.rb" }, "locations" => [{ "path" => "<dir>" }] },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_8k6k", "status" => "in_progress" },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_8k6k", "status" => "completed",
      "rawOutput" => { "totalFiles" => 2, "truncated" => false } },
    { "sessionUpdate" => "tool_call", "toolCallId" => "tc_Ste2", "title" => "`ls`", "kind" => "execute", "status" => "pending",
      "rawInput" => { "command" => "ls" } },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_Ste2", "status" => "in_progress" },
    { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_Ste2", "status" => "completed",
      "rawOutput" => { "exitCode" => 0, "stdout" => "farewell.rb\ngreeting.rb\nnotes.txt\n", "stderr" => "" } },
  ].freeze

  test "late-titled tool calls get an enriched line and completions an outcome line (ai-flow#109)" do
    Given "the probed cursor-agent stream: two interleaved edits, a grep, a find, a shell command"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = AcpFakeExecutor.new(server: FakeAcpServer.new(updates: PROBED_TOOL_STREAM))

    When "launching"
    output = capture_agent_stdout do
      AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new)
    end
    tool_lines = output.lines.map(&:chomp).select { |line| line.start_with?("[/build] → ", "[/build] ✓ ") }

    Then "one line per tool call as it arrives, the composed title when it lands, counts and exit codes on completion"
    tool_lines == [
      "[/build] → Read <dir>/greeting.rb",
      "[/build] → Edit File",
      "[/build] → Edit `<dir>/greeting.rb`",
      "[/build] → Edit File",
      "[/build] → Edit `<dir>/farewell.rb`",
      "[/build] → grep",
      "[/build] → grep \"goodbye\"",
      "[/build] → Find",
      "[/build] ✓ grep \"goodbye\" → 3 matches",
      "[/build] → Find `*.rb`",
      "[/build] ✓ Find `*.rb` → 2 files",
      "[/build] → `ls`",
      "[/build] ✓ `ls` → exit 0",
    ]
    !output.include?("def goodbye")
    !output.include?("notes.txt")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a tool_call_update repeating the printed title adds no line" do
    Given "an update whose title matches what tool_call already rendered"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(updates: [
      { "sessionUpdate" => "tool_call", "toolCallId" => "tc_1", "title" => "Read a.rb", "kind" => "read", "rawInput" => { "path" => "a.rb" } },
      { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_1", "title" => "Read a.rb", "status" => "in_progress" },
      { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_1", "status" => "completed", "rawOutput" => { "content" => "x" } },
    ])
    executor = AcpFakeExecutor.new(server: server)

    When "launching"
    output = capture_agent_stdout do
      AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
    end

    Then "one arrow line, no outcome line for a read"
    output.scan("[/ask] → Read a.rb").size == 1
    !output.include?("[/ask] ✓")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a titleless tool call renders its kind" do
    Given "a tool_call update with no title"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(updates: [
      { "sessionUpdate" => "tool_call", "kind" => "search", "title" => "" },
    ])
    executor = AcpFakeExecutor.new(server: server)

    When "launching"
    output = capture_agent_stdout do
      AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
    end

    Then
    output.include?("[/ask] → search")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a missing agent CLI raises the install pointer" do
    Given "an executor that fails the spawn with ENOENT"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = EnoentAcpExecutor.new

    When "launching and capturing the failure"
    error = begin
      AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
      nil
    rescue AiFlow::Agent::Error => e
      e
    end

    Then
    T.must(error).message.include?("agent CLI not found")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a spawn that dies before initialize is told by what it printed and its exit status" do
    Given "a container whose docker exec failed to start, said on stdout, exit 1"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DyingContainerAcpExecutor.new(lines: ["Error response from daemon: container abc is not running"], status: 1)

    When "launching and capturing the failure"
    error = begin
      AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
      nil
    rescue AiFlow::Agent::Error => e
      e
    end

    Then
    T.must(error).message ==
      "agent run failed: agent ended the stream during initialize; it printed: Error response from daemon: container abc is not running; exit 1"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "docker's own not-found — on stdout, exit 127 — is the install pointer too, naming the container as where the CLI was looked for" do
    Given "a container whose PATH has no cursor-agent"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DyingContainerAcpExecutor.new(
      lines: ["OCI runtime exec failed: exec failed: unable to start container process: exec: \"cursor-agent\": executable file not found in $PATH\r"],
      status: 127,
    )

    When "launching and capturing the failure"
    error = begin
      AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
      nil
    rescue AiFlow::Agent::Error => e
      e
    end

    Then
    T.must(error).message.include?("agent CLI not found in the project's container")
    T.must(error).message.include?("cursor-cli")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "launch runs the agent through the isolation seam" do
    Given "an agent over the fake ACP executor"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = AcpFakeExecutor.new

    When "launching"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "the one duplex call asked for isolation (a no-op when it is off)"
    executor.isolates == [true]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the spawn posture line names the agent user when isolated, the dispatcher otherwise" do
    Given "one executor reporting an isolation and one bare"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    isolated = IsolationReportingAcpExecutor.new
    bare = AcpFakeExecutor.new

    When "launching under both"
    isolated_out = capture_agent_stdout do
      AiFlow::Agent.new(executor: isolated).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
    end
    bare_out = capture_agent_stdout do
      AiFlow::Agent.new(executor: bare).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
    end

    Then "the run log states who executed the pass"
    isolated_out.include?("ai-flow agent spawn (/ask): user=ai-agent (plans#26) transport=acp")
    bare_out.include?("ai-flow agent spawn (/ask): user=(dispatcher) transport=acp")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the spawn posture line names the container under the container strategy (plans#61)" do
    Given "an executor reporting the container strategy"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = ContainerReportingAcpExecutor.new

    When "launching"
    out = capture_agent_stdout do
      AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
    end

    Then "the run log says where the pass ran, with no OS user to name"
    out.include?("ai-flow agent spawn (/ask): container (plans#61) transport=acp")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a silent failure points at the streamed log" do
    Given "a cancelled turn with no text and no stderr"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = AcpFakeExecutor.new(server: FakeAcpServer.new(result_text: "", stop_reason: "cancelled"))

    When "launching and capturing the failure"
    error = begin
      AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
      nil
    rescue AiFlow::Agent::Error => e
      e
    end

    Then
    T.must(error).message.include?("see the streamed agent log above")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # ---- permission policy (plans#33, decision 2) ----

  test "a force launch answers allow to a mutating permission request" do
    Given "a server that asks permission for an execute tool"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(permission_requests: [
      { "toolCall" => { "title" => "$ rake test", "kind" => "execute" },
        "options" => FakeAcpServer::DEFAULT_PERMISSION_OPTIONS },
    ])
    executor = AcpFakeExecutor.new(server: server)

    When "launching with force"
    AiFlow::Agent.new(executor: executor)
      .launch(prompt: "p", workdir: dir, command: AiFlow::Command::Edit.new, force: true)

    Then "the boundary is the OS user, not the tool gate"
    server.permission_answers == ["allow-once"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a non-force launch rejects mutating kinds and allows reads" do
    Given "a server asking for an execute and a read"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(permission_requests: [
      { "toolCall" => { "title" => "$ rm -rf build", "kind" => "execute" },
        "options" => FakeAcpServer::DEFAULT_PERMISSION_OPTIONS },
      { "toolCall" => { "title" => "Read secrets.yml", "kind" => "read" },
        "options" => FakeAcpServer::DEFAULT_PERMISSION_OPTIONS },
    ])
    executor = AcpFakeExecutor.new(server: server)

    When "launching without force"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then
    server.permission_answers == ["reject-once", "allow-once"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a non-force launch fails closed on unknown tool kinds" do
    Given "a permission request whose kind the allowlist has never seen"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(permission_requests: [
      { "toolCall" => { "title" => "Mystery operation", "kind" => "quantum_entangle" },
        "options" => FakeAcpServer::DEFAULT_PERMISSION_OPTIONS },
    ])
    executor = AcpFakeExecutor.new(server: server)
    agent = AiFlow::Agent.new(executor: executor)

    When "launching without force"
    agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "unknown means rejected — and surfaced, not silent"
    server.permission_answers == ["reject-once"]
    agent.wants.map(&:subject) == ["Mystery operation"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # ---- denial surfacing (plans#33) ----

  test "an isolated launch appends the WANTED contract to the prompt" do
    Given "an isolation-reporting executor"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = IsolationReportingAcpExecutor.new

    When "launching"
    AiFlow::Agent.new(executor: executor).launch(prompt: "do the task", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "the session prompt carries the task and the contract"
    T.must(executor.server.prompt_texts.fetch(0)).start_with?("do the task")
    T.must(executor.server.prompt_texts.fetch(0)).include?("WANTED: <path or capability>")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a non-isolated launch sends the prompt untouched" do
    Given "a plain executor (no isolation)"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = AcpFakeExecutor.new

    When "launching"
    AiFlow::Agent.new(executor: executor).launch(prompt: "do the task", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "the prompt is exactly the caller's"
    executor.server.prompt_texts == ["do the task"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "WANTED lines in the result collect as wants and are stripped from the returned text" do
    Given "a result carrying a want between answer lines"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(
      result_text: "done the work\nWANTED: /etc/hosts — needed to inspect DNS overrides\nall tests pass",
    )
    executor = AcpFakeExecutor.new(server: server)
    agent = AiFlow::Agent.new(executor: executor)

    When "launching"
    text = agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "the want is collected and the returned text no longer carries it"
    agent.wants.map(&:subject) == ["/etc/hosts"]
    agent.wants.map(&:reason) == ["needed to inspect DNS overrides"]
    agent.wants.map(&:channel) == [:declared]
    text == "done the work\nall tests pass"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "wants accumulate deduped across launches" do
    Given "two launches declaring the same want"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = AcpFakeExecutor.new(server: FakeAcpServer.new(result_text: "WANTED: jq — parse"))
    agent = AiFlow::Agent.new(executor: executor)

    When "launching twice"
    agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
    agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "one want survives"
    agent.wants.length == 1

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "denial signatures in tool output collect as observed wants" do
    Given "a tool_call_update whose output hit a permission wall"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(updates: [
      { "sessionUpdate" => "tool_call_update", "toolCallId" => "t1", "status" => "completed",
        "content" => [{ "type" => "content",
                        "content" => { "type" => "text", "text" => "ls: /Users/Shared/dev/ddc: Permission denied" } }] },
      { "sessionUpdate" => "agent_message_chunk", "content" => { "type" => "text", "text" => "done" } },
    ])
    executor = AcpFakeExecutor.new(server: server)
    agent = AiFlow::Agent.new(executor: executor)

    When "launching"
    text = agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "the denial is an observed want and the answer is untouched"
    agent.wants.map(&:subject) == ["/Users/Shared/dev/ddc"]
    agent.wants.map(&:channel) == [:observed]
    text == "done"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "denials in rawOutput stderr collect too — the live CLI's actual shape (probed 2026-09-12)" do
    Given "a tool_call_update carrying the denial in rawOutput, not content blocks"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(updates: [
      { "sessionUpdate" => "tool_call_update", "toolCallId" => "t1", "status" => "completed",
        "rawOutput" => { "exitCode" => 1, "stdout" => "",
                         "stderr" => "cat: /opt/blocked/file.txt: Permission denied\n" } },
      { "sessionUpdate" => "agent_message_chunk", "content" => { "type" => "text", "text" => "done" } },
    ])
    executor = AcpFakeExecutor.new(server: server)
    agent = AiFlow::Agent.new(executor: executor)

    When "launching"
    agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then
    agent.wants.map(&:subject) == ["/opt/blocked/file.txt"]
    agent.wants.map(&:channel) == [:observed]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an observed denial never duplicates a declared want on the same subject" do
    Given "the same path denied in tool output and declared WANTED"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(
      updates: [
        { "sessionUpdate" => "tool_call_update", "toolCallId" => "t1", "status" => "completed",
          "content" => [{ "type" => "content",
                          "content" => { "type" => "text", "text" => "cat: /etc/hosts: Permission denied" } }] },
        { "sessionUpdate" => "agent_message_chunk",
          "content" => { "type" => "text", "text" => "WANTED: /etc/hosts — DNS overrides\ndone" } },
      ],
    )
    executor = AcpFakeExecutor.new(server: server)
    agent = AiFlow::Agent.new(executor: executor)

    When "launching"
    agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "one want per subject; the declared channel wins the slot"
    agent.wants.map(&:subject) == ["/etc/hosts"]
    agent.wants.map(&:channel) == [:declared]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "stdout of a command that exited 0 is never a denial" do
    Given "a grep that succeeded and printed a source comment mentioning EPERM " \
          "(snappy's bin/test-integration.sh, caught live on snappy#189's /build)"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(updates: [
      { "sessionUpdate" => "tool_call_update", "toolCallId" => "t1", "status" => "completed",
        "rawOutput" => { "exitCode" => 0, "stderr" => "",
                         "stdout" => "bin/test-integration.sh:28:# or the next lane's rm -rf /x fails with EPERM.\n" } },
      { "sessionUpdate" => "agent_message_chunk", "content" => { "type" => "text", "text" => "done" } },
    ])
    executor = AcpFakeExecutor.new(server: server)
    agent = AiFlow::Agent.new(executor: executor)

    When "launching"
    agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "the command hit no wall, so nothing it printed is a want"
    agent.wants.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "stderr of a command that exited 0 still collects — a denial upstream of a pipe" do
    Given "`cat /denied | head`: the pipeline's exit is head's, the denial is on stderr"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(updates: [
      { "sessionUpdate" => "tool_call_update", "toolCallId" => "t1", "status" => "completed",
        "rawOutput" => { "exitCode" => 0, "stdout" => "",
                         "stderr" => "cat: /opt/blocked/file.txt: Permission denied\n" } },
      { "sessionUpdate" => "agent_message_chunk", "content" => { "type" => "text", "text" => "done" } },
    ])
    executor = AcpFakeExecutor.new(server: server)
    agent = AiFlow::Agent.new(executor: executor)

    When "launching"
    agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then
    agent.wants.map(&:subject) == ["/opt/blocked/file.txt"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a rejected permission request records as an observed want with the request's context" do
    Given "a non-force launch that gets asked for a mutating tool"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    server = FakeAcpServer.new(permission_requests: [
      { "toolCall" => { "title" => "$ chmod 777 /etc", "kind" => "execute" },
        "options" => FakeAcpServer::DEFAULT_PERMISSION_OPTIONS },
    ])
    executor = AcpFakeExecutor.new(server: server)
    agent = AiFlow::Agent.new(executor: executor)

    When "launching without force"
    agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)

    Then "the deny-with-context is a WANTED carrier"
    server.permission_answers == ["reject-once"]
    agent.wants.map(&:subject) == ["$ chmod 777 /etc"]
    agent.wants.map(&:channel) == [:observed]
    agent.wants.map(&:reason) == ["permission request rejected (non-force pass)"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "no mcp: section: no policy commands at all" do
    Given "a workdir whose config never mentions mcp"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = McpAcpExecutor.new(list_lines: ["unreal-mcp: not loaded (needs approval)\n"])

    When "launching"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new)

    Then "the launch never shells to the mcp CLI — approval already defaults closed"
    executor.stream_calls.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an explicit empty allowlist actively disables every visible server (deny-all)" do
    Given "mcp: {allow: []} and two visible servers"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "mcp:\n  allow: []\n")
    executor = McpAcpExecutor.new(
      list_lines: ["unreal-mcp: not loaded (needs approval)\n", "other: Error: Connection failed\n"],
    )

    When "launching"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new)
    actions = executor.stream_calls.map { |call| call[:argv][1..] }

    Then "every server is disabled — status colons never confuse the name parse"
    actions == [%w[mcp list], %w[mcp disable unreal-mcp], %w[mcp disable other]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "allowlisted servers are enabled (= approved), the rest disabled, under the agent's own seam" do
    Given "an allowlist naming one of two servers"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "mcp:\n  allow: [unreal-mcp]\n")
    executor = McpAcpExecutor.new(
      list_lines: ["unreal-mcp: not loaded (needs approval)\n", "other: ready\n"],
    )

    When "launching"
    AiFlow::Agent.new(executor: executor).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new)
    actions = executor.stream_calls.map { |call| call[:argv][1..] }

    Then "enable for the allowed, disable for the rest — all isolated, all in the workdir"
    actions == [%w[mcp list], %w[mcp enable unreal-mcp], %w[mcp disable other]]
    executor.stream_calls.all? { |call| call[:isolate] == true }
    executor.stream_calls.all? { |call| call[:chdir] == dir }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a failed mcp list warns and proceeds — the pass still runs, tool-less" do
    Given "an mcp-configured repo whose list call fails"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "mcp:\n  allow: [unreal-mcp]\n")
    executor = McpAcpExecutor.new(fail_on: ["mcp list"])
    agent = AiFlow::Agent.new(executor: executor)

    When "launching"
    output = capture_agent_stdout do
      agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new)
    end

    Then "no enable/disable is attempted, the warn line lands, the launch completes"
    executor.stream_calls.size == 1
    output.include?("mcp list failed")
    output.include?("proceeding without policy")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a failed enable warns and the remaining servers still converge" do
    Given "two servers where the first one's enable fails"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "mcp:\n  allow: [unreal-mcp]\n")
    executor = McpAcpExecutor.new(
      list_lines: ["unreal-mcp: not loaded\n", "other: ready\n"],
      fail_on: ["mcp enable"],
    )
    agent = AiFlow::Agent.new(executor: executor)

    When "launching"
    output = capture_agent_stdout do
      agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new)
    end

    Then "the failure is named and the disable still happens"
    output.include?("enable unreal-mcp failed — proceeding without it")
    executor.stream_calls.map { |call| call[:argv][1..] }.include?(%w[mcp disable other])

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "policy memoizes per workdir: a second launch issues no mcp commands" do
    Given "one agent, two launches in the same workdir"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "mcp:\n  allow: [unreal-mcp]\n")
    executor = McpAcpExecutor.new(list_lines: ["unreal-mcp: not loaded\n"])
    agent = AiFlow::Agent.new(executor: executor)

    When "launching twice"
    agent.launch(prompt: "p", workdir: dir, command: AiFlow::Command::Build.new)
    first_pass = executor.stream_calls.size
    agent.launch(prompt: "q", workdir: dir, command: AiFlow::Command::Build.new)

    Then "the converge ran once"
    first_pass == 2
    executor.stream_calls.size == 2

    Cleanup
    FileUtils.rm_rf(dir)
  end
end
