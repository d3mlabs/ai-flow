# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "support/fakes"
require "json"
require "tmpdir"
require "fileutils"
require "stringio"

# Plays a `dev agent run --json` stream for the launch: the canned lines,
# the exit status and stderr. The spawn's prompt file is read while it
# exists (the block runs before the lines replay), so the test can see
# what the agent would have been handed. `git rev-parse --git-path
# info/exclude` answers as git would for a checkout that has a .git dir.
class DevAgentExecutor < FakeDevExecutor
  attr_reader :prompt_seen

  def capture(*argv, stdin: nil, chdir: nil, env: {})
    if argv.take(3) == %w[git rev-parse --git-path]
      git_dir = File.join(chdir.to_s, ".git")
      return [File.join(git_dir, "info", "exclude"), "", Dir.exist?(git_dir)]
    end
    super
  end

  def stream(*argv, stdin: nil, chdir: nil, env: {}, isolate: false, &blk)
    prompt_path = argv.fetch(argv.index("run") + 1)
    @prompt_seen = File.exist?(prompt_path) ? File.read(prompt_path) : nil
    super
  end
end unless defined?(DevAgentExecutor)

# Reports an isolation posture without real sudo or env, so the launch's
# spawn-user log line and the prompt contract are observable.
class HostUserDevAgentExecutor < DevAgentExecutor
  def isolation
    AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: "ai")
  end
end unless defined?(HostUserDevAgentExecutor)

# Reports the container strategy the same way (plans#61).
class ContainerDevAgentExecutor < DevAgentExecutor
  def isolation
    AiFlow::AgentIsolation::Container.new
  end
