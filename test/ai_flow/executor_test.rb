# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "rbconfig"
require "etc"
require "tmpdir"
require "fileutils"

# A provider stub with a scripted token sequence — observable freshness
# without real minting. Subclasses the real class so sorbet-runtime's sig
# checks accept it at the injection seam.
class ScriptedTokenProvider < AiFlow::TokenProvider
  attr_reader :refreshes

  def initialize(tokens)
    @tokens = tokens
    @current = tokens.first
    @refreshes = 0
  end

  def token
    @current
  end

  def refresh!
    @refreshes += 1
    @current = @tokens[@refreshes] || @tokens.last
  end

  def agent_token
    "#{@current}_read_only"
  end
end unless defined?(ScriptedTokenProvider)

# A benign stand-in for the sudo re-exec: /usr/bin/env with a marker
# assignment proves the prefix preceded the argv without real sudo (which
# only the runner-box smoke test exercises), and a marker key on the
# overlay proves it was applied — the real overlay's one key may already be
# in the host env of a test run that itself runs under isolation, so its
# presence in a child says nothing. Subclasses the host-user strategy so
# sorbet-runtime's sig checks accept it at the injection seam.
class MarkerIsolation < AiFlow::AgentIsolation::HostUser
  def spawn_prefix
    ["/usr/bin/env", "AI_FLOW_ISOLATION_MARKER=yes"]
  end

  def redirect_env
    super.merge("AI_FLOW_OVERLAY_MARKER" => "yes")
  end
end unless defined?(MarkerIsolation)

# The same stand-in for the container strategy: `dev container exec` needs
# a containerized checkout and a running engine (the snappy smoke's
# business), so the prefix is swapped for a marker and everything the
# Executor composes around it stays real.
class MarkerContainerIsolation < AiFlow::AgentIsolation::Container
  def spawn_prefix
    ["/usr/bin/env", "AI_FLOW_ISOLATION_MARKER=container"]
  end
end unless defined?(MarkerContainerIsolation)

# The container strategy with its in-container kill swapped for a recorder:
# each kill appends "<signal> <process> <cwd>" to a log file, so the reap's
# escalation inside the wall is observable without a container. The kill
# runs as a real subprocess through the Executor, as dev's would.
class RecordingKillIsolation < MarkerContainerIsolation
  attr_reader :log

  def initialize(log, fail_with: nil)
    super()
    @log = log
    @fail_with = fail_with
  end

  def agent_kill(signal:, process:)
    script = if @fail_with
      "warn #{@fail_with.inspect}; exit 127"
    else
      "File.write(ARGV[0], ARGV[1] + ' ' + ARGV[2] + ' ' + Dir.pwd + \"\\n\", mode: 'a')"
    end
    [RbConfig.ruby, "-e", script, @log, signal, process]
  end
end unless defined?(RecordingKillIsolation)

