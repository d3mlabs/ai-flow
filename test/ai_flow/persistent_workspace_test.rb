# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class AiFlow::PersistentWorkspaceTest < Minitest::Test
  # Records git/gh invocations; the lock and the workspace dirs are real
  # files (the flock semantics under test are kernel behavior, never
  # mocked). `fail_on` substrings make matching command lines fail — the
  # unhealthy-worktree path. `isolation` is the spawn strategy the
  # workspace reads its form from: nil (a worktree, as the host-user
  # strategy also gets) or the container strategy (a clone).
  class RecordingExecutor < AiFlow::Executor
    attr_reader :command_lines, :shared_workspaces, :isolation

    def initialize(fail_on: [], isolation: nil)
      @fail_on = fail_on
      @isolation = isolation
      @command_lines = []
      @shared_workspaces = []
    end

    def share_workspace(dir)
      @shared_workspaces << dir
    end

    def capture(*argv, stdin: nil, chdir: nil, env: {})
      line = argv.join(" ")
      @command_lines << line
      return ["", "simulated failure", false] if @fail_on.any? { |needle| line.include?(needle) }

      ["", "", true]
    end
  end

  def workspace(executor: RecordingExecutor.new, repo: "d3mlabs/demo")
    AiFlow::PersistentWorkspace.new(repo: repo, job_checkout: "/job/checkout", executor: executor)
  end

  def container_executor(fail_on: [])
    RecordingExecutor.new(fail_on: fail_on, isolation: AiFlow::AgentIsolation::Container.new)
  end

  def with_root
    Dir.mktmpdir("ai-flow-pw-test-") do |dir|
      ENV["AI_FLOW_WORKSPACE_ROOT"] = dir
      return yield dir
    end
  ensure
    ENV.delete("AI_FLOW_WORKSPACE_ROOT")
  end

  # Residue of a prior run in each form: a linked worktree's `.git` is a
  # file pointing into the job checkout's git dir, a clone's a directory.
  def plant_worktree(path)
    FileUtils.mkdir_p(path)
    File.write(File.join(path, ".git"), "gitdir: /job/checkout/.git/worktrees/d3mlabs-demo\n")
  end

  def plant_clone(path)
    FileUtils.mkdir_p(File.join(path, ".git"))
  end

  test "first acquire creates the worktree from the job checkout and shares root + leaf" do
    Given "an empty workspace root"
    executor = RecordingExecutor.new
    ws = workspace(executor: executor)

    When "the workspace is acquired"
    yielded, stable_path, root = with_root do
      [ws.acquire(base_ref: "main") { |path| path }, ws.path, ws.root]
    end

    Then "the checkout is a detached worktree on origin/main at the stable path"
    yielded == stable_path
    executor.command_lines.include?("git fetch origin main")
    executor.command_lines.include?("git worktree prune")
    executor.command_lines.include?("git worktree add --detach #{stable_path} origin/main")
    executor.shared_workspaces == [root, stable_path]

    Cleanup
    nil
  end

  test "an existing healthy checkout resyncs in place — never -x, warmth is the point" do
    Given "a workspace left behind by a prior run"
    executor = RecordingExecutor.new
    ws = workspace(executor: executor)

    When "the workspace is acquired again"
    with_root do
      plant_worktree(ws.path)
      ws.acquire(base_ref: "main") { |path| path }
    end

    Then "git state resyncs cold in place; the worktree is not recreated"
    executor.command_lines.include?("git rev-parse --git-dir")
    executor.command_lines.include?("git reset --hard")
    executor.command_lines.include?("git checkout --detach origin/main")
    executor.command_lines.include?("git clean -fd")
    executor.command_lines.none? { |line| line.include?("worktree add") }
    executor.command_lines.none? { |line| line.include?("clean -fdx") || line.include?("-x") }

    Cleanup
    nil
  end

  test "an orphaned checkout (severed gitdir link) is recreated, not resynced" do
    Given "a workspace dir whose git link is dead"
    executor = RecordingExecutor.new(fail_on: ["rev-parse"])
    ws = workspace(executor: executor)

    When
    stable_path = with_root do
      plant_worktree(ws.path)
      ws.acquire(base_ref: "main") { |path| path }
      ws.path
    end

    Then "the residue is removed and a fresh worktree is added"
    executor.command_lines.include?("git worktree add --detach #{stable_path} origin/main")
    executor.command_lines.none? { |line| line.include?("git reset") }

    Cleanup
    nil
  end

  # ---- the clone form (plans#61 D3) ----
  # The container mounts the checkout and nothing else of the host, so a
  # linked worktree's `.git` file — a pointer into the job checkout's git
  # dir — is unreadable inside; the checkout must be a repository of its
  # own, at the same stable path and under the same lock.

  test "under the container strategy the first acquire clones — the job checkout is never consulted" do
    Given "an empty workspace root and the container strategy"
    executor = container_executor
    ws = workspace(executor: executor)

    When "the workspace is acquired"
    yielded, stable_path = with_root do
      [ws.acquire(base_ref: "main") { |path| path }, ws.path]
    end

    Then "a gh clone at the stable path, detached on origin/main; no worktree verb, nothing run in the job checkout"
    yielded == stable_path
    executor.command_lines.include?("gh repo clone d3mlabs/demo #{stable_path}")
    executor.command_lines.include?("git checkout --detach origin/main")
    executor.command_lines.none? { |line| line.include?("worktree") }
    executor.command_lines.none? { |line| line.include?("fetch") }

    Cleanup
    nil
  end

  test "under the container strategy an existing clone is fetched into and resynced in place — the warmth survives" do
    Given "a clone left behind by a prior run"
    executor = container_executor
    ws = workspace(executor: executor)

    When "the workspace is acquired again, on a draft branch this time"
    with_root do
      plant_clone(ws.path)
      ws.acquire(base_ref: "ai/learn-scan") { |path| path }
    end

    Then "an incremental fetch of the base into the clone, then the cold resync; no second clone, never -x"
    executor.command_lines.include?("git fetch origin ai/learn-scan")
    executor.command_lines.include?("git reset --hard")
    executor.command_lines.include?("git checkout --detach origin/ai/learn-scan")
    executor.command_lines.include?("git clean -fd")
    executor.command_lines.none? { |line| line.start_with?("gh repo clone") }
    executor.command_lines.none? { |line| line.include?("-x") }

    Cleanup
    nil
  end

  # A slot re-registered the other way leaves the other form at the path:
  # a worktree the container cannot read, or a clone the job checkout's
  # fetch would never update. Either is recreated in the form the strategy
  # wants, never resynced.
  test "residue of the other form is unhealthy: #{residue} under #{strategy} is recreated" do
    Given "a workspace holding the other form's residue"
    executor = RecordingExecutor.new(isolation: isolation)
    ws = workspace(executor: executor)

    When
    stable_path = with_root do
      send(residue, ws.path)
      ws.acquire(base_ref: "main") { |path| path }
      ws.path
    end

    Then "the residue is replaced, not resynced in place"
    executor.command_lines.include?(creation.call(stable_path))
    executor.command_lines.none? { |line| line.include?("git rev-parse") }

    Where
    residue           | strategy      | isolation                                 | creation
    :plant_clone      | "host-user"   | nil                                       | ->(path) { "git worktree add --detach #{path} origin/main" }
    :plant_worktree   | "container"   | AiFlow::AgentIsolation::Container.new     | ->(path) { "gh repo clone d3mlabs/demo #{path}" }
  end

  test "under the container strategy the lock is the same one — a held workspace is busy for the clone form too" do
    Given "another holder owns the lock"
    ws = workspace(executor: container_executor)

    When "acquire is attempted"
    with_root do
      FileUtils.mkdir_p(ws.root)
      File.open(ws.lock_path, File::CREAT | File::RDWR) do |holder|
        holder.flock(File::LOCK_EX)
        ws.acquire(base_ref: "main") { |path| path }
      end
    end

    Then
    raises AiFlow::PersistentWorkspace::BusyError
  end

  test "a held lock fails loudly with holder diagnostics, never waits" do
    Given "another holder owns the workspace lock"
    ws = workspace

    When "acquire is attempted while the lock is held"
    message, lock_path = with_root do
      FileUtils.mkdir_p(ws.root)
      File.open(ws.lock_path, File::CREAT | File::RDWR) do |holder|
        holder.flock(File::LOCK_EX)
        begin
          ws.acquire(base_ref: "main") { |path| path }
          [nil, ws.lock_path]
        rescue AiFlow::PersistentWorkspace::BusyError => e
          [e.message, ws.lock_path]
        end
      end
    end

    Then "the failure names the lockfile and how to find the holder"
    message.include?("busy")
    message.include?(lock_path)
    message.include?("lsof")

    Cleanup
    nil
  end

  test "the lock releases after the block and after a raise inside it" do
    Given "a workspace acquired twice, the first pass raising"
    ws = workspace

    When "a failing acquire is followed by a clean one"
    reacquired, stable_path = with_root do
      begin
        ws.acquire(base_ref: "main") { raise "boom" }
      rescue RuntimeError
        nil
      end
      [ws.acquire(base_ref: "main") { |path| path }, ws.path]
    end

    Then "the second acquire succeeds — no stale lock survives a raise"
    reacquired == stable_path

    Cleanup
    nil
  end

  test "spawned children do not inherit the lock (FD_CLOEXEC default)" do
    Given "a child process spawned while the lock is held, outliving the run"
    ws = workspace
    child = T.let(nil, T.nilable(Integer))

    When "acquire returns while the child still runs"
    free = with_root do
      ws.acquire(base_ref: "main") { child = Process.spawn("sleep", "30") }
      File.open(ws.lock_path, File::RDWR) { |probe| probe.flock(File::LOCK_EX | File::LOCK_NB) != false }
    end

    Then "the lock is free — its lifetime is the dispatcher process, not the spawn tree"
    free == true

    Cleanup
    if child
      Process.kill("KILL", child)
      Process.wait(child)
    end
  end

  # ai-flow#116: a host that offers a persistent repo two slots keeps one
  # warm tree per slot — the flock stays as the backstop, never the
  # schedule. Slot 1 keeps today's path, so the warm tree an upgrade finds
  # is the one it keeps.
  test "path is keyed by slot: slot 1 is the bare repo path, slot N is suffixed, the lock beside each" do
    Given "a workspace on the given slot"
    ws = AiFlow::PersistentWorkspace.new(
      repo: "d3mlabs/demo", job_checkout: "/job/checkout", executor: RecordingExecutor.new, slot: slot,
    )

    Expect
    File.basename(ws.path) == leaf
    ws.lock_path == "#{ws.path}.lock"

    Where
    slot | leaf
    AiFlow::RunnerSlot.new(number: 1) | "d3mlabs-demo"
    AiFlow::RunnerSlot.new(number: 2) | "d3mlabs-demo-2"
  end

  test "root resolution: env override wins; the unisolated default is durable, under HOME" do
    Given "no override"
    ws = workspace

    Expect "the durable home default (never /tmp — macOS purges it)"
    ws.root == File.join(Dir.home, ".ai-flow", "workspaces")
    ws.lock_path == "#{ws.path}.lock"

    Cleanup
    nil
  end

  # plans#59: an isolated host's root sits under dev's durable shared root
  # for the platform — a Mac's /Users/Shared, a Linux dev host's
  # /var/lib/dev — never /tmp on either.
  test "the isolated root is the platform's durable shared root — #{host_os}" do
    Expect
    AiFlow::PersistentWorkspace.isolated_root(host_os: host_os) == root
    !root.start_with?("/tmp")

    Where
    host_os           | root
    "darwin24.0"      | "/Users/Shared/ai-flow/workspaces"
    "linux-gnu"       | "/var/lib/dev/ai-flow/workspaces"
    "linux"           | "/var/lib/dev/ai-flow/workspaces"
  end

  # Both strategies: the container's root is under the data root the
  # container mounts, so the clone is reachable inside at its host path.
  test "under isolation (#{strategy}), root is this platform's isolated root" do
    Given "an executor with isolation on"
    ws = workspace(executor: RecordingExecutor.new(isolation: isolation))

    Expect
    ws.root == AiFlow::PersistentWorkspace.isolated_root

    Where
    strategy      | isolation
    "host-user"   | AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: "dev")
    "container"   | AiFlow::AgentIsolation::Container.new
  end
end
