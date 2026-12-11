# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "etc"
require "tmpdir"
require "fileutils"
require "rbconfig"
require "shellwords"

transform!(RSpock::AST::Transformation)
class AiFlow::AgentIsolationTest < Minitest::Test
  # A user and group guaranteed to exist on any test host: the test's own.
  # share_workspace chgrps to a group the test user already belongs to, per
  # test-hygiene (real files, no fs mocks, no root).
  CURRENT_USER = T.must(Etc.getpwuid(Process.uid)).name
  PRIMARY_GROUP = T.must(Etc.getgrgid(Process.gid)).name

  # The three service-env keys the selection reads, saved and restored
  # around each test so the host's own posture (a test run under
  # isolation) never leaks into or out of a case.
  SERVICE_ENV_KEYS = %w[AI_FLOW_AGENT_USER AI_FLOW_AGENT_GROUP AI_FLOW_AGENT_SPAWN].freeze

  def with_service_env(env)
    saved = SERVICE_ENV_KEYS.to_h { |key| [key, ENV.delete(key)] }
    env.each { |key, value| ENV[key] = value }
    yield
  ensure
    saved&.each { |key, value| value ? ENV[key] = value : ENV.delete(key) }
  end

  # ---- selection from the service env (plans#61 D5) ----

  test "from_env is nil when neither strategy is named — feature off by absence" do
    Given "a service env naming no agent user and no spawn strategy"
    isolation = with_service_env({}) { AiFlow::AgentIsolation.from_env }

    Expect "no isolation"
    isolation.nil?
  end

  test "AI_FLOW_AGENT_USER selects the host-user strategy for a user the passwd database knows" do
    Given "the agent user set to a user that exists on this host, no group"
    isolation = with_service_env("AI_FLOW_AGENT_USER" => CURRENT_USER) { AiFlow::AgentIsolation.from_env }

    Expect "a HostUser: user from env, group defaulting to the legacy name"
    isolation.is_a?(AiFlow::AgentIsolation::HostUser)
    T.cast(isolation, AiFlow::AgentIsolation::HostUser).user == CURRENT_USER
    T.cast(isolation, AiFlow::AgentIsolation::HostUser).group == AiFlow::AgentIsolation::HostUser::LEGACY_GROUP
  end

  # plans#59: dev writes the data root's group into the service env on
  # every host it registers; the legacy default is for a Mac from before.
  test "the host-user strategy takes the group dev wrote into the service env over the legacy default" do
    Given "the service env naming the agent user and the data root's group"
    isolation = with_service_env("AI_FLOW_AGENT_USER" => CURRENT_USER, "AI_FLOW_AGENT_GROUP" => "dev") do
      AiFlow::AgentIsolation.from_env
    end

    Expect
    T.cast(isolation, AiFlow::AgentIsolation::HostUser).group == "dev"
  end

  test "a configured agent user that does not exist on the host fails closed" do
    When "reading a service env naming a user no host has"
    with_service_env("AI_FLOW_AGENT_USER" => "ai-flow-no-such-user") { AiFlow::AgentIsolation.from_env }

    Then "the host was never converged — never fall back to spawning as the dispatcher"
    raises AiFlow::AgentIsolation::HostUser::UnknownAgentUserError
  end

  test "AI_FLOW_AGENT_SPAWN=container selects the container strategy — no user, no group needed" do
    Given "the service env dev writes for an image-built repo's slot on a Linux host (dev#961)"
    isolation = with_service_env("AI_FLOW_AGENT_SPAWN" => "container", "AI_FLOW_AGENT_GROUP" => "dev") do
      AiFlow::AgentIsolation.from_env
    end

    Expect
    isolation.is_a?(AiFlow::AgentIsolation::Container)
  end

  test "a spawn strategy this ai-flow does not know fails closed" do
    When "reading a service env naming a strategy outside the contract"
    with_service_env("AI_FLOW_AGENT_SPAWN" => "rootless-podman") { AiFlow::AgentIsolation.from_env }

    Then "a newer dev or a typo — refuse rather than guess a strategy"
    raises AiFlow::AgentIsolation::UnknownSpawnStrategyError
  end

  test "both strategies named at once fails closed — the service env is one slot's one fact" do
    When "reading a service env carrying a user and a spawn strategy"
    with_service_env("AI_FLOW_AGENT_USER" => CURRENT_USER, "AI_FLOW_AGENT_SPAWN" => "container") do
      AiFlow::AgentIsolation.from_env
    end

    Then
    raises AiFlow::AgentIsolation::ConflictingStrategiesError
  end

  # ---- the one allowlist, two renderings (plans#61 D4) ----

  test "HostUser's spawn_prefix is the sudo invocation with the env allowlist on the command" do
    Given "a host-user strategy"
    isolation = AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: "ai")

    When "building the spawn prefix"
    prefix = isolation.spawn_prefix

    Then "non-interactive sudo, fresh HOME, allowlist incl. the agent overlay's keys"
    prefix.first(5) == ["sudo", "-n", "-H", "-u", "ai-agent"]
    prefix.last == "--"
    preserve = prefix.fetch(5)
    preserve.start_with?("--preserve-env=")
    AiFlow::AgentIsolation::PRESERVED_ENV_KEYS.all? { |key| preserve.include?(key) }
    preserve.include?("AGENT_CLI_CREDENTIAL_STORE")
  end

  test "Container's spawn_prefix is dev's exec into the checkout's container with the same allowlist on the command" do
    Given "a container strategy"
    isolation = AiFlow::AgentIsolation::Container.new

    When "building the spawn prefix"
    prefix = isolation.spawn_prefix

    Then "dev resolves the container from the cwd and execs docker exec (dev#960); the names ride valueless"
    prefix.first(3) == ["dev", "container", "exec"]
    prefix.last == "--"
    preserve = prefix.fetch(3)
    preserve == "--preserve-env=#{AiFlow::AgentIsolation::PRESERVED_ENV_KEYS.join(",")}"
  end

  # The parent plan's tripwire: an env key added to one strategy's
  # allowlist and not the other's. There is one constant; each prefix
  # renders it plus exactly its own overlay keys, nothing else.
  test "both strategies render the one PRESERVED_ENV_KEYS — the rendered lists differ only by each strategy's own overlay" do
    Given "both strategies"
    host_user = AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: "ai")
    container = AiFlow::AgentIsolation::Container.new

    When "reading the allowlist each prefix carries"
    host_list = preserved_keys(host_user.spawn_prefix)
    container_list = preserved_keys(container.spawn_prefix)

    Then "the shared set is identical; the remainder is each strategy's redirect_env keys"
    (host_list - host_user.redirect_env.keys) == AiFlow::AgentIsolation::PRESERVED_ENV_KEYS
    (container_list - container.redirect_env.keys) == AiFlow::AgentIsolation::PRESERVED_ENV_KEYS
    (host_list - host_user.redirect_env.keys) == (container_list - container.redirect_env.keys)
  end

  def preserved_keys(prefix)
    flag = T.must(prefix.find { |word| word.start_with?("--preserve-env=") })
    flag.delete_prefix("--preserve-env=").split(",")
  end

  # ai-flow#107: the agent installs gems into dev's per-project gem home
  # under the data root (dev#294), as the caller's env already says. A
  # redirect from the harness was one directory for every Ruby the agent
  # met — bundler keys it by ABI alone, so native extensions built under one
  # 4.0.x loaded under another — and dev's project shadowenv overrode the
  # GEM_HOME half anyway.
  test "neither the allowlist nor either overlay carries a gem or bundler key" do
    Given "both strategies"
    overlays = [
      AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: "ai"),
      AiFlow::AgentIsolation::Container.new,
    ].flat_map { |isolation| isolation.redirect_env.keys }

    Expect "the agent's gem env is the caller's, untouched"
    (AiFlow::AgentIsolation::PRESERVED_ENV_KEYS + overlays)
      .none? { |key| key.start_with?("GEM_", "BUNDLE_", "BUNDLER_") }
  end

  test "the allowlist carries a second GIT_CONFIG slot — safe.directory rides behind the auth header (#101)" do
    Expect "both halves of slot 1 survive the spawn boundary"
    AiFlow::AgentIsolation::PRESERVED_ENV_KEYS.include?("GIT_CONFIG_KEY_1")
    AiFlow::AgentIsolation::PRESERVED_ENV_KEYS.include?("GIT_CONFIG_VALUE_1")
  end

  # ---- HostUser: what surrounds the sudo prefix (plans#26) ----

  test "HostUser's safe_directory_config names the workspace by the path git itself resolves (#101)" do
    Given "a host-user strategy and a workspace reached through a symlinked base (/tmp on macOS)"
    isolation = AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: "ai")
    dir = Dir.mktmpdir("ai-flow-safe-dir-", "/tmp")

    When "building the git config entry"
    key, value = T.must(isolation.safe_directory_config(dir))

    Then "safe.directory on the realpath — git compares against the resolved worktree, not the spelling"
    key == "safe.directory"
    value == File.realpath(dir)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "HostUser's redirect_env is the agent CLI's file credential store and nothing else" do
    Given "a host-user strategy"
    isolation = AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: "ai")

    When "building the agent overlay"
    env = isolation.redirect_env

    Then "the agent CLI stores credentials in a file — a headless user has " \
         "no login keychain, and securityd's prompt lands in the runner " \
         "user's GUI session; gems need no redirect (ai-flow#107)"
    env == { "AGENT_CLI_CREDENTIAL_STORE" => "file" }
  end

  test "HostUser's workspace_base is a world-traversable root — the agent user must reach the shared leaf" do
    Given "a host-user strategy"
    isolation = AiFlow::AgentIsolation::HostUser.new(user: CURRENT_USER, group: PRIMARY_GROUP)

    Expect "the base escapes the dispatcher's private per-user tempdir (0700 on macOS): " \
           "the group share on the leaf is worthless when the sidecar user cannot traverse to it"
    isolation.workspace_base == "/tmp"
  end

  test "HostUser's share_workspace makes a fresh dir group-owned, setgid, and group-writable" do
    Given "a freshly created empty workspace parent"
    dir = Dir.mktmpdir("ai-flow-isolation-test-")
    isolation = AiFlow::AgentIsolation::HostUser.new(user: CURRENT_USER, group: PRIMARY_GROUP)

    When "sharing it"
    isolation.share_workspace(dir)

    Then "group set, 2770 — contents populated later inherit the group via setgid"
    stat = File.stat(dir)
    T.must(Etc.getgrgid(stat.gid)).name == PRIMARY_GROUP
    format("%o", stat.mode & 0o7777) == "2770"

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # ---- Container: same uid on both sides, so nothing surrounds the prefix (plans#61 D3/D4) ----

  test "Container's redirect_env is empty — the container's user has a file credential store by construction" do
    Given "a container strategy"
    isolation = AiFlow::AgentIsolation::Container.new

    Expect
    isolation.redirect_env == {}
  end

  test "Container needs no safe.directory — the dispatcher and the container's user are one uid" do
    Given "a container strategy and a workspace"
    isolation = AiFlow::AgentIsolation::Container.new
    dir = Dir.mktmpdir("ai-flow-container-test-")

    Expect "no git config entry for the spawn"
    isolation.safe_directory_config(dir).nil?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#61 D3/D4: the two facts the workspace callers read off the
  # strategy — whether a second identity writes the tree (the group dance
  # and its release), and whether the checkout is a container's (a stable
  # clone, equipped by `dev up`).
  test "#{strategy} states its identity and checkout facts: separate_identity? #{separate}, containerized_checkout? #{containerized}" do
    Expect
    isolation.separate_identity? == separate
    isolation.containerized_checkout? == containerized

    Where
    strategy      | isolation | separate | containerized
    "HostUser"    | AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: "ai") | true | false
    "Container"   | AiFlow::AgentIsolation::Container.new | false | true
  end

  test "Container does no group dance: default workspace base, share_workspace leaves the dir alone" do
    Given "a container strategy and a fresh workspace parent"
    isolation = AiFlow::AgentIsolation::Container.new
    dir = Dir.mktmpdir("ai-flow-container-test-")
    before = File.stat(dir)

    When "sharing it"
    isolation.share_workspace(dir)

    Then "nothing to open across a uid line that does not exist"
    isolation.workspace_base.nil?
    File.stat(dir).mode == before.mode
    File.stat(dir).gid == before.gid

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # ---- the reap's reach (plans#61 D4) ----

  test "HostUser has no kill beyond the child — sudo relays, and the agent user is every slot's" do
    Given "a host-user strategy"
    isolation = AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: "ai")

    Expect
    isolation.agent_kill(signal: "TERM", process: "cursor-agent").nil?
  end

  test "Container's agent_kill is dev's exec into the container running pkill on the agent's command line" do
    Given "a container strategy"
    isolation = AiFlow::AgentIsolation::Container.new

    When "building the kill for a signal"
    argv = T.must(isolation.agent_kill(signal: "KILL", process: "cursor-agent"))

    Then "the same verb as the spawn, no allowlist, the signal and a full-command-line match"
    argv.first(4) == ["dev", "container", "exec", "--"]
    argv.fetch(4, nil) == "pkill"
    argv.fetch(5, nil) == "-KILL"
    argv.fetch(6, nil) == "-f"
    argv.length == 8
  end

  # The cursor-cli cask's `cursor-agent` is a bash wrapper that `exec -a
  # "$0"`s node, and node names its main thread, so the process name
  # pkill's -x sees is `MainThread` — never `cursor-agent`. The match is
  # on the command line (-f), anchored at argv[0], which the wrapper sets
  # to the path it was invoked by.
  test "the kill's pattern matches the agent by its argv[0], whether a path or bare, and nothing that merely mentions it" do
    Given "three sleepers: argv[0] a path to cursor-agent, argv[0] bare, and the name only as an argument"
    pattern = T.must(T.must(AiFlow::AgentIsolation::Container.new.agent_kill(signal: "TERM", process: "cursor-agent")).last)
    by_path = Process.spawn("bash", "-c", 'exec -a /brew/bin/cursor-agent sleep 60')
    bare = Process.spawn("bash", "-c", "exec -a cursor-agent sleep 60")
    mention = Process.spawn(RbConfig.ruby, "-e", "sleep 60", "--", "cursor-agent", "acp")
    sleep 0.2

    When "asking pgrep what the pattern matches"
    matched = `pgrep -f #{Shellwords.escape(pattern)}`.split.map(&:to_i)

    Then "the two agents, not the mention"
    matched.include?(by_path)
    matched.include?(bare)
    !matched.include?(mention)

    Cleanup
    [by_path, bare, mention].each { |pid| end_sleeper(pid) }
  end

  def end_sleeper(pid)
    Process.kill("KILL", pid)
    Process.wait(pid)
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  end

  test "a process name with regexp metacharacters is matched literally" do
    Given "an AI_FLOW_AGENT_BIN basename a regexp would read as a wildcard"
    pattern = T.must(AiFlow::AgentIsolation::Container.new.agent_kill(signal: "TERM", process: "agent.v2")).last

    Expect "the dot is escaped; nothing else is"
    pattern == "^([^ ]*/)?agent\\.v2( |$)"
  end

  # ---- where a bare agent-CLI name resolves (plans#61 D4) ----

  test "HostUser needs the binary resolved on the host — sudo looks commands up through secure_path (#138)" do
    Expect
    !AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: "ai").resolves_bare_binary?
  end

  test "Container resolves a bare name itself — the container's PATH holds the Linuxbrew prefix the lock populated" do
    Expect
    AiFlow::AgentIsolation::Container.new.resolves_bare_binary?
  end
end