transform!(RSpock::AST::Transformation)
class AiFlow::ExecutorTest < Minitest::Test
  RUBY = RbConfig.ruby

  test "every spawn gets the harness scrub — bundler and toolchain activation never leak (#46)" do
    Given "a harness-polluted process env"
    saved = ENV["RBENV_VERSION"]
    ENV["RBENV_VERSION"] = "9.9.9"
    executor = AiFlow::Executor.new

    When "capturing with no caller env at all"
    out, _err, ok = executor.capture(RUBY, "-e", 'print [ENV["RBENV_VERSION"], ENV["BUNDLE_GEMFILE"]].inspect')

    Then "the child sees the pre-activation environment, not the dispatcher's"
    ok
    out == [nil, Bundler.original_env["BUNDLE_GEMFILE"]].inspect

    Cleanup
    saved.nil? ? ENV.delete("RBENV_VERSION") : ENV["RBENV_VERSION"] = saved
  end

  test "stream applies the same default scrub" do
    Given "a harness-polluted process env"
    saved = ENV["RBENV_VERSION"]
    ENV["RBENV_VERSION"] = "9.9.9"
    executor = AiFlow::Executor.new

    When "streaming with no caller env"
    lines = []
    _err, ok = executor.stream(RUBY, "-e", 'puts ENV["RBENV_VERSION"].inspect') { |line| lines << line.chomp }

    Then
    ok
    lines == ["nil"]

    Cleanup
    saved.nil? ? ENV.delete("RBENV_VERSION") : ENV["RBENV_VERSION"] = saved
  end

  test "a caller env override outranks the scrub" do
    Given "a caller that explicitly wants a scrubbed key back"
    saved = ENV["RBENV_VERSION"]
    ENV["RBENV_VERSION"] = "9.9.9"
    executor = AiFlow::Executor.new

    When "capturing with the key in the caller env"
    out, = executor.capture(RUBY, "-e", 'print ENV["RBENV_VERSION"]', env: { "RBENV_VERSION" => "kept" })

    Then
    out == "kept"

    Cleanup
    saved.nil? ? ENV.delete("RBENV_VERSION") : ENV["RBENV_VERSION"] = saved
  end

  test "capture injects GH_TOKEN and env-borne git auth from the provider" do
    Given "an executor with a token provider"
    provider = ScriptedTokenProvider.new(["ghs_alpha"])
    executor = AiFlow::Executor.new(token_provider: provider)

    When "capturing a subprocess that prints its auth env"
    out, _err, ok = executor.capture(
      RUBY, "-e", 'puts ENV["GH_TOKEN"]; puts ENV["GIT_CONFIG_KEY_0"]; puts ENV["GIT_CONFIG_VALUE_0"]',
    )
    lines = out.split("\n")

    Then "the token reaches gh and git through env, never argv"
    ok
    lines.fetch(0) == "ghs_alpha"
    lines.fetch(1).start_with?("http.")
    lines.fetch(1).end_with?("/.extraheader")
    lines.fetch(2) == "AUTHORIZATION: basic #{["x-access-token:ghs_alpha"].pack("m0")}"

    Cleanup
    nil
  end

  test "each capture re-asks the provider — a refresh between calls changes the injected token" do
    Given "an executor whose provider rotates on refresh"
    provider = ScriptedTokenProvider.new(%w[ghs_alpha ghs_beta])
    executor = AiFlow::Executor.new(token_provider: provider)

    When "capturing, refreshing, capturing again"
    first, = executor.capture(RUBY, "-e", 'print ENV["GH_TOKEN"]')
    executor.refresh_auth!
    second, = executor.capture(RUBY, "-e", 'print ENV["GH_TOKEN"]')

    Then "the second spawn carries the fresh token"
    first == "ghs_alpha"
    second == "ghs_beta"
    provider.refreshes == 1

    Cleanup
    nil
  end

  test "without a provider no auth env is injected and refresh_auth! is a no-op" do
    Given "a bare executor"
    executor = AiFlow::Executor.new

    When "capturing a subprocess that lists its GIT_CONFIG_* slots"
    executor.refresh_auth!
    out, _err, ok = executor.capture(
      RUBY, "-e", 'print ENV.select { |key, _| key.start_with?("GIT_CONFIG_") }.sort.inspect',
    )

    Then "the child sees exactly the slots this process inherited — none added"
    # Compared against our own env rather than asserted empty: under
    # actions/checkout the job already carries GIT_CONFIG_KEY_0 and the
    # dispatcher must pass it through (ai-flow#166).
    ok
    out == ENV.select { |key, _| key.start_with?("GIT_CONFIG_") }.sort.inspect

    Cleanup
    nil
  end

  test "caller env overrides merge on top of the auth env" do
    Given "an executor with a provider and a caller-supplied variable"
    provider = ScriptedTokenProvider.new(["ghs_alpha"])
    executor = AiFlow::Executor.new(token_provider: provider)

    When "capturing with an extra env var"
    out, = executor.capture(
      RUBY, "-e", 'print [ENV["GH_TOKEN"], ENV["EXTRA"]].join(",")',
      env: { "EXTRA" => "hello" },
    )

    Then "both are present"
    out == "ghs_alpha,hello"

    Cleanup
    nil
  end

  test "agent_auth_env carries the read-only token in the same env shape as the default injection" do
    Given "an executor with a token provider"
    provider = ScriptedTokenProvider.new(["ghs_alpha"])
    executor = AiFlow::Executor.new(token_provider: provider)

    When "building the agent's auth overlay"
    env = executor.agent_auth_env

    Then "GH_TOKEN and the git extraheader both carry the read-only token"
    env.fetch("GH_TOKEN") == "ghs_alpha_read_only"
    env.fetch("GIT_CONFIG_VALUE_0") ==
      "AUTHORIZATION: basic #{["x-access-token:ghs_alpha_read_only"].pack("m0")}"

    Cleanup
    nil
  end

  test "a spawn with the agent overlay overrides the default full-permission injection" do
    Given "an executor with a token provider"
    provider = ScriptedTokenProvider.new(["ghs_alpha"])
    executor = AiFlow::Executor.new(token_provider: provider)

    When "capturing with the agent overlay as the caller env"
    out, = executor.capture(RUBY, "-e", 'print ENV["GH_TOKEN"]', env: executor.agent_auth_env)

    Then "the child sees the read-only token, not the dispatcher's"
    out == "ghs_alpha_read_only"

    Cleanup
    nil
  end

  test "without a provider the agent overlay is empty — ambient auth stays ambient" do
    Given "a bare executor"
    executor = AiFlow::Executor.new

    When "building the agent's auth overlay"
    env = executor.agent_auth_env

    Then
    env.empty?

    Cleanup
    nil
  end

  test "stream injects the same auth env" do
    Given "an executor with a token provider"
    provider = ScriptedTokenProvider.new(["ghs_alpha"])
    executor = AiFlow::Executor.new(token_provider: provider)

    When "streaming a subprocess that prints its token"
    lines = []
    _err, ok = executor.stream(RUBY, "-e", 'puts ENV["GH_TOKEN"]') { |line| lines << line.chomp }

    Then
    ok
    lines == ["ghs_alpha"]

    Cleanup
    nil
  end

  test "stream(isolate: true) prepends the spawn prefix and applies the agent overlay" do
    Given "an executor with a benign injected isolation"
    isolation = MarkerIsolation.new(user: "ai-agent", group: "ai")
    executor = AiFlow::Executor.new(isolation: isolation)

    When "streaming isolated"
    lines = []
    _err, ok = executor.stream(
      RUBY, "-e", 'puts [ENV["AI_FLOW_ISOLATION_MARKER"], ENV["AI_FLOW_OVERLAY_MARKER"]].join(",")',
      isolate: true,
    ) { |line| lines << line.chomp }

    Then "the prefix ran ahead of the argv and the overlay reached the child"
    ok
    lines == ["yes,yes"]

    Cleanup
    nil
  end

  # ai-flow#107: the agent's gem env is the caller's — dev's per-project gem
  # home under the data root (dev#294) — so an isolated spawn exports no
  # gem or bundler key of its own.
  test "an isolated stream leaves the gem env as the caller's" do
    Given "an executor with an isolation configured and a caller gem home"
    isolation = MarkerIsolation.new(user: "ai-agent", group: "ai")
    executor = AiFlow::Executor.new(isolation: isolation)
    gem_home = Dir.mktmpdir("ai-flow-gem-home-")

    When "streaming isolated with the gem home in the caller env"
    lines = []
    _err, ok = executor.stream(
      RUBY, "-e", 'puts [ENV["GEM_HOME"], ENV.key?("BUNDLE_PATH")].join(",")',
      env: { "GEM_HOME" => gem_home }, isolate: true,
    ) { |line| lines << line.chomp }

    Then "GEM_HOME is what the caller said; no BUNDLE_PATH appears"
    ok
    lines == ["#{gem_home},false"]

    Cleanup
    FileUtils.rm_rf(gem_home)
  end

  test "a non-isolated stream never picks up the prefix or the agent overlay" do
    Given "an executor with an isolation configured"
    isolation = MarkerIsolation.new(user: "ai-agent", group: "ai")
    executor = AiFlow::Executor.new(isolation: isolation)

    When "streaming without isolate:"
    lines = []
    executor.stream(
      RUBY, "-e", 'puts [ENV.key?("AI_FLOW_ISOLATION_MARKER"), ENV.key?("AI_FLOW_OVERLAY_MARKER")].join(",")',
    ) { |line| lines << line.chomp }

    Then "gh/git spawns stay the dispatcher's own"
    lines == ["false,false"]

    Cleanup
    nil
  end

  test "isolate: true without configured isolation is a no-op — local runs unchanged" do
    Given "an executor with isolation off"
    executor = AiFlow::Executor.new(isolation: nil)

    When "streaming isolated"
    lines = []
    _err, ok = executor.stream(RUBY, "-e", 'puts "ran"', isolate: true) { |line| lines << line.chomp }

    Then
    ok
    lines == ["ran"]

    Cleanup
    nil
  end

  # The GIT_CONFIG_* slots as the child sees them, one "KEY=VALUE" per line
  # in slot order, so a test can assert the whole list at once.
  GIT_CONFIG_DUMP = <<~RUBY
    count = ENV.fetch("GIT_CONFIG_COUNT", "0").to_i
    puts count
    count.times { |i| puts ENV["GIT_CONFIG_KEY_\#{i}"] + "=" + ENV["GIT_CONFIG_VALUE_\#{i}"] }
  RUBY

  test "an isolated stream adds a safe.directory slot for the workspace behind the auth header (#101)" do
    Given "an executor with isolation and a token provider, and a workspace under a symlinked base"
    isolation = MarkerIsolation.new(user: "ai-agent", group: "ai")
    executor = AiFlow::Executor.new(token_provider: ScriptedTokenProvider.new(["ghs_alpha"]), isolation: isolation)
    dir = Dir.mktmpdir("ai-flow-safe-dir-", "/tmp")

    When "streaming isolated in the workspace, with the agent overlay as the caller env"
    lines = []
    _err, ok = executor.stream(
      RUBY, "-e", GIT_CONFIG_DUMP, chdir: dir, env: executor.agent_auth_env, isolate: true,
    ) { |line| lines << line.chomp }

    Then "the header keeps slot 0, safe.directory takes slot 1 on the realpath, and the count covers both"
    ok
    lines.fetch(0) == "2"
    lines.fetch(1).start_with?("http.https://github.com/.extraheader=AUTHORIZATION: basic ")
    lines.fetch(2) == "safe.directory=#{File.realpath(dir)}"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "without a token the safe.directory slot is the only one — the count stays honest (#101)" do
    Given "an executor with isolation and ambient auth"
    isolation = MarkerIsolation.new(user: "ai-agent", group: "ai")
    executor = AiFlow::Executor.new(isolation: isolation)
    dir = Dir.mktmpdir("ai-flow-safe-dir-", "/tmp")

    When "streaming isolated in the workspace"
    lines = []
    executor.stream(RUBY, "-e", GIT_CONFIG_DUMP, chdir: dir, isolate: true) { |line| lines << line.chomp }

    Then
    lines == ["1", "safe.directory=#{File.realpath(dir)}"]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#61 D3: under the container strategy the dispatcher on the host
  # and the agent in the container are one uid over one bind-mounted tree,
  # so the strategy asks for no safe.directory and the composition adds
  # none — the auth header stays the only slot.
  test "a container-strategy stream in a workspace runs behind the prefix with no safe.directory slot" do
    Given "an executor with the container strategy and a token provider, in a workspace"
    executor = AiFlow::Executor.new(
      token_provider: ScriptedTokenProvider.new(["ghs_alpha"]), isolation: MarkerContainerIsolation.new,
    )
    dir = Dir.mktmpdir("ai-flow-container-dir-", "/tmp")

    When "streaming isolated in the workspace"
    lines = []
    _err, ok = executor.stream(
      RUBY, "-e", "puts ENV[\"AI_FLOW_ISOLATION_MARKER\"]\n#{GIT_CONFIG_DUMP}",
      chdir: dir, env: executor.agent_auth_env, isolate: true,
    ) { |line| lines << line.chomp }

    Then "the prefix ran ahead of the argv; slot 0 is the header and the count stops there"
    ok
    lines.fetch(0) == "container"
    lines.fetch(1) == "1"
    lines.fetch(2).start_with?("http.https://github.com/.extraheader=AUTHORIZATION: basic ")
    lines.length == 3

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a non-isolated stream in a workspace gets no safe.directory slot — one uid, the check never fires (#101)" do
    Given "an executor with isolation configured and a token provider"
    isolation = MarkerIsolation.new(user: "ai-agent", group: "ai")
    executor = AiFlow::Executor.new(token_provider: ScriptedTokenProvider.new(["ghs_alpha"]), isolation: isolation)
    dir = Dir.mktmpdir("ai-flow-safe-dir-", "/tmp")

    When "streaming in the workspace without isolate:"
    lines = []
    executor.stream(RUBY, "-e", GIT_CONFIG_DUMP, chdir: dir) { |line| lines << line.chomp }

    Then "only the auth header"
    lines.fetch(0) == "1"
    lines.none? { |line| line.start_with?("safe.directory=") }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "duplex(isolate: true) carries the same safe.directory slot as stream (#101)" do
    Given "an executor with isolation and a token provider"
    isolation = MarkerIsolation.new(user: "ai-agent", group: "ai")
    executor = AiFlow::Executor.new(token_provider: ScriptedTokenProvider.new(["ghs_alpha"]), isolation: isolation)
    dir = Dir.mktmpdir("ai-flow-safe-dir-", "/tmp")

    When "reading the child's git config slots through duplex"
    lines = []
    executor.duplex(
      RUBY, "-e", "$stdout.sync = true\n#{GIT_CONFIG_DUMP}",
      chdir: dir, env: executor.agent_auth_env, isolate: true,
    ) { |_to_child, from_child| from_child.each_line { |line| lines << line.chomp } }

    Then
    lines.fetch(0) == "2"
    lines.fetch(2) == "safe.directory=#{File.realpath(dir)}"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "duplex round-trips: the block writes the child's stdin and reads its stdout" do
    Given "a child that answers each stdin line"
    executor = AiFlow::Executor.new

    When "conversing through duplex"
    answer = T.let(nil, T.nilable(String))
    err, ok = executor.duplex(RUBY, "-e", '$stdout.sync = true; $stdout.puts "pong:" + $stdin.gets.chomp') do |to_child, from_child|
      to_child.puts "ping"
      to_child.flush
      answer = from_child.gets.to_s.chomp
    end

    Then "the answer came back and the child exited clean"
    ok
    answer == "pong:ping"
    err.empty?

    Cleanup
    nil
  end

  test "duplex returns the child's exit status beside the verdict: a spawn that dies before it speaks is told by its code — #{code}" do
    Given "a bare executor"
    executor = AiFlow::Executor.new

    When "the child exits with that code without a word"
    _err, ok, status = executor.duplex(RUBY, "-e", "exit #{code}") { |_to_child, from_child| from_child.read }

    Then
    ok == verdict
    status == code

    Cleanup
    nil

    Where
    code | verdict
    0    | true
    127  | false
  end

  test "duplex(isolate: true) runs under the spawn prefix like stream" do
    Given "an executor with a benign injected isolation"
    isolation = MarkerIsolation.new(user: "ai-agent", group: "ai")
    executor = AiFlow::Executor.new(isolation: isolation)

    When "reading the child's env through duplex"
    line = T.let(nil, T.nilable(String))
    _err, ok = executor.duplex(
      RUBY, "-e", '$stdout.sync = true; puts ENV["AI_FLOW_ISOLATION_MARKER"].to_s',
      isolate: true,
    ) do |_to_child, from_child|
      line = from_child.gets.to_s.chomp
    end

    Then
    ok
    line == "yes"

    Cleanup
    nil
  end

  test "duplex on a missing binary degrades to the ENOENT message, not a raise" do
    Given "an executor"
    executor = AiFlow::Executor.new

    When "spawning a binary that does not exist"
    err, ok = executor.duplex("/no/such/binary-#{Process.pid}") { |_to_child, _from_child| nil }

    Then
    !ok
    err.include?("No such file")

    Cleanup
    nil
  end

  test "duplex reaps a child that ignores stdin EOF instead of hanging" do
    Given "a child that sleeps far past the reap window"
    executor = AiFlow::Executor.new

    When "the block finishes while the child lingers"
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    _err, ok = executor.duplex(RUBY, "-e", "sleep 60", reap_timeout: 0.2) { |_to_child, _from_child| nil }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    Then "duplex returned promptly with the kill reflected in the status"
    !ok
    elapsed < 30

    Cleanup
    nil
  end

  test "duplex escalates to KILL when the child shrugs off TERM" do
    Given "a child that traps TERM and keeps sleeping"
    executor = AiFlow::Executor.new

    When "the reap window passes twice"
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    _err, ok = executor.duplex(
      RUBY, "-e", 'trap("TERM") {}; sleep 60',
      reap_timeout: 0.2,
    ) { |_to_child, _from_child| nil }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    Then "KILL ends it and duplex still returns promptly"
    !ok
    elapsed < 30

    Cleanup
    nil
  end

  # plans#61 D4: under the container strategy the spawn's child is dev's
  # exec into the container — a client whose death stops at the wall. Each
  # escalation step also delivers the signal inside, from the workspace
  # (dev resolves the container from the cwd), naming the agent by the
  # spawned argv[0].
  test "under the container strategy the reap signals the agent inside at each step — TERM, then KILL, from the workspace" do
    Given "a container-strategy executor with a recording kill, a workspace, and a child that shrugs off TERM"
    dir = Dir.mktmpdir("ai-flow-executor-kill-")
    log = File.join(dir, "kills.log")
    executor = AiFlow::Executor.new(isolation: RecordingKillIsolation.new(log))

    When "the reap window passes twice"
    _err, ok = executor.duplex(
      RUBY, "-e", 'trap("TERM") {}; sleep 60',
      chdir: dir, isolate: true, reap_timeout: 0.2,
    ) { |_to_child, _from_child| nil }

    Then "both signals went inside, in order, with the agent's name and the workspace as cwd"
    !ok
    File.read(log).lines.map(&:chomp) == [
      "TERM #{File.basename(RUBY)} #{File.realpath(dir)}",
      "KILL #{File.basename(RUBY)} #{File.realpath(dir)}",
    ]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a child that exits clean on stdin EOF is never killed inside — the exec'd agent is gone with its client" do
    Given "a container-strategy executor with a recording kill and a child that exits on EOF"
    dir = Dir.mktmpdir("ai-flow-executor-kill-")
    log = File.join(dir, "kills.log")
    executor = AiFlow::Executor.new(isolation: RecordingKillIsolation.new(log))

    When "the block finishes"
    _err, ok = executor.duplex(
      RUBY, "-e", "$stdin.read",
      chdir: dir, isolate: true, reap_timeout: 5,
    ) { |_to_child, _from_child| nil }

    Then "clean exit, no kill recorded"
    ok
    !File.exist?(log)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a non-isolated duplex never reaches for the strategy's kill" do
    Given "a container-strategy executor with a recording kill and a lingering child spawned without isolate:"
    dir = Dir.mktmpdir("ai-flow-executor-kill-")
    log = File.join(dir, "kills.log")
    executor = AiFlow::Executor.new(isolation: RecordingKillIsolation.new(log))

    When "the reap escalates"
    _err, ok = executor.duplex(RUBY, "-e", "sleep 60", chdir: dir, reap_timeout: 0.2) { |_to_child, _from_child| nil }

    Then "the child was reaped by signal alone"
    !ok
    !File.exist?(log)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # The kill inside is best-effort like the signals outside: a container
  # without pkill, or dev refusing, must not fail a run whose agent work is
  # done — but it is the one trace of an agent left running in the
  # container (the parent plan's pile-up tripwire), so it is said on stderr.
  test "an in-container kill that fails is reported on stderr and the reap still finishes by signal" do
    Given "a container-strategy executor whose kill fails the way a missing pkill does"
    dir = Dir.mktmpdir("ai-flow-executor-kill-")
    log = File.join(dir, "kills.log")
    executor = AiFlow::Executor.new(isolation: RecordingKillIsolation.new(log, fail_with: 'exec: "pkill": executable file not found'))

    When "the reap escalates"
    ok = T.let(nil, T.nilable(T::Boolean))
    err = capture_io do
      _err, ok = executor.duplex(RUBY, "-e", "sleep 60", chdir: dir, isolate: true, reap_timeout: 0.2) { |_to_child, _from_child| nil }
    end.last

    Then "duplex returned, the failure is named once per signal attempted"
    ok == false
    err.include?("ai-flow: the agent's in-container TERM failed: exec: \"pkill\": executable file not found")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "the reap's kill tolerates a child that exited in the race window" do
    Given "a pid that is already fully reaped"
    executor = AiFlow::Executor.new
    pid = Process.spawn(RUBY, "-e", "exit 0")
    Process.wait(pid)

    When "signaling it (ESRCH under the hood)"
    executor.send(:best_effort_kill, "TERM", pid)

    Then "the race loss is silent"
    true

    Cleanup
    nil
  end

  test "share_workspace applies the isolation's group share to a fresh dir" do
    Given "an executor with a real isolation and a fresh workspace parent"
    group = T.must(Etc.getgrgid(Process.gid)).name
    isolation = AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: group)
    executor = AiFlow::Executor.new(isolation: isolation)
    dir = Dir.mktmpdir("ai-flow-executor-share-")

    When "sharing it"
    executor.share_workspace(dir)

    Then
    format("%o", File.stat(dir).mode & 0o7777) == "2770"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "workspace_base delegates to the isolation" do
    Given "an executor with a real isolation"
    group = T.must(Etc.getgrgid(Process.gid)).name
    isolation = AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: group)
    executor = AiFlow::Executor.new(isolation: isolation)

    Expect "the isolation's world-traversable base"
    executor.workspace_base == "/tmp"
  end

  test "under the container strategy the workspace seams are the no-isolation ones — one uid, no share, default base" do
    Given "an executor with the container strategy and a fresh dir"
    executor = AiFlow::Executor.new(isolation: AiFlow::AgentIsolation::Container.new)
    dir = Dir.mktmpdir("ai-flow-executor-container-")
    mode_before = File.stat(dir).mode

    When "sharing it"
    executor.share_workspace(dir)

    Then "nothing changed, and mktmpdir's default base stands"
    File.stat(dir).mode == mode_before
    executor.workspace_base.nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "workspace_base is nil without isolation — mktmpdir keeps its default" do
    Given "an executor with isolation off"
    executor = AiFlow::Executor.new(isolation: nil)

    Expect "nil — mktmpdir's default base stands"
    executor.workspace_base.nil?
  end

  test "share_workspace without isolation leaves the dir alone" do
    Given "an executor with isolation off and a fresh dir"
    executor = AiFlow::Executor.new(isolation: nil)
    dir = Dir.mktmpdir("ai-flow-executor-share-")
    before = File.stat(dir).mode

    When "sharing it"
    executor.share_workspace(dir)

    Then
    File.stat(dir).mode == before

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "release_workspace removes a populated workspace parent" do
    Given "an executor with isolation off and a populated workspace"
    executor = AiFlow::Executor.new(isolation: nil)
    dir = Dir.mktmpdir("ai-flow-executor-release-")
    FileUtils.mkdir_p(File.join(dir, "repo", "share", "skill"))
    File.write(File.join(dir, "repo", "share", "skill", "SKILL.md"), "x")

    When "releasing it"
    executor.release_workspace(dir)

    Then "nothing is left"
    !File.exist?(dir)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "release_workspace under isolation empties the parent as the agent, then removes the leaf itself" do
    Given "an executor with a benign isolation and a populated workspace"
    isolation = MarkerIsolation.new(user: "ai-agent", group: "ai")
    executor = AiFlow::Executor.new(isolation: isolation)
    dir = Dir.mktmpdir("ai-flow-executor-release-")
    FileUtils.mkdir_p(File.join(dir, "repo", "share", "skill"))
    File.write(File.join(dir, "repo", "share", "skill", "SKILL.md"), "x")

    When "releasing it"
    executor.release_workspace(dir)

    Then "nothing is left"
    !File.exist?(dir)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#61 D3: the release's first half (the agent opening what it owns
  # to the group) exists for a second identity. Under the container
  # strategy there is none, and a spawn through the container prefix in a
  # tmpdir would only meet dev's refusal — so no spawn at all. The prefix
  # here leaves a real trace when taken, which is how the two strategies
  # are told apart without mocking the executor.
  test "release_workspace spawns the agent-side chmod only for a separate identity — #{strategy} #{verdict}" do
    Given "a populated workspace and a strategy whose prefix leaves a trace when taken"
    dir = Dir.mktmpdir("ai-flow-executor-release-")
    trace = File.join(Dir.mktmpdir("ai-flow-executor-trace-"), "spawned")
    isolation = isolation_class.new(**isolation_args)
    isolation.define_singleton_method(:spawn_prefix) { ["sh", "-c", "touch #{trace}; exec \"$@\"", "sh"] }
    executor = AiFlow::Executor.new(isolation: isolation)
    FileUtils.mkdir_p(File.join(dir, "repo", "share"))
    File.write(File.join(dir, "repo", "share", "SKILL.md"), "x")

    When "releasing it"
    executor.release_workspace(dir)

    Then "the tree is gone either way; the prefix was taken exactly when the identity is separate"
    !File.exist?(dir)
    File.exist?(trace) == spawned

    Cleanup
    FileUtils.rm_rf(dir) if dir
    FileUtils.rm_rf(File.dirname(trace)) if trace

    Where
    strategy      | isolation_class                       | isolation_args                        | spawned | verdict
    "HostUser"    | AiFlow::AgentIsolation::HostUser      | { user: "ai-agent", group: "ai" }     | true    | "spawns"
    "Container"   | AiFlow::AgentIsolation::Container     | {}                                    | false   | "does not"
  end

  test "a workspace the dispatcher cannot fully remove is reported, never raised — the build already finished" do
    Given "a workspace with a directory nobody may unlink from"
    executor = AiFlow::Executor.new(isolation: nil)
    dir = Dir.mktmpdir("ai-flow-executor-release-")
    locked = File.join(dir, "repo", "share", "skill")
    FileUtils.mkdir_p(locked)
    File.write(File.join(locked, "SKILL.md"), "x")
    File.chmod(0o555, locked)

    When "releasing it"
    err = capture_io { executor.release_workspace(dir) }.last

    Then "the leftover is named on stderr and the file is still there"
    err.include?(dir)
    err.include?("SKILL.md")
    File.exist?(File.join(locked, "SKILL.md"))

    Cleanup
    File.chmod(0o755, locked)
    FileUtils.rm_rf(dir)
  end
end
