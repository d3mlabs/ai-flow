# typed: strict
# frozen_string_literal: true

require "fileutils"
require "rbconfig"

require "ai_flow/runner_slot"

module AiFlow
  # The durable named workspace a repo opts into with `workspace:
  # persistent` (RepoConfig): one stable checkout per repo, reused across
  # /build runs so gitignored build state (e.g. Unreal's Intermediate/,
  # Binaries/) stays warm — the warm-machine philosophy applied to the
  # agent lane. Disposable tmpdir worktrees stay the default for every
  # repo that doesn't opt in — except under the container strategy
  # (AgentIsolation#containerized_checkout?), where every checkout the
  # agent enters is this one: dev keeps one container per checkout path,
  # so the path must be stable, and /learn's capture pass shares the
  # slot's tree with /build (one container holds one slot's one agent).
  #
  # Two forms, one per strategy, same path and lock (plans#61 D3):
  #
  # - A linked worktree of the job checkout (the host-user strategy and no
  #   isolation): the job checkout's git dir holds the objects, the
  #   worktree is added detached from it.
  # - A clone — a repository of its own — under the container strategy:
  #   the container mounts the checkout and nothing else of the host, so a
  #   worktree's `.git` file, which points into the job checkout's git
  #   dir, is unreadable inside; a clone's `.git` directory travels with
  #   the tree. Fetched incrementally once it exists, exactly as the
  #   worktree is.
  #
  # Two properties make reuse safe:
  #
  # - Every entry resyncs git state cold (fetch, reset --hard, detach on
  #   origin/<base>, clean -fd — deliberately not -x, ignored files are
  #   the warmth). Git rewrites only content-changed files, so mtimes stay
  #   old for untouched sources and incremental builds rebuild only what
  #   the branch touches. The stable absolute path keeps build tools'
  #   embedded-path records (UBT makefiles/action history) valid.
  # - One checkout per host slot (ai-flow#116): a host that offers this
  #   repo N runners (dev#470) keeps N warm trees, `<repo>` for slot 1 —
  #   the path it had before slots existed — and `<repo>-<n>` for the
  #   rest, so two slots never share a working tree. A repo's concurrency
  #   on a host is the runners it can reach there, decided at the runner
  #   layer; nothing here counts or routes.
  # - A non-blocking flock serializes writers ("one workspace, one
  #   writer") per tree: the GH concurrency group is queueing politeness,
  #   this lock is the correctness mechanism — it also guards against
  #   manual on-box resets mid-run, and against the overlap the runner
  #   layer cannot see (Build reports its BusyError as a retry-later
  #   outcome, not a failure). The lockfile lives *beside* the workspace so a full
  #   workspace nuke can never delete a held lock. True deadlock is
  #   impossible (single lock, all acquisitions non-blocking, the kernel
  #   releases flock on holder death); Ruby's default FD_CLOEXEC means
  #   spawned children never inherit the lock, so its lifetime is exactly
  #   this process's.
  class PersistentWorkspace
    extend T::Sig

    # Another holder (a run in flight, or an on-box reset) owns the
    # workspace — fail loudly rather than wait or corrupt.
    class BusyError < StandardError; end

    # Overrides the workspace root (ops escape hatch on the runner box).
    ROOT_ENV = "AI_FLOW_WORKSPACE_ROOT"

    # The isolated defaults, per platform. /tmp (the tmpdir base) is
    # deliberately NOT reused here: macOS purges /tmp on reboot and after
    # ~3 days without access, and a Linux /tmp may be a tmpfs that a reboot
    # empties — either would silently evict the warmth this class exists
    # to keep. Both roots sit under dev's durable shared-machine root for
    # the platform (dev's DataRoot — cross-repo literals, duplicated
    # knowingly, as Denials does): `/Users/Shared` on a Mac, `/var/lib/dev`
    # on a Linux dev host (plans#59) — world-traversable like /tmp, so the
    # agent user reaches the group-shared leaf, and on Linux group-writable
    # for the data root's group, which the dispatcher (the runner user) is
    # in, so no root is needed to create the first workspace.
    ISOLATED_ROOTS = T.let(
      {
        darwin: "/Users/Shared/ai-flow/workspaces",
        linux: "/var/lib/dev/ai-flow/workspaces",
      }.freeze,
      T::Hash[Symbol, String],
    )

    class << self
      extend T::Sig

      # @param host_os [String] RbConfig's host_os (injectable for tests)
      # @return [String] the isolated root for this platform — a Mac's, or
      #   the Linux dev host's for anything else (no other platform hosts
      #   an agent)
      sig { params(host_os: String).returns(String) }
      def isolated_root(host_os: RbConfig::CONFIG.fetch("host_os"))
        ISOLATED_ROOTS.fetch(host_os.include?("darwin") ? :darwin : :linux)
      end
    end

    # @param repo [String] "owner/repo" whose checkout persists
    # @param job_checkout [String] the runner's own repo checkout — the
    #   git dir the persistent worktree attaches to (the clone form, a
    #   repository of its own, never touches it)
    # @param executor [AiFlow::Executor]
    # @param slot [RunnerSlot] the host slot this job runs on (default:
    #   the one dev recorded in the service env)
    sig { params(repo: String, job_checkout: String, executor: Executor, slot: RunnerSlot).void }
    def initialize(repo:, job_checkout:, executor:, slot: RunnerSlot.from_env)
      @repo = repo
      @job_checkout = job_checkout
      @executor = executor
      @slot = slot
    end

    # The workspace root: env override, else the durable per-posture
    # default.
    #
    # @return [String]
    sig { returns(String) }
    def root
      override = ENV[ROOT_ENV].to_s.strip
      return override unless override.empty?

      @executor.isolation ? self.class.isolated_root : File.join(Dir.home, ".ai-flow", "workspaces")
    end

    # @return [String] the stable checkout path — this slot's
    sig { returns(String) }
    def path
      File.join(root, "#{@repo.tr("/", "-")}#{@slot.suffix}")
    end

    # @return [String] the lockfile, beside the workspace (never inside)
    sig { returns(String) }
    def lock_path
      "#{path}.lock"
    end

    # Hold the workspace for one run: take the lock, create or resync the
    # checkout onto origin/<base_ref> (detached — the caller cuts its
    # branch, same contract as the tmpdir worktree flow), yield the path.
    # The lock releases when the block exits (or this process dies —
    # kernel semantics, no stale-lock ritual).
    #
    # @param base_ref [String] the remote branch the checkout detaches on
    #   — the default branch for /build, a draft's branch for a /learn
    #   refine
    # @yieldparam path [String] the synced checkout
    # @return [Object] the block's value
    # @raise [BusyError] when another holder owns the workspace
    sig do
      type_parameters(:Result)
        .params(
          base_ref: String,
          blk: T.proc.params(path: String).returns(T.type_parameter(:Result)),
        ).returns(T.type_parameter(:Result))
    end
    def acquire(base_ref:, &blk)
      FileUtils.mkdir_p(root)
      # Group-shared root (setgid + 2770 under isolation, no-op without):
      # the worktree leaf created inside inherits the shared group, same
      # boundary the tmpdir flow puts on its parent.
      @executor.share_workspace(root)
      File.open(lock_path, File::CREAT | File::RDWR) do |lockfile|
        unless lockfile.flock(File::LOCK_EX | File::LOCK_NB)
          raise BusyError,
            "persistent workspace for #{@repo} is busy — another run or an on-box reset holds " \
            "#{lock_path}; run `lsof #{lock_path}` on the runner box to find the holder"
        end

        clone_form? ? prepare_clone(base_ref) : prepare_worktree(base_ref)
        yield path
      end
    end

    private

    # @return [Boolean] whether the checkout is a repository of its own
    #   (the container strategy) rather than a worktree of the job checkout
    sig { returns(T::Boolean) }
    def clone_form?
      @executor.isolation&.containerized_checkout? == true
    end

    # Create or resync the worktree form. Unhealthy residue (a crashed
    # run, a reprovisioned job checkout that orphaned the worktree's git
    # link, a clone left by a slot since re-registered the other way) is
    # healed by recreating; healthy residue is resynced in place so
    # ignored build state survives.
    #
    # @param base_ref [String]
    # @return [void]
    sig { params(base_ref: String).void }
    def prepare_worktree(base_ref)
      run!(["git", "fetch", "origin", base_ref], chdir: @job_checkout)
      FileUtils.rm_rf(path) unless healthy?
      # After any removal, so a just-nuked registration is forgotten
      # before the re-add.
      run!(["git", "worktree", "prune"], chdir: @job_checkout)
      if File.exist?(path)
        resync(base_ref)
      else
        run!(["git", "worktree", "add", "--detach", path, "origin/#{base_ref}"], chdir: @job_checkout)
        @executor.share_workspace(path)
      end
    end

    # Create or resync the clone form: a full clone once per slot (gh's,
    # on the spawn's token — the same clone /build's secondary targets
    # get), then an incremental fetch into it on every entry; the job
    # checkout is never consulted. The same health rule: residue of the
    # other form (a worktree left by a slot re-registered as a container
    # one) is recreated, not resynced, since its git dir is outside the
    # container's mounts.
    #
    # @param base_ref [String]
    # @return [void]
    sig { params(base_ref: String).void }
    def prepare_clone(base_ref)
      FileUtils.rm_rf(path) unless healthy?
      if File.exist?(path)
        run!(["git", "fetch", "origin", base_ref], chdir: path)
      else
        run!(["gh", "repo", "clone", @repo, path], chdir: root)
      end
      resync(base_ref)
    end

    # A prior run's git state, whatever it left behind, back to a clean
    # detached origin/<base>: reset heals index/merge residue against the
    # old HEAD, the detach moves off any stale branch, clean -fd drops
    # untracked files — never -x, gitignored build state is the point.
    #
    # @param base_ref [String]
    # @return [void]
    sig { params(base_ref: String).void }
    def resync(base_ref)
      run!(["git", "reset", "--hard"], chdir: path)
      run!(["git", "checkout", "--detach", "origin/#{base_ref}"], chdir: path)
      run!(["git", "clean", "-fd"], chdir: path)
    end

    # Whether the existing checkout has this strategy's form and is a live
    # repository: a worktree's `.git` is a file (its gitdir link can be
    # severed by a reprovisioned runner checkout), a clone's a directory.
    # The other form's residue is unhealthy by construction — a worktree
    # inside the container has no git dir to read, a clone outside it
    # would be resynced against refs the job checkout fetched and it did
    # not.
    #
    # @return [Boolean]
    sig { returns(T::Boolean) }
    def healthy?
      return false unless File.exist?(path)

      git_link = File.join(path, ".git")
      return false unless clone_form? ? File.directory?(git_link) : File.file?(git_link)

      _out, _err, ok = @executor.capture("git", "rev-parse", "--git-dir", chdir: path)
      ok
    end

    # @param argv [Array<String>] command and arguments
    # @param chdir [String] working directory
    # @raise [GitHub::Error] when the command fails
    sig { params(argv: T::Array[String], chdir: String).void }
    def run!(argv, chdir:)
      # T.unsafe: splatting a runtime-built argv into capture's rest param
      # is beyond Sorbet's static splat support (srb.help/7019).
      _out, err, ok = T.unsafe(@executor).capture(*argv, chdir: chdir)
      raise GitHub::Error, "#{argv.take(2).join(" ")} failed: #{err.strip}" unless ok
    end
  end
end
