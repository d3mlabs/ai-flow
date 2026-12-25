# typed: strict
# frozen_string_literal: true

require "fileutils"
require "open3"

module AiFlow
  # Thin wrapper over the external CLIs ai-flow drives (gh, git, agent). The
  # one injectable boundary, so command orchestration is testable without real
  # subprocesses (same pattern as d3mlabs/dev's RunnerSetup::Executor).
  #
  # Env hygiene lives here (#46): every spawn starts from HarnessEnv.scrub —
  # the pre-activation environment — because per-call-site scrubbing kept
  # regrowing the leak (#38 was fixed agent-only, then #44 hit the invariants
  # shell-out that was added without it). gh/git are indifferent to the
  # bundler keys, and children that resolve a Ruby toolchain (agent, dev)
  # need them gone, so the clean env is the default for everyone; a caller's
  # env: overlay still wins key-by-key.
  #
  # Auth freshness lives here too: every spawn asks the TokenProvider for a
  # token (age-checked per call, see TokenProvider) and injects it into the
  # subprocess env — GH_TOKEN for gh, a git-config extraheader for git. Git
  # auth in particular must be per-invocation: actions/checkout bakes the
  # mint-time token into the repo's git config, which is exactly what expired
  # under the gh-34 long run, so the checkouts run with persist-credentials
  # off and this injection is the only git credential.
  class Executor
    extend T::Sig

    # The isolation posture the agent spawn runs under (plans#26), nil when
    # the OS-user split is off. Exposed for the launch's spawn-user log line
    # and the dispatcher's umask decision.
    #
    # @return [AiFlow::AgentIsolation, nil]
    sig { returns(T.nilable(AgentIsolation)) }
    attr_reader :isolation

    # @param token_provider [AiFlow::TokenProvider, nil] nil (local runs)
    #   means ambient auth — the developer's own gh/git login
    # @param isolation [AiFlow::AgentIsolation, nil] nil (the env default
    #   when the service env names no strategy) means the agent spawns as
    #   the dispatcher — today's behavior, local dev and tests unchanged
    sig { params(token_provider: T.nilable(TokenProvider), isolation: T.nilable(AgentIsolation)).void }
    def initialize(token_provider: nil, isolation: AgentIsolation.from_env)
      @token_provider = token_provider
      @isolation = isolation
    end

    # Open a freshly created (still empty) workspace parent to both
    # identities — the one seam commands call right after mktmpdir, before
    # populating. A no-op when isolation is off.
    #
    # @param dir [String]
    # @return [void]
    sig { params(dir: String).void }
    def share_workspace(dir)
      @isolation&.share_workspace(dir)
    end

    # The base directory for fresh workspaces — commands pass this to
    # Dir.mktmpdir. Isolation picks a world-traversable base (the agent
    # user must be able to reach the shared leaf); nil when isolation is
    # off, keeping mktmpdir's default.
    #
    # @return [String, nil]
    sig { returns(T.nilable(String)) }
    def workspace_base
      @isolation&.workspace_base
    end

    # Remove a workspace parent the command is done with — the counterpart
    # of share_workspace. When the agent is a separate identity the tree
    # holds files from both, and unlinking needs write permission on the
    # containing directory: a directory the agent created (its umask, no
    # group write) is one the dispatcher cannot empty. So the agent first
    # opens what it owns to the group (chmod skips what it does not own;
    # the dispatcher's own directories are already writable by it), then
    # the dispatcher removes the whole tree. One identity (no isolation,
    # or the container strategy's one uid) removes outright — and a spawn
    # through the container prefix in a tmpdir would only meet dev's
    # refusal, since no container holds that tree. Whatever still resists
    # is reported on stderr and left under the base — the command's work
    # is done by the time this runs, and a stray tmpdir is never worth
    # failing it for.
    #
    # @param dir [String] the parent share_workspace opened
    # @return [void]
    sig { params(dir: String).void }
    def release_workspace(dir)
      stream("chmod", "-R", "g+rwX", dir, isolate: true) { |_line| } if @isolation&.separate_identity?
      FileUtils.rm_rf(dir)
      return unless File.exist?(dir)

      leftovers = Dir.glob(File.join(dir, "**", "*"), File::FNM_DOTMATCH).reject { |path| File.directory?(path) }
      $stderr.puts "ai-flow: workspace #{dir} could not be fully removed; left behind: #{leftovers.join(", ")}"
    end

    # Unconditional re-mint (no-op without App credentials) — commands call
    # this entering their write phase so the final burst of pushes and
    # comment edits never runs on a token about to age out.
    #
    # @return [void]
    sig { void }
    def refresh_auth!
      @token_provider&.refresh!
    end

    # The auth overlay for an agent launch (plans#25): same shape as the
    # per-spawn default, but the token is read-only — installation-wide in
    # repositories (discovery reads across the org keep working) with a
    # zero write surface, so the arbitrary shell the agent runs under
    # --force can never push, comment, or merge. Callers pass it as the
    # env: overlay, which wins key-by-key over the default injection.
    #
    # @return [Hash{String => String}] empty without credentials (ambient)
    sig { returns(T::Hash[String, String]) }
    def agent_auth_env
      auth_overlay(@token_provider&.agent_token)
    end

    # @param argv [Array<String>] command and arguments
    # @param stdin [String, nil] data piped to the subprocess
    # @param chdir [String, nil] working directory
    # @param env [Hash{String => String, nil}] extra environment variables
    #   (a nil value unsets the key in the subprocess)
    # @return [Array(String, String, Boolean)] stdout, stderr, success?
    sig do
      params(
        argv: String,
        stdin: T.nilable(String),
        chdir: T.nilable(String),
        env: T::Hash[String, T.nilable(String)],
      ).returns([String, String, T::Boolean])
    end
    def capture(*argv, stdin: nil, chdir: nil, env: {})
      opts = {}
      opts[:stdin_data] = stdin if stdin
      opts[:chdir] = chdir if chdir
      # T.unsafe: variadic forwarding (env hash + *argv + **opts) is beyond
      # what Sorbet can check against Open3's sigs (srb.help/7019).
      out, err, status = T.unsafe(Open3).capture3(spawn_env(env), *argv, **opts)
      [out, err, status.success?]
    rescue Errno::ENOENT => e
      ["", e.message, false]
    end

    # Like capture, but yields stdout line by line as the subprocess emits
    # it — the live half of the Actions job log (a running step streams its
    # stdout to the run page). stdin is written on a thread so a large
    # prompt can't deadlock against a filling stdout pipe; stderr drains on
    # a thread for the same reason.
    #
    # @param argv [Array<String>] command and arguments
    # @param stdin [String, nil] data piped to the subprocess
    # @param chdir [String, nil] working directory
    # @param env [Hash{String => String, nil}] extra environment variables
    #   (a nil value unsets the key in the subprocess)
    # @param isolate [Boolean] spawn under the isolation posture when one is
    #   configured (plans#26) — only Agent#launch passes true; gh/git spawns
    #   stay the dispatcher's own
    # @yieldparam line [String] one stdout line, as emitted
    # @return [Array(String, Boolean, Integer or nil)] stderr, success?,
    #   and the exit status (nil when the child was signaled or never
    #   spawned)
    sig do
      params(
        argv: String,
        stdin: T.nilable(String),
        chdir: T.nilable(String),
        env: T::Hash[String, T.nilable(String)],
        isolate: T::Boolean,
        on_line: T.proc.params(line: String).void,
      ).returns([String, T::Boolean])
    end
    def stream(*argv, stdin: nil, chdir: nil, env: {}, isolate: false, &on_line)
      argv, full_env = compose_spawn(argv, chdir: chdir, env: env, isolate: isolate)
      opts = chdir ? { chdir: chdir } : {}
      err = T.let("", String)
      # T.unsafe: same variadic forwarding as capture (srb.help/7019).
      status = T.unsafe(Open3).popen3(full_env, *argv, **opts) do |stdin_io, stdout_io, stderr_io, wait_thread|
        writer = Thread.new do
          stdin_io.write(stdin) if stdin
          stdin_io.close
        rescue Errno::EPIPE
          # The subprocess died before reading the prompt; its stderr and
          # exit status carry the story.
        end
        drain = Thread.new { stderr_io.read }
        stdout_io.each_line { |line| yield line }
        writer.join
        err = drain.value.to_s
        wait_thread.value
      end
      [err, status.success?]
    rescue Errno::ENOENT => e
      [e.message, false]
    end

    # A bidirectional conversation with a subprocess: the block gets the
    # child's stdin and stdout and drives a dialogue over them; stderr
    # drains on a thread like stream. Isolation and env composition are
    # identical to stream, so the child runs under the same prefix and
    # scrubbed env. No command in ai-flow converses with its agent any more
    # (the launch is dev's, through `dev agent run`); the seam stays for a
    # subprocess that needs a dialogue rather than a one-shot stream.
    #
    # After the block returns, stdin closes; a child that lingers past
    # reap_timeout is TERMed, then KILLed — a hung child must never wedge
    # the dispatcher. Under a strategy whose child is only a client (dev's
    # exec into the container, plans#61), each signal also goes to the
    # process inside, named by the spawned argv[0], so it does not outlive
    # its client.
    #
    # @param argv [Array<String>] command and arguments
    # @param chdir [String, nil] working directory
    # @param env [Hash{String => String, nil}] extra environment variables
    # @param isolate [Boolean] spawn under the isolation posture (plans#26)
    # @param reap_timeout [Numeric] seconds to wait for a clean exit after
    #   stdin closes before escalating to signals
    # @yieldparam to_child [IO] the child's stdin (sync)
    # @yieldparam from_child [IO] the child's stdout
    # @return [Array(String, Boolean, Integer or nil)] stderr, success?,
    #   and the exit status (nil when the child was signaled or never
    #   spawned)
    sig do
      params(
        argv: String,
        chdir: T.nilable(String),
        env: T::Hash[String, T.nilable(String)],
        isolate: T::Boolean,
        reap_timeout: Numeric,
        blk: T.proc.params(to_child: IO, from_child: IO).void,
      ).returns([String, T::Boolean, T.nilable(Integer)])
    end
    def duplex(*argv, chdir: nil, env: {}, isolate: false, reap_timeout: 10, &blk)
      posture = isolate ? @isolation : nil
      process = File.basename(T.must(argv.first))
      argv, full_env = compose_spawn(argv, chdir: chdir, env: env, isolate: isolate)
      opts = chdir ? { chdir: chdir } : {}
      err = T.let("", String)
      # T.unsafe: same variadic forwarding as capture (srb.help/7019).
      status = T.unsafe(Open3).popen3(full_env, *argv, **opts) do |stdin_io, stdout_io, stderr_io, wait_thread|
        stdin_io.sync = true
        drain = Thread.new { stderr_io.read }
        begin
          yield stdin_io, stdout_io
        ensure
          stdin_io.close unless stdin_io.closed?
        end
        # Reap before draining: the stderr read only finishes when the
        # child exits, so a lingering child must be signaled first.
        reap(wait_thread, reap_timeout, posture: posture, process: process, chdir: chdir)
        err = drain.value.to_s
        wait_thread.value
      end
      # success? is nil (not false) for a signaled child — coerce. The
      # exit status rides beside the verdict: a child that dies before it
      # speaks is told by its code (127: the command was not found).
      [err, status.success? == true, status.exitstatus]
    rescue Errno::ENOENT => e
      [e.message, false, nil]
    end

    private

    # The one seam that turns a stream/duplex call into what popen3 runs —
    # argv and the full child env — so the isolation posture is composed
    # in exactly one place (plans#26). Under isolation the argv gains the
    # strategy's prefix (sudo, or dev's exec into the container) and the
    # env the strategy's overlay carries, and a chdir'd spawn gains the
    # workspace's safe.directory as the next GIT_CONFIG slot when the
    # strategy asks for one (#101): git refuses the dispatcher-owned
    # checkout for a different agent uid, and this is the only way to tell
    # it otherwise without writing a file. Appended after the full
    # composition so it lands behind whatever auth slot the provider or
    # the caller's overlay contributed, never on top of it.
    #
    # @param argv [Array<String>] command and arguments
    # @param chdir [String, nil] working directory
    # @param env [Hash{String => String, nil}] caller overrides
    # @param isolate [Boolean] spawn under the isolation posture when one is
    #   configured
    # @return [Array(Array<String>, Hash{String => String, nil})] argv and env
    sig do
      params(
        argv: T::Array[String],
        chdir: T.nilable(String),
        env: T::Hash[String, T.nilable(String)],
        isolate: T::Boolean,
      ).returns([T::Array[String], T::Hash[String, T.nilable(String)]])
    end
    def compose_spawn(argv, chdir:, env:, isolate:)
      isolation = isolate ? @isolation : nil
      return [argv, spawn_env(env)] unless isolation

      full_env = spawn_env(isolation.redirect_env.merge(env))
      safe_directory = chdir && isolation.safe_directory_config(chdir)
      full_env = append_git_config(full_env, *safe_directory) if safe_directory
      [isolation.spawn_prefix + argv, full_env]
    end

    # Add one entry to the env-borne git config list (git's `-c`
    # equivalent): slot N = the current GIT_CONFIG_COUNT, which then
    # advances. The count is read from the env being extended, so the
    # entry stacks behind whatever is already there.
    #
    # @param env [Hash{String => String, nil}] the env to extend
    # @param key [String] a git config key
    # @param value [String] its value
    # @return [Hash{String => String, nil}] a new env with the entry added
    sig do
      params(env: T::Hash[String, T.nilable(String)], key: String, value: String)
        .returns(T::Hash[String, T.nilable(String)])
    end
    def append_git_config(env, key, value)
      slot = env["GIT_CONFIG_COUNT"].to_i
      env.merge(
        "GIT_CONFIG_COUNT" => (slot + 1).to_s,
        "GIT_CONFIG_KEY_#{slot}" => key,
        "GIT_CONFIG_VALUE_#{slot}" => value,
      )
    end

    # Escalating child reap: clean exit within the window, then TERM, then
    # KILL. Signals go through `rescue nil` — the child may exit between
    # the join and the kill.
    #
    # @param wait_thread [Process::Waiter]
    # @param timeout [Numeric] seconds per escalation step
    # @param posture [AiFlow::AgentIsolation, nil] the strategy this spawn
    #   ran under, nil when it ran as the dispatcher
    # @param process [String] the spawned argv[0]'s basename — what the
    #   strategy's kill names inside
    # @param chdir [String, nil] the spawn's workspace, where the kill runs
    # @return [void]
    sig do
      params(
        wait_thread: Thread,
        timeout: Numeric,
        posture: T.nilable(AgentIsolation),
        process: String,
        chdir: T.nilable(String),
      ).void
    end
    def reap(wait_thread, timeout, posture:, process:, chdir:)
      return if wait_thread.join(timeout)

      pid = T.unsafe(wait_thread).pid
      signal_agent("TERM", pid, posture: posture, process: process, chdir: chdir)
      return if wait_thread.join(timeout)

      signal_agent("KILL", pid, posture: posture, process: process, chdir: chdir)
      wait_thread.join
    end

    # One escalation step, delivered both ways: inside first, through the
    # strategy's kill when it has one (the agent is the target; its client
    # follows on its own), then to the child, which is what guarantees the
    # wait ends. A kill inside that fails is said on stderr and never
    # raised — the run's work is done by now, and the line is the one
    # trace of an agent left running in its container; pkill matching
    # nothing (the agent already gone) is silent, as it should be.
    #
    # @param signal [String] TERM or KILL
    # @param pid [Integer] the spawn's child
    # @param posture [AiFlow::AgentIsolation, nil]
    # @param process [String]
    # @param chdir [String, nil]
    # @return [void]
    sig do
      params(
        signal: String,
        pid: Integer,
        posture: T.nilable(AgentIsolation),
        process: String,
        chdir: T.nilable(String),
      ).void
    end
    def signal_agent(signal, pid, posture:, process:, chdir:)
      kill = posture&.agent_kill(signal: signal, process: process)
      if kill
        # T.unsafe: splatting a runtime-sized argv (srb.help/7019).
        _out, err, ok = T.unsafe(self).capture(*kill, chdir: chdir)
        failure = err.strip.lines.first&.strip.to_s
        $stderr.puts "ai-flow: the agent's in-container #{signal} failed: #{failure}" if !ok && !failure.empty?
      end
      best_effort_kill(signal, pid)
    end

    # A signal that tolerates losing the race: the child may exit between
    # the liveness check and the kill.
    #
    # @param signal [String]
    # @param pid [Integer]
    # @return [void]
    sig { params(signal: String, pid: Integer).void }
    def best_effort_kill(signal, pid)
      Process.kill(signal, pid)
      nil
    rescue StandardError
      nil
    end

    # The full env overlay for one spawn: harness scrub as the base, auth on
    # top, the caller's explicit overrides last.
    #
    # @param env [Hash{String => String, nil}] caller overrides
    # @return [Hash{String => String, nil}]
    sig { params(env: T::Hash[String, T.nilable(String)]).returns(T::Hash[String, T.nilable(String)]) }
    def spawn_env(env)
      HarnessEnv.scrub.merge(auth_env).merge(env)
    end

    # The per-spawn auth overlay. GH_TOKEN covers gh (the agent's own gh
    # calls inherit it too — the agent only ever sees short-lived
    # installation tokens, never the App key); the GIT_CONFIG_* triplet is
    # git's env-borne `-c` equivalent, kept off argv so the token never
    # shows in process listings. Empty in ambient mode.
    #
    # @return [Hash{String => String}]
    sig { returns(T::Hash[String, String]) }
    def auth_env
      auth_overlay(@token_provider&.token)
    end

    # @param token [String, nil]
    # @return [Hash{String => String}] empty when there is no token
    sig { params(token: T.nilable(String)).returns(T::Hash[String, String]) }
    def auth_overlay(token)
      return {} unless token

      basic = ["x-access-token:#{token}"].pack("m0")
      {
        "GH_TOKEN" => token,
        "GIT_CONFIG_COUNT" => "1",
        "GIT_CONFIG_KEY_0" => "http.#{server_url}/.extraheader",
        "GIT_CONFIG_VALUE_0" => "AUTHORIZATION: basic #{basic}",
      }
    end

    # @return [String]
    sig { returns(String) }
    def server_url
      ENV["GITHUB_SERVER_URL"] || "https://github.com"
    end
  end
end
