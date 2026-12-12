# typed: strict
# frozen_string_literal: true

require "etc"
require "fileutils"

module AiFlow
  # The agent's spawn strategy: everything ai-flow knows about running the
  # agent somewhere the dispatcher is not. Two strategies, one role —
  # the Executor composes a spawn against the role and never asks which
  # strategy it holds:
  #
  # - HostUser (plans#26): the agent re-executes as a different,
  #   unprivileged OS user through one non-interactive sudo rule; the
  #   strategy owns what that uid line costs — the git safe.directory
  #   entry, the world-traversable workspace base, the group share on
  #   fresh workspaces, the agent CLI's file credential store.
  # - Container (plans#61): on a Linux agent host, a repo whose lock pins
  #   an `image` spawns the agent inside the persistent container dev
  #   keeps for the checkout, through `dev container exec`; the container
  #   is the boundary (no socket, no sudo, no runner home) and the
  #   container's user is the runner's own ids, so nothing surrounds the
  #   prefix except what the wall itself costs — the reap's kill must
  #   reach inside, and a bare binary name resolves inside.
  #
  # Which strategy a slot runs is a registration-time fact `dev runner
  # register` writes into the runner service env (a LaunchAgent plist on a
  # Mac, a systemd unit drop-in on a Linux dev host): AI_FLOW_AGENT_USER
  # names a HostUser, AI_FLOW_AGENT_SPAWN=container a Container, neither
  # means dispatcher and agent share one user (local dev and tests). The
  # facts differ per host — who the runner user is, which group both
  # identities share, whether the checkout is containerized — and arrive
  # through the service env, never read from the host or the lock here.
  #
  # sealed! makes case dispatch exhaustive at the two renderings that
  # differ per strategy (the launch's spawn line, the prompt contract): a
  # third strategy fails `srb tc` there until handled.
  module AgentIsolation
    extend T::Sig
    extend T::Helpers
    abstract!
    sealed!

    # The service-env keys the selection reads.
    USER_KEY = "AI_FLOW_AGENT_USER"
    GROUP_KEY = "AI_FLOW_AGENT_GROUP"
    SPAWN_KEY = "AI_FLOW_AGENT_SPAWN"

    # The service env names both a user and a spawn strategy. dev writes
    # one or the other per slot; two is a hand-edited unit or two devs'
    # drop-ins stacked, and guessing which to honor would be a silent
    # host-side spawn for a slot meant to be contained.
    class ConflictingStrategiesError < StandardError; end

    # AI_FLOW_AGENT_SPAWN carries a value this ai-flow has no strategy for
    # — a newer dev or a typo. Fail closed rather than run the agent as
    # the dispatcher.
    class UnknownSpawnStrategyError < StandardError; end

    # The env keys that cross the spawn boundary — sudo's env_reset on one
    # strategy, docker exec's fresh environment on the other — exactly what
    # Executor injects (the auth header in GIT_CONFIG slot 0, the
    # workspace's safe.directory in slot 1 — see #safe_directory_config)
    # and Agent reads, nothing more. Values travel as env (not argv), so
    # tokens stay off process listings. Each strategy's overlay keys ride
    # the same list (see #redirect_env). One constant, two renderings: the
    # test suite holds them to the same set. No gem or bundler key is
    # here, and none belongs: the agent's gem env is the caller's
    # (ai-flow#107).
    PRESERVED_ENV_KEYS = T.let(
      %w[
        GH_TOKEN
        GIT_CONFIG_COUNT
        GIT_CONFIG_KEY_0
        GIT_CONFIG_VALUE_0
        GIT_CONFIG_KEY_1
        GIT_CONFIG_VALUE_1
        CURSOR_API_KEY
        AI_FLOW_MODEL
        AI_FLOW_AGENT_BIN
        PATH
      ].freeze,
      T::Array[String],
    )

    class << self
      extend T::Sig

      # Select the strategy the runner service env names (plans#61 D5).
      #
      # @return [AiFlow::AgentIsolation, nil] nil when the env names
      #   neither strategy (feature off)
      # @raise [ConflictingStrategiesError] when it names both
      # @raise [UnknownSpawnStrategyError] when AI_FLOW_AGENT_SPAWN is not
      #   a strategy this ai-flow has
      # @raise [HostUser::UnknownAgentUserError] when the named user does
      #   not exist on this host
      sig { returns(T.nilable(AgentIsolation)) }
      def from_env
        user = ENV[USER_KEY].to_s.strip
        spawn = ENV[SPAWN_KEY].to_s.strip
        if !user.empty? && !spawn.empty?
          raise ConflictingStrategiesError,
            "#{USER_KEY}=#{user} and #{SPAWN_KEY}=#{spawn} are both set — a slot runs one spawn " \
              "strategy; re-run `dev runner register` to rewrite the service env"
        end
        return HostUser.from_service_env(user: user, group: ENV[GROUP_KEY].to_s.strip) unless user.empty?
        return nil if spawn.empty?
        return Container.new if spawn == Container::SPAWN_VALUE

        raise UnknownSpawnStrategyError,
          "#{SPAWN_KEY}=#{spawn} is not a spawn strategy this ai-flow has (#{Container::SPAWN_VALUE}) — " \
            "update ai-flow or re-run `dev runner register`"
      end
    end

    # The argv prefix that places the agent where the strategy says. What
    # follows it is the agent's own argv; the Executor prepends this in
    # exactly one place (compose_spawn).
    #
    # @return [Array<String>]
    sig { abstract.returns(T::Array[String]) }
    def spawn_prefix; end

    # The env the agent's side needs and the dispatcher's does not. Its
    # keys ride the allowlist (#preserved_env) so they cross the boundary
    # with everything else.
    #
    # @return [Hash{String => String}]
    sig { abstract.returns(T::Hash[String, String]) }
    def redirect_env; end

    # The git config entry that lets the agent run git in a workspace the
    # dispatcher created, when the two are different uids; nil when they
    # are one and git needs no exception.
    #
    # @param workspace [String] the checkout the agent spawns in
    # @return [Array(String, String), nil] a git config key and value
    sig { abstract.params(workspace: String).returns(T.nilable([String, String])) }
    def safe_directory_config(workspace); end

    # Where fresh workspaces are created; nil keeps Dir.mktmpdir's default.
    #
    # @return [String, nil]
    sig { abstract.returns(T.nilable(String)) }
    def workspace_base; end

    # Open a freshly created (still empty) workspace parent to the agent's
    # identity; a no-op when the agent's identity is the dispatcher's.
    #
    # @param dir [String] the workspace parent, right after mktmpdir
    # @return [void]
    sig { abstract.params(dir: String).void }
    def share_workspace(dir); end

    # Whether the agent writes as an identity other than the dispatcher's
    # — what the group share on fresh workspaces and its release
    # counterpart (the agent opening what it owns before the dispatcher
    # removes the tree) exist for. False when the two are one uid and a
    # tree the agent populated is the dispatcher's to remove outright.
    #
    # @return [Boolean]
    sig { abstract.returns(T::Boolean) }
    def separate_identity?; end

    # Whether the agent's checkout is a container's: dev keeps one
    # persistent container per checkout path and mounts exactly that tree
    # (plans#61 D2/D3). Three things follow for every checkout the agent
    # enters, and the callers that own each read this one fact: the
    # checkout is a repository of its own — a clone, never a linked
    # worktree, whose `.git` file points at a git dir outside the mount
    # (PersistentWorkspace, /learn's capture workspace); it sits at a
    # stable per-slot path, so the container is reused warm instead of
    # created per disposable tmpdir (/build's persistence is implied);
    # and it is equipped with `dev up`, the verb that brings the container
    # up and installs inside it (WorkspaceProvisioner). A tree that is not
    # the slot's own containerized checkout has no container to enter.
    #
    # @return [Boolean]
    sig { abstract.returns(T::Boolean) }
    def containerized_checkout?; end

    # The command that delivers a signal to the agent itself when a signal
    # to the spawn's own child cannot reach it; nil when signaling the
    # child is enough. The Executor's reap sends every escalation step
    # both ways: the child, so its pipes close and the wait ends, and this,
    # so the agent does not outlive its client.
    #
    # @param signal [String] a signal name without the SIG prefix (TERM, KILL)
    # @param process [String] the agent's process name — argv[0]'s basename
    # @return [Array<String>, nil] argv the dispatcher runs from the workspace
    sig { abstract.params(signal: String, process: String).returns(T.nilable(T::Array[String])) }
    def agent_kill(signal:, process:); end

    # Whether the spawn itself finds a bare agent-CLI name through the PATH
    # it runs with; false when the prefix looks commands up elsewhere and
    # the Agent must hand it a path resolved on the dispatcher's PATH.
    #
    # @return [Boolean]
    sig { abstract.returns(T::Boolean) }
    def resolves_bare_binary?; end

    # The one allowlist as a prefix renders it: PRESERVED_ENV_KEYS plus
    # this strategy's overlay keys, comma-joined for a `--preserve-env=`
    # flag. Both strategies spell their flag from here, so a key added to
    # the constant reaches both.
    #
    # @return [String]
    sig { returns(String) }
    def preserved_env
      (PRESERVED_ENV_KEYS + redirect_env.keys).join(",")
    end

    # The OS-user split (plans#26): the agent re-executes as @user through
    # one sudoers SETENV rule, with the allowlist traveling on the command
    # so it lives here, not in sudoers — dev provisions a generic
    # sidecar-user posture. Nothing here is platform-specific in
    # mechanism: sudo with `--preserve-env=<list>`, a world-traversable
    # workspace base, a group share on the leaf. The platform facts dev
    # converges differ — who the runner user is (the operator on a Mac,
    # `runner` on Linux), which group both identities share — and arrive
    # through the service env.
    class HostUser
      extend T::Sig
      include AgentIsolation

      # AI_FLOW_AGENT_USER names a user this host does not have — the
      # runner box was never converged (`dev runner register`), so
      # isolation must fail closed rather than silently run the agent as
      # the dispatcher.
      class UnknownAgentUserError < StandardError; end

      # The group assumed when the service env carries no
      # AI_FLOW_AGENT_GROUP: the Mac agent bootstrap's original group
      # name. dev writes the variable on every host it registers today
      # (plans#59 — one group, `dev`, across hosts), so this default
      # serves only a Mac registered before that and not re-registered
      # since; a Linux host always has the variable.
      LEGACY_GROUP = "ai"

      # @return [String] the OS user the agent spawns as
      sig { returns(String) }
      attr_reader :user

      # @return [String] the group both identities share — what
      #   #share_workspace hands fresh workspaces to
      sig { returns(String) }
      attr_reader :group

      class << self
        extend T::Sig

        # @param user [String] the agent user the service env names
        # @param group [String] the group it names; "" takes LEGACY_GROUP
        # @return [HostUser]
        # @raise [UnknownAgentUserError] when the user does not exist on
        #   this host
        sig { params(user: String, group: String).returns(HostUser) }
        def from_service_env(user:, group:)
          ensure_known!(user)
          new(user: user, group: group.empty? ? LEGACY_GROUP : group)
        end

        private

        # @param user [String] the passwd name to check
        # @return [void]
        # @raise [UnknownAgentUserError]
        sig { params(user: String).void }
        def ensure_known!(user)
          # getpwnam raises ArgumentError for an unknown user rather than
          # returning nil; the rescue below is the real absence path.
          Etc.getpwnam(user)
          nil
        rescue ArgumentError
          raise UnknownAgentUserError,
            "#{USER_KEY}=#{user} but this host has no such user — " \
              "run `dev runner register` to converge the agent bootstrap"
        end
      end

      # @param user [String] the OS user the agent spawns as
      # @param group [String] the shared group both identities belong to
      sig { params(user: String, group: String).void }
      def initialize(user:, group:)
        @user = user
        @group = group
      end

      # The argv prefix that re-executes the agent as @user. No wrapper
      # script (a pinned wrapper that execs arbitrary argv restricts
      # nothing): one sudoers SETENV rule, the allowlist on the command.
      # -n never prompts (the rule is NOPASSWD; anything else is a hard
      # failure), -H + env_reset give the agent its own HOME.
      #
      # @return [Array<String>]
      sig { override.returns(T::Array[String]) }
      def spawn_prefix
        ["sudo", "-n", "-H", "-u", @user, "--preserve-env=#{preserved_env}", "--"]
      end

      # The agent CLI stores credentials in an owner-only file under the
      # agent's home instead of the macOS keychain — a hidden,
      # never-logged-in user has no login keychain, and securityd raises
      # its "Keychain Not Found" dialog in the *runner user's* GUI session
      # (caught live at the plans#36 ceremony). On Linux the file store is
      # the only one a headless user has anyway; the key is harmless there.
      #
      # Gems are not redirected (ai-flow#107): the project's shadowenv sets
      # GEM_HOME to dev's per-project, per-Ruby gem home under the data
      # root (dev#294), which the agent writes through the shared group, so
      # bundler installs there with no key from here. The GEM_HOME/
      # BUNDLE_PATH pair this used to carry pointed at one directory for
      # every Ruby the agent met — bundler keys it by ABI alone, so native
      # extensions built under one 4.0.x loaded under another — and it hid
      # gems dev had already provisioned on the project's GEM_PATH.
      #
      # @return [Hash{String => String}]
      sig { override.returns(T::Hash[String, String]) }
      def redirect_env
        { "AGENT_CLI_CREDENTIAL_STORE" => "file" }
      end

      # Git refuses a repository owned by another uid regardless of
      # permissions (#101), so the group share alone is not enough;
      # `safe.directory` is the sanctioned exception, and it travels as
      # env config on the spawn — nothing written to either user's
      # ~/.gitconfig, gone with the run. One entry for the worktree path
      # is all git matches against (a linked worktree's common dir under
      # the job checkout needs no entry of its own). The realpath, because
      # git compares the resolved worktree (/private/tmp/... on macOS),
      # not the spelling the dispatcher created it under; on Linux the
      # realpath is the spelling, and the call is a no-op.
      #
      # @param workspace [String] the checkout the agent spawns in
      # @return [Array(String, String)] a git config key and value
      sig { override.params(workspace: String).returns(T.nilable([String, String])) }
      def safe_directory_config(workspace)
        ["safe.directory", File.realpath(workspace)]
      end

      # Dir.mktmpdir's default base is the dispatcher's per-user tempdir,
      # which macOS creates 0700 (/var/folders/...) — the group share on
      # the workspace leaf is worthless when the agent user cannot
      # traverse the parents to reach it (uv_cwd EACCES at agent startup,
      # caught live at the plans#36 ceremony). /tmp is world-traversable on
      # every platform; the 2770 leaf from #share_workspace stays the
      # actual boundary. On Linux the same holds: /tmp's sticky bit
      # governs only who removes the leaf itself (the dispatcher, which
      # created it), and the runner's systemd unit (svc.sh's) sets no
      # PrivateTmp, so the agent and the dispatcher see one /tmp. A
      # tmpfs-backed /tmp bounds a workspace by RAM — fine for the repos
      # that build on a Linux agent host today, none of which carries an
      # engine tree in its checkout.
      #
      # @return [String]
      sig { override.returns(T.nilable(String)) }
      def workspace_base
        "/tmp"
      end

      # Group-owned, setgid, group-writable — everything populated inside
      # inherits the shared group, and the dispatcher's 0o002 umask keeps
      # its own writes group-rw.
      #
      # @param dir [String] the workspace parent, right after mktmpdir
      # @return [void]
      sig { override.params(dir: String).void }
      def share_workspace(dir)
        FileUtils.chown(nil, @group, dir)
        FileUtils.chmod(0o2770, dir)
      end

      # @return [true] the agent is @user; the dispatcher is the runner
      sig { override.returns(T::Boolean) }
      def separate_identity?
        true
      end

      # @return [false] the agent's checkouts are the host's trees — linked
      #   worktrees of the job checkout, in a tmpdir or at the persistent
      #   path, equipped by `dev deps install`
      sig { override.returns(T::Boolean) }
      def containerized_checkout?
        false
      end

      # Nothing beyond the child: sudo relays the signals it can catch to
      # the agent, and the agent user is shared by every slot on the host,
      # so a kill by process name would not be exact.
      #
      # @param signal [String]
      # @param process [String]
      # @return [nil]
      sig { override.params(signal: String, process: String).returns(T.nilable(T::Array[String])) }
      def agent_kill(signal:, process:)
        nil
      end

      # sudo looks the command up through sudoers' secure_path, not the
      # caller's PATH — on a Linux host whose CLI lives under a Linuxbrew
      # prefix that is `sudo: 'cursor-agent': command not found` (#138) —
      # so the Agent resolves a bare name before the prefix sees it.
      #
      # @return [false]
      sig { override.returns(T::Boolean) }
      def resolves_bare_binary?
        false
      end
    end

    # The container boundary (plans#61): the agent spawns inside the
    # persistent container dev keeps for the checkout it runs in, through
    # `dev container exec` (dev#960) — dev resolves the container from the
    # cwd, composes `docker exec -i -w <checkout> -e NAME… <name> <argv>`
    # with the preserved names valueless (values from this spawn's env,
    # dev#318), and execs it, so stdin/stdout/exit status pass straight
    # through to the Executor's pipes. ai-flow never composes docker
    # itself: the container's naming and mounts are dev's rule.
    #
    # Fail closed by construction: a checkout that is not containerized,
    # or whose container is not up, is dev's refusal on the spawn — the
    # agent never falls back to the host.
    #
    # Inside, the container's user is the runner's own ids (dev's
    # ContainerUserAligner), so the dispatcher's git on the host and the
    # agent's git in the container are one uid over one bind-mounted tree:
    # no safe.directory, no group share, no world-traversable base. What
    # the container does not hold — the docker socket, sudo, the runner's
    # home — is the boundary.
    class Container
      extend T::Sig
      include AgentIsolation

      # The value `dev runner register` writes into AI_FLOW_AGENT_SPAWN
      # for a job-identity role in a containerized checkout on Linux
      # (dev#961).
      SPAWN_VALUE = "container"

      # dev's verb that runs an argv inside the checkout's container — the
      # spawn's prefix and the reap's kill both enter through it.
      DEV_EXEC = T.let(%w[dev container exec].freeze, T::Array[String])

      # The characters a POSIX extended regexp reads as operators, escaped
      # when a process name is spelled into pkill's pattern. `-` is not one
      # outside a bracket, and escaping it is undefined in ERE.
      ERE_OPERATORS = /[.\[\]{}()*+?|^$\\]/

      # @return [Array<String>]
      sig { override.returns(T::Array[String]) }
      def spawn_prefix
        DEV_EXEC + ["--preserve-env=#{preserved_env}", "--"]
      end

      # `docker exec` is a client: its death — the Executor's TERM/KILL of
      # the spawn's child — stops at the container wall, and the agent runs
      # on. The kill goes through the same verb and is exact because one
      # container holds one slot's one agent.
      #
      # The match is on the full command line (-f), anchored at argv[0],
      # not on the process name: the cursor-cli cask's `cursor-agent` is a
      # bash wrapper that `exec -a "$0"`s node, and node names its main
      # thread, so the name pkill's -x would see is `MainThread`. argv[0]
      # is the path the wrapper was invoked by (`/…/bin/cursor-agent`) or
      # the bare name; the pattern takes either and skips a command line
      # that merely mentions the name among its arguments.
      #
      # @param signal [String]
      # @param process [String]
      # @return [Array<String>]
      sig { override.params(signal: String, process: String).returns(T.nilable(T::Array[String])) }
      def agent_kill(signal:, process:)
        literal = process.gsub(ERE_OPERATORS) { |operator| "\\#{operator}" }
        DEV_EXEC + ["--", "pkill", "-#{signal}", "-f", "^([^ ]*/)?#{literal}( |$)"]
      end

      # docker exec looks the command up in the container's PATH, where the
      # Linuxbrew prefix volume the lock populated holds the CLI; a path
      # resolved on the host would name the dispatcher's tree.
      #
      # @return [true]
      sig { override.returns(T::Boolean) }
      def resolves_bare_binary?
        true
      end

      # Nothing: the container's user has a file credential store by
      # construction (a headless image user, no keychain), and the gem env
      # is the project's inside as outside.
      #
      # @return [Hash{String => String}]
      sig { override.returns(T::Hash[String, String]) }
      def redirect_env
        {}
      end

      # @param workspace [String] the checkout the agent spawns in
      # @return [nil] one uid on both sides — git needs no exception
      sig { override.params(workspace: String).returns(T.nilable([String, String])) }
      def safe_directory_config(workspace)
        nil
      end

      # @return [nil] Dir.mktmpdir's default — there is no second user who
      #   must traverse to the leaf
      sig { override.returns(T.nilable(String)) }
      def workspace_base
        nil
      end

      # @param dir [String] the workspace parent, right after mktmpdir
      # @return [void] nothing to open: the agent writes as the dispatcher's
      #   own ids
      sig { override.params(dir: String).void }
      def share_workspace(dir); end

      # @return [false] the container's user is the runner's own ids
      sig { override.returns(T::Boolean) }
      def separate_identity?
        false
      end

      # @return [true] the agent enters the persistent container dev keeps
      #   for the checkout it spawns in
      sig { override.returns(T::Boolean) }
      def containerized_checkout?
        true
      end
    end
  end
end