end unless defined?(ContainerDevAgentExecutor)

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

  # The block's value, its progress lines swallowed.
  def quietly
    result = nil
    capture_agent_stdout { result = yield }
    result
  end

  # One line of dev's stream.
  def ev(kind, **fields)
    JSON.generate({ "schema" => "dev.agent.stream/1", "event" => kind }.merge(fields.transform_keys(&:to_s)))
  end

  # A `session/update` notification's params, as dev relays them.
  def update(payload)
    ev("update", update: { "sessionId" => "s1", "update" => payload })
  end

  # A complete turn: dev starts, the agent reaches for one tool, dev ends.
  def turn(text: "done", model: "claude-fable-5-1", tools: [{ "sessionUpdate" => "tool_call", "toolCallId" => "t1", "title" => "Read a.rb", "kind" => "read" }])
    [ev("start", provider: "cursor", model: model, model_source: "checkout", resume: nil)] +
      tools.map { |tool| update(tool) } +
      [ev("end", session: "s1", stop_reason: "end_turn", model: model, resumes: 0, text: text)]
  end

  def launch(executor, dir, command: AiFlow::Command::Ask.new, prompt: "p", force: false, policy_root: dir, agent: nil)
    agent ||= AiFlow::Agent.new(executor: executor, path: "")
    agent.launch(prompt: prompt, workdir: dir, command: command, force: force, policy_root: policy_root)
  end

  test "a launch is `dev agent run <prompt file> --cwd <checkout> --json` under the read-only auth overlay, isolated, in the checkout" do
    Given "a checkout and a dev that completes a turn"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DevAgentExecutor.new(stream_lines: turn(text: "the answer"))

    When "launching"
    text = quietly { launch(executor, dir) }

    Then "dev's argv, the spawn's posture, and the end event's text as the result"
    executor.streamed_commands == ["dev agent run #{File.join(dir, ".ai-flow-prompt.md")} --cwd #{dir} --json"]
    executor.streams.first.chdir == dir
    executor.streams.first.env == { "GH_TOKEN" => "ghs_agent" }
    executor.streams.first.isolate == true
    text == "the answer"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the prompt is written into the checkout for the spawn's duration, excluded from git, and removed after" do
    Given "a git checkout"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    FileUtils.mkdir_p(File.join(dir, ".git", "info"))
    executor = DevAgentExecutor.new(stream_lines: turn)

    When "launching twice"
    capture_agent_stdout do
      launch(executor, dir, prompt: "first task")
      launch(executor, dir, prompt: "second task")
    end

    Then "the agent saw the prompt; the file is gone; info/exclude names it once"
    executor.prompt_seen == "second task"
    !File.exist?(File.join(dir, ".ai-flow-prompt.md"))
    File.read(File.join(dir, ".git", "info", "exclude")) == "/.ai-flow-prompt.md\n"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a workdir that is no git checkout gets the prompt file and no exclude entry" do
    Given "a bare directory"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DevAgentExecutor.new(stream_lines: turn)

    When "launching"
    capture_agent_stdout { launch(executor, dir, prompt: "task") }

    Then
    executor.prompt_seen == "task"
    !Dir.exist?(File.join(dir, ".git"))
    !File.exist?(File.join(dir, ".ai-flow-prompt.md"))

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a force pass passes --force; a non-force pass does not" do
    Given "a dev that completes a turn"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DevAgentExecutor.new(stream_lines: turn)

    When "launching both ways"
    capture_agent_stdout do
      launch(executor, dir, command: AiFlow::Command::Build.new, force: true)
      launch(executor, dir, command: AiFlow::Command::Ask.new)
    end

    Then
    executor.streamed_commands.fetch(0).end_with?("--json --force")
    executor.streamed_commands.fetch(1).end_with?("--json")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the repo policy names the model, passed as --model: #{name}" do
    Given "a config and a command"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, config) if config
    executor = DevAgentExecutor.new(stream_lines: turn)

    When "launching"
    capture_agent_stdout { launch(executor, dir, command: command) }

    Then
    executor.streamed_commands.fetch(0).end_with?(tail)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    name                    | config                                       | command                     | tail
    "no config"             | nil                                          | AiFlow::Command::Ask.new    | "--json"
    "a per-command model"   | "models:\n  build: opus\n"                   | AiFlow::Command::Build.new  | "--json --model opus"
    "another command"       | "models:\n  build: opus\n"                   | AiFlow::Command::Ask.new    | "--json"
    "the command key wins"  | "models:\n  default: gpt-5\n  build: opus\n" | AiFlow::Command::Build.new  | "--json --model opus"
    "the default blanket"   | "models:\n  default: gpt-5\n  build: opus\n" | AiFlow::Command::Ask.new    | "--json --model gpt-5"
    "blank links fall through" | "models:\n  default: gpt-5\n  ask: \"\"\n" | AiFlow::Command::Ask.new   | "--json --model gpt-5"
    "a blank default" | "models:\n  default: \"\"\n" | AiFlow::Command::Ask.new | "--json"
  end

  test "DEV_AGENT_MODEL wins over the file; AI_FLOW_MODEL still selects, with one deprecation notice per run" do
    Given "a config and both overrides in turn"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "models:\n  default: gpt-5\n")
    executor = DevAgentExecutor.new(stream_lines: turn)
    agent = AiFlow::Agent.new(executor: executor, path: "")

    When "launching under DEV_AGENT_MODEL, then twice under AI_FLOW_MODEL alone"
    ENV["DEV_AGENT_MODEL"] = "dev-model"
    dev_output = capture_agent_stdout { launch(executor, dir, agent: agent) }
    ENV.delete("DEV_AGENT_MODEL")
    ENV["AI_FLOW_MODEL"] = "legacy-model"
    legacy_output = capture_agent_stdout do
      launch(executor, dir, agent: agent)
      launch(executor, dir, agent: agent)
    end

    Then
    executor.streamed_commands.fetch(0).end_with?("--model dev-model")
    executor.streamed_commands.fetch(1).end_with?("--model legacy-model")
    executor.streamed_commands.fetch(2).end_with?("--model legacy-model")
    !dev_output.include?("deprecated")
    legacy_output.scan("::notice::ai-flow: AI_FLOW_MODEL is deprecated — set DEV_AGENT_MODEL instead").size == 1

    Cleanup
    ENV.delete("DEV_AGENT_MODEL")
    ENV.delete("AI_FLOW_MODEL")
    FileUtils.rm_rf(dir)
  end

  test "policy_root resolves the model from the source checkout, not the execution workdir (#49)" do
    Given "a workdir with one policy and a policy root with another"
    workdir = Dir.mktmpdir("ai-flow-agent-test-")
    root = Dir.mktmpdir("ai-flow-agent-test-root-")
    write_config(workdir, "models:\n  default: workdir-model\n")
    write_config(root, "models:\n  default: root-model\n")
    executor = DevAgentExecutor.new(stream_lines: turn)

    When "launching"
    capture_agent_stdout { launch(executor, workdir, policy_root: root) }

    Then
    executor.streamed_commands.fetch(0).end_with?("--cwd #{workdir} --json --model root-model")

    Cleanup
    FileUtils.rm_rf(workdir)
    FileUtils.rm_rf(root)
  end

  test "models_used records what dev ran on, per command, every launch — dev's start event corrects the prediction" do
    Given "a config naming a model dev will not honour (its own override wins there)"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "models:\n  build: opus\n")
    executor = DevAgentExecutor.new(stream_lines: turn(model: "host-override"))
    agent = AiFlow::Agent.new(executor: executor, path: "")

    When "launching /build twice and /ask once"
    capture_agent_stdout do
      launch(executor, dir, command: AiFlow::Command::Build.new, agent: agent)
      launch(executor, dir, command: AiFlow::Command::Build.new, agent: agent)
      launch(executor, dir, command: AiFlow::Command::Ask.new, agent: agent)
    end

    Then "three entries, dev's name on each, the earlier never erased"
    agent.models_used == {
      AiFlow::Command::Build.new => [AiFlow::ModelSelection::Named.new("host-override"), AiFlow::ModelSelection::Named.new("host-override")],
      AiFlow::Command::Ask.new => [AiFlow::ModelSelection::Named.new("host-override")],
    }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a start event without a model records the provider's default" do
    Given "dev resolving no model"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DevAgentExecutor.new(stream_lines: turn(model: nil))
    agent = AiFlow::Agent.new(executor: executor, path: "")

    When "launching"
    output = capture_agent_stdout { launch(executor, dir, agent: agent) }

    Then
    agent.models_used == { AiFlow::Command::Ask.new => [AiFlow::ModelSelection::AccountDefault.new] }
    output.include?("[/ask] dev agent: provider cursor, model (provider default) (checkout)")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "model_for is pure and public: the dispatcher's prediction through the same chain" do
    Given "a config"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "models:\n  default: gpt-5\n  edit: opus\n")
    agent = AiFlow::Agent.new(executor: DevAgentExecutor.new, path: "")

    Expect
    agent.model_for(AiFlow::Command::Edit.new, dir) == AiFlow::ModelSelection::Named.new("opus")
    agent.model_for(AiFlow::Command::Ask.new, dir) == AiFlow::ModelSelection::Named.new("gpt-5")
    agent.model_for(AiFlow::Command::Ask.new, Dir.tmpdir) == AiFlow::ModelSelection::AccountDefault.new

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "invalid repo config fails loudly, naming the file: #{name}" do
    Given "a broken .github/ai-flow.yml"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, content)

    When "launching"
    launch(DevAgentExecutor.new(stream_lines: turn), dir)

    Then
    e = raises AiFlow::RepoConfig::Error
    e.message.include?(".github/ai-flow.yml")

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    name              | content
    "invalid YAML"    | "models: [unclosed\n"
    "a non-mapping"   | "- just\n- a list\n"
  end

  test "a retired config key prints one notice naming where it lives now" do
    Given "a config still setting mcp.allow"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    write_config(dir, "mcp:\n  allow: [unreal-mcp]\n")

    When "launching"
    output = capture_agent_stdout { launch(DevAgentExecutor.new(stream_lines: turn), dir) }

    Then
    output.include?("::notice::ai-flow: .github/ai-flow.yml sets `mcp.allow`, which ai-flow no longer reads — the MCP allowlist is `agent: mcp: allow:` in the repo's dev.yml, read by dev")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the run log names the model, the posture and the transport before the stream, then groups prompt and result" do
    Given "a dev that completes a turn"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DevAgentExecutor.new(stream_lines: turn(text: "the answer"))

    When "launching"
    output = capture_agent_stdout { launch(executor, dir, prompt: "do it") }

    Then
    output.include?("ai-flow model (/ask): (dev's resolution: the checkout's, the deployment's, the provider's)\n")
    output.include?("ai-flow agent spawn (/ask): user=(dispatcher) transport=dev agent run\n")
    output.include?("::group::ai-flow agent prompt (/ask)\ndo it\n::endgroup::\n")
    output.include?("[/ask] dev agent: provider cursor, model claude-fable-5-1 (checkout)\n")
    output.include?("::group::ai-flow agent final result (/ask)\nthe answer\n::endgroup::\n")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The live stream's tool shape (ai-flow#109, captured over ACP): Edit/grep/
  # Find tool_calls arrive before their arguments have streamed (bare
  # title, empty rawInput) and the composed title on a later
  # tool_call_update; completions carry rawOutput counts and exit codes.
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
    Given "the probed stream relayed by dev: two interleaved edits, a grep, a find, a shell command"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DevAgentExecutor.new(stream_lines: turn(tools: PROBED_TOOL_STREAM))

    When "launching"
    output = capture_agent_stdout { launch(executor, dir, command: AiFlow::Command::Build.new, force: true) }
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

  test "a tool_call_update repeating the printed title adds no line; a titleless tool call renders its kind; unknown kinds render nothing" do
    Given "three such updates"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DevAgentExecutor.new(stream_lines: turn(tools: [
      { "sessionUpdate" => "tool_call", "toolCallId" => "tc_1", "title" => "Read a.rb", "kind" => "read", "rawInput" => { "path" => "a.rb" } },
      { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_1", "title" => "Read a.rb", "status" => "in_progress" },
      { "sessionUpdate" => "tool_call_update", "toolCallId" => "tc_1", "status" => "completed", "rawOutput" => { "content" => "x" } },
      { "sessionUpdate" => "tool_call", "kind" => "search", "title" => "" },
      { "sessionUpdate" => "some_future_kind", "payload" => 1 },
      { "sessionUpdate" => "agent_message_chunk", "content" => { "type" => "text", "text" => "partial" } },
    ]))

    When "launching"
    output = capture_agent_stdout { launch(executor, dir) }

    Then
    output.scan("[/ask] → Read a.rb").size == 1
    !output.include?("[/ask] ✓")
    output.include?("[/ask] → search")
    !output.include?("some_future_kind")
    !output.include?("partial")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "skill and rule reads render as knowledge lines and accumulate deduped; non-read calls under those paths stay generic" do
    Given "reads of a skill and a rule, a repeat, and a grep under the skills dir"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DevAgentExecutor.new(stream_lines: turn(tools: [
      { "sessionUpdate" => "tool_call", "toolCallId" => "t1", "kind" => "read", "title" => "Read SKILL.md",
        "locations" => [{ "path" => "/home/u/.cursor/skills/test-hygiene/SKILL.md" }] },
      { "sessionUpdate" => "tool_call", "toolCallId" => "t2", "kind" => "read", "title" => "Read rule",
        "rawInput" => { "path" => "#{dir}/.cursor/rules/learnings-index.mdc" } },
      { "sessionUpdate" => "tool_call", "toolCallId" => "t3", "kind" => "read", "title" => "Read SKILL.md",
        "locations" => [{ "path" => "/home/u/.cursor/skills/test-hygiene/SKILL.md" }] },
      { "sessionUpdate" => "tool_call", "toolCallId" => "t4", "kind" => "search", "title" => "grep skills",
        "locations" => [{ "path" => "/home/u/.cursor/skills/test-hygiene/" }] },
    ]))
    agent = AiFlow::Agent.new(executor: executor, path: "")

    When "launching"
    output = capture_agent_stdout { launch(executor, dir, agent: agent) }

    Then
    agent.knowledge_applied == ["test-hygiene", "learnings-index"]
    output.scan("[/ask] knowledge: test-hygiene").size == 2
    output.include?("[/ask] → grep skills")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "WANTED lines in the result collect as declared wants and are stripped from the returned text; wants dedupe across launches" do
    Given "two turns ending on the same want"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    text = "Did what I could.\nWANTED: /opt/secret — to read the config"
    executor = DevAgentExecutor.new(stream_lines: turn(text: text))
    agent = AiFlow::Agent.new(executor: executor, path: "")

    When "launching twice"
    results = quietly { [launch(executor, dir, agent: agent), launch(executor, dir, agent: agent)] }

    Then
    results == ["Did what I could.", "Did what I could."]
    agent.wants.map(&:subject) == ["/opt/secret"]
    agent.wants.map(&:channel) == [:declared]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "denial signatures in tool output collect as observed wants: #{name}" do
    Given "a tool_call_update carrying a denial where the live CLI puts it"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DevAgentExecutor.new(stream_lines: turn(tools: [payload]))
    agent = AiFlow::Agent.new(executor: executor, path: "")

    When "launching"
    capture_agent_stdout { launch(executor, dir, agent: agent) }

    Then
    agent.wants.map(&:subject) == subjects
    agent.wants.map(&:channel) == subjects.map { :observed }

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    name                  | payload | subjects
    "a content block"     | { "sessionUpdate" => "tool_call_update", "toolCallId" => "t1", "status" => "completed", "content" => [{ "type" => "content", "content" => { "type" => "text", "text" => "ls: /Users/Shared/dev/ddc: Permission denied" } }] } | ["/Users/Shared/dev/ddc"]
    "rawOutput stderr"    | { "sessionUpdate" => "tool_call_update", "toolCallId" => "t1", "status" => "completed", "rawOutput" => { "exitCode" => 1, "stdout" => "", "stderr" => "ls: /Users/Shared/dev/ddc: Permission denied" } } | ["/Users/Shared/dev/ddc"]
    "stdout of exit 0"    | { "sessionUpdate" => "tool_call_update", "toolCallId" => "t1", "status" => "completed", "rawOutput" => { "exitCode" => 0, "stdout" => "ls: /Users/Shared/dev/ddc: Permission denied", "stderr" => "" } } | []
    "stderr of exit 0"    | { "sessionUpdate" => "tool_call_update", "toolCallId" => "t1", "status" => "completed", "rawOutput" => { "exitCode" => 0, "stdout" => "", "stderr" => "ls: /Users/Shared/dev/ddc: Permission denied" } } | ["/Users/Shared/dev/ddc"]
  end

  test "an observed denial never duplicates a declared want on the same subject — the declared reason wins" do
    Given "a denial in tool output and a WANTED line for the same path"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DevAgentExecutor.new(stream_lines: turn(
      tools: [{ "sessionUpdate" => "tool_call_update", "toolCallId" => "t1", "status" => "completed",
                "rawOutput" => { "exitCode" => 1, "stderr" => "cat: /opt/secret: Permission denied" } }],
      text: "WANTED: /opt/secret — the config lives there",
    ))
    agent = AiFlow::Agent.new(executor: executor, path: "")

    When "launching"
    capture_agent_stdout { launch(executor, dir, agent: agent) }

    Then
    agent.wants.size == 1
    agent.wants.first&.channel == :declared
    agent.wants.first&.reason == "the config lives there"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "dev's decision events: an allow counts the tool; a rejection records an observed want with the request's context" do
    Given "a turn where dev allowed one request and rejected another"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DevAgentExecutor.new(stream_lines: [
      ev("start", provider: "cursor", model: "m", model_source: "default", resume: nil),
      ev("decision", kind: "read", title: "Read a.rb", decision: "allow"),
      ev("decision", kind: "execute", title: "`rm -rf build`", decision: "reject"),
      ev("end", session: "s1", stop_reason: "end_turn", model: "m", resumes: 0, text: "done"),
    ])
    agent = AiFlow::Agent.new(executor: executor, path: "")

    When "launching"
    output = capture_agent_stdout { launch(executor, dir, agent: agent) }

    Then
    output.include?("[/ask] permission: allow read (Read a.rb)")
    output.include?("[/ask] permission: reject execute (`rm -rf build`)")
    agent.wants.map(&:subject) == ["`rm -rf build`"]
    agent.wants.first&.reason == "permission request rejected (non-force pass)"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "dev's resume events count as transport resumes; notices and raw lines print as they come" do
    Given "a turn dev resumed twice, picking up an earlier session, with a notice and a stray line"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DevAgentExecutor.new(stream_lines: [
      ev("start", provider: "cursor", model: "m", model_source: "default", resume: "s0"),
      ev("resume", attempt: 1, error: "ConnectError: [unavailable] read ECONNRESET", backoff_seconds: 2),
      "a line of another shape",
      ev("notice", text: "MCP server unreal-mcp disabled by dev.yml"),
      ev("resume", attempt: 2, error: "ConnectError: [unavailable] read ECONNRESET", backoff_seconds: 4),
      ev("end", session: "s1", stop_reason: "end_turn", model: "m", resumes: 2, text: "done"),
    ])
    agent = AiFlow::Agent.new(executor: executor, path: "")

    When "launching"
    output = capture_agent_stdout { launch(executor, dir, agent: agent) }

    Then
    agent.transport_resumes == ["ConnectError: [unavailable] read ECONNRESET"] * 2
    output.include?("[/ask] dev agent: provider cursor, model m (default), resuming session s0\n")
    output.include?("[/ask] transport error (ConnectError: [unavailable] read ECONNRESET) — dev resumes the turn in-session (resume 1) in 2s")
    output.include?("[/ask] dev agent: MCP server unreal-mcp disabled by dev.yml")
    output.include?("a line of another shape\n")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a failed run raises with dev's stderr and the stop reason; silent failures point at the log" do
    Given "three failing devs"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    told = DevAgentExecutor.new(stream_lines: [
      ev("end", session: "s1", stop_reason: "refusal", model: "m", resumes: 0, text: "I cannot"),
    ], stream_ok: false, stream_err: "dev: agent stopped: refusal\n")
    textual = DevAgentExecutor.new(stream_lines: [
      ev("end", session: "s1", stop_reason: "max_tokens", model: "m", resumes: 0, text: "Error: Upgrade your plan to continue"),
    ], stream_ok: false)
    silent = DevAgentExecutor.new(stream_ok: false)

    When "launching each"
    told_error = assert_raises(AiFlow::Agent::Error) { capture_agent_stdout { launch(told, dir) } }
    textual_error = assert_raises(AiFlow::Agent::Error) { capture_agent_stdout { launch(textual, dir) } }
    silent_error = assert_raises(AiFlow::Agent::Error) { capture_agent_stdout { launch(silent, dir) } }

    Then
    told_error.message == "agent run failed: (stop: refusal) dev: agent stopped: refusal"
    textual_error.message == "agent run failed: (stop: max_tokens) Error: Upgrade your plan to continue"
    silent_error.message == "agent run failed: see the streamed agent log above"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a dev without the verb is refused with the install line: #{name}" do
    Given "what the spawn said"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    executor = DevAgentExecutor.new(stream_ok: ok, stream_err: stderr)

    When "launching"
    capture_agent_stdout { launch(executor, dir) }

    Then
    e = raises AiFlow::Agent::DevVerbMissingError
    e.message.include?("which this runner's dev lacks (#{stderr.lines.first&.strip})")
    e.message.include?("`brew install d3mlabs/d3mlabs/dev`")

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    name                 | stderr                                                  | ok
    "an older dev"       | "dev: Command 'agent run' not found\n"                  | true
    "an older dev, bare" | "dev: Command 'agent' not found\nrun `dev help`\n"      | false
    "no dev at all"      | "No such file or directory - dev\n"                     | false
  end

  test "a mutating pass whose turn made no tool call raises, carrying the agent's text — an answer, not work (dev#860)" do
    Given "a force pass whose turn only spoke"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    spoke = DevAgentExecutor.new(stream_lines: turn(text: "Upgrade your plan to continue", tools: []))
    mute = DevAgentExecutor.new(stream_lines: turn(text: "", tools: []))
    worked = DevAgentExecutor.new(stream_lines: turn(text: "edited", tools: [
      { "sessionUpdate" => "tool_call", "toolCallId" => "t1", "title" => "Edit a.rb", "kind" => "edit" },
    ]))

    When "launching each as /build --force, and the first as a non-force /ask"
    spoke_error = assert_raises(AiFlow::Agent::Error) do
      capture_agent_stdout { launch(spoke, dir, command: AiFlow::Command::Build.new, force: true) }
    end
    mute_error = assert_raises(AiFlow::Agent::Error) do
      capture_agent_stdout { launch(mute, dir, command: AiFlow::Command::Build.new, force: true) }
    end
    worked_text = quietly { launch(worked, dir, command: AiFlow::Command::Build.new, force: true) }
    asked_text = quietly { launch(spoke, dir) }

    Then
    spoke_error.message == "agent run made no tool call on a pass meant to change the checkout — an answer, not work: Upgrade your plan to continue"
    mute_error.message.end_with?("an answer, not work: see the streamed agent log above")
    worked_text == "edited"
    asked_text == "Upgrade your plan to continue"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "an isolated launch appends the WANTED contract to the prompt and names the posture; a plain one sends it untouched" do
    Given "a host-user executor, a container one, and a plain one"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    host_user = HostUserDevAgentExecutor.new(stream_lines: turn)
    container = ContainerDevAgentExecutor.new(stream_lines: turn)
    plain = DevAgentExecutor.new(stream_lines: turn)

    When "launching on each"
    host_output = capture_agent_stdout { launch(host_user, dir, prompt: "do the task") }
    container_output = capture_agent_stdout { launch(container, dir, prompt: "do the task") }
    capture_agent_stdout { launch(plain, dir, prompt: "do the task") }

    Then
    host_user.prompt_seen&.start_with?("do the task\n\nPERMISSION BOUNDARIES: you run as the unprivileged user `ai-agent`")
    host_user.prompt_seen&.include?("WANTED: <path or capability>")
    host_output.include?("ai-flow agent spawn (/ask): user=ai-agent (plans#26) transport=dev agent run")
    container.prompt_seen&.include?("you run inside the project's container")
    container_output.include?("ai-flow agent spawn (/ask): container (plans#61) transport=dev agent run")
    plain.prompt_seen == "do the task"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a bare `dev` is resolved through the dispatcher's PATH for the spawn sudo runs; the container keeps it bare; an unresolvable name stays bare" do
    Given "a PATH dir holding an executable dev"
    dir = Dir.mktmpdir("ai-flow-agent-test-")
    bin = Dir.mktmpdir("ai-flow-agent-test-bin-")
    dev = File.join(bin, "dev")
    File.write(dev, "#!/bin/sh\n")
    File.chmod(0o755, dev)
    host_user = HostUserDevAgentExecutor.new(stream_lines: turn)
    container = ContainerDevAgentExecutor.new(stream_lines: turn)
    unresolved = HostUserDevAgentExecutor.new(stream_lines: turn)

    When "launching through each"
    capture_agent_stdout do
      AiFlow::Agent.new(executor: host_user, path: bin).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
      AiFlow::Agent.new(executor: container, path: bin).launch(prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new)
      AiFlow::Agent.new(executor: unresolved, path: Dir.mktmpdir("ai-flow-agent-test-empty-")).launch(
        prompt: "p", workdir: dir, command: AiFlow::Command::Ask.new,
      )
    end

    Then
    host_user.streams.first.argv.first == dev
    container.streams.first.argv.first == "dev"
    unresolved.streams.first.argv.first == "dev"

    Cleanup
    FileUtils.rm_rf(dir)
    FileUtils.rm_rf(bin)
  end
end
