# typed: strict
# frozen_string_literal: true

require "ai_flow/commit_identity"
require "ai_flow/executor"
require "ai_flow/github"

module AiFlow
  # A rebase of the checked-out branch onto its base, as git has it: one
  # operation that either applied, or stopped on conflicts and is waiting
  # in the working tree to be continued or aborted. Build starts one for a
  # PR GitHub reports as not mergeable (ai-flow#148), hands a stopped one's
  # unmerged paths to the agent, and continues it after the pass; the
  # policy is Build's, the git is here.
  #
  # A branch of several commits is squashed to one before the rebase
  # starts, keeping the first commit's message and the folded commits'
  # co-author trailers. One commit stops at most once, so the agent's one
  # pass sees every conflict the branch has with the base; iteration
  # commits re-edit the same regions, and a rebase replaying them would
  # stop on each in turn.
  #
  # Both the squash and the rebase start from the branch's fork point: the
  # commit everything above is the branch's own. That is the recorded
  # upstream when the caller has one — a stacked branch was cut from a
  # dependency's head, and holds that dependency's commits by sha; once
  # the dependency rewrote itself (its own rebase onto its base) those
  # commits are on no branch, the merge-base falls below them, and a
  # squash from the merge-base folds the dependency into the branch while
  # the rebase replays it against the base's copy (ai-flow#242). With no
  # upstream, or one the branch no longer holds, the merge-base with the
  # base is the fork point. Either way the fork point is then lifted over
  # the leading commits whose patch the base already holds (`git cherry`):
  # a PR with no marker — one another tool opened — whose dependency was
  # rewritten before its merge forks above the dependency's commits, not
  # below them (ai-flow#266).
  #
  # Runs as the given identity (the App), so replayed commits keep their
  # author and carry the bot as committer, and with no editor, so a
  # `--continue` never waits on a message prompt. Every failure aborts the
  # rebase first: a rebase this class raises out of leaves the branch as
  # it was.
  class Rebase
    extend T::Sig

    # `git rebase` stopped for a reason other than conflicts — a dirty
    # tree, an unknown ref — or the squash before it could not commit.
    # Aborted.
    class FailedError < GitHub::Error; end

    # `continue!` found paths still unmerged: the agent left markers.
    # Aborted.
    class UnresolvedError < GitHub::Error; end

    # `rebase --continue` failed on the resolved tree — a resolution that
    # left the one commit empty, a hook. Aborted.
    class ContinueFailedError < GitHub::Error; end

    # `rebase --continue` would open an editor for the replayed message.
    NO_EDITOR = T.let({ "GIT_EDITOR" => "true" }.freeze, T::Hash[String, String])

    # The base branch the head is rebased onto.
    sig { returns(String) }
    attr_reader :base

    # The paths the rebase stopped on; empty when it applied cleanly.
    sig { returns(T::Array[String]) }
    attr_reader :conflicts

    # The number of iteration commits the branch held above its fork
    # point, folded into one before the rebase; 0 when it held one commit
    # and was rebased as it was.
    sig { returns(Integer) }
    attr_reader :squashed

    # The base's head as fetched — the commit the branch sits on once the
    # rebase applied, and the fork point of its next rebase.
    sig { returns(String) }
    attr_reader :base_head

    # The branch's head as the rebase found it: the commits above the fork
    # point up to it are what the squash folded and the rebase replayed,
    # and they are still readable by sha after both.
    sig { returns(String) }
    attr_reader :head_before

    # The commit everything above is the branch's own, as resolved: the
    # recorded upstream, or the merge-base, lifted over the leading commits
    # whose patch the base already holds.
    sig { returns(String) }
    attr_reader :fork_point

    # The recorded upstream the branch no longer holds, when the rebase
    # fell back to the merge-base for its fork point; nil when the
    # upstream was used, or none was given.
    sig { returns(T.nilable(String)) }
    attr_reader :unreachable_upstream

    class << self
      extend T::Sig

      # Fetch the base and start the rebase.
      #
      # @param base [String] the base branch name
      # @param executor [Executor] process seam
      # @param workdir [String] the checkout, the branch checked out
      # @param identity [Array<String>] git's `-c user.name=… -c user.email=…` flags
      # @param upstream [String, nil] the sha everything above is the
      #   branch's own; nil for the merge-base with the base
      # @return [Rebase] applied (no conflicts) or stopped (its conflicts)
      # @raise [FailedError] stopped for any reason but conflicts; aborted
      sig do
        params(base: String, executor: Executor, workdir: String, identity: T::Array[String], upstream: T.nilable(String))
          .returns(Rebase)
      end
      def onto(base, executor:, workdir:, identity:, upstream: nil)
        rebase = new(base: base, executor: executor, workdir: workdir, identity: identity, upstream: upstream)
        rebase.send(:start!)
        rebase
      end
    end

    # @param base [String]
    # @param executor [Executor]
    # @param workdir [String]
    # @param identity [Array<String>]
    # @param upstream [String, nil]
    sig do
      params(base: String, executor: Executor, workdir: String, identity: T::Array[String], upstream: T.nilable(String))
        .void
    end
    def initialize(base:, executor:, workdir:, identity:, upstream:)
      @base = base
      @executor = executor
      @workdir = workdir
      @identity = identity
      @upstream = upstream
      @base_head = T.let("", String)
      @head_before = T.let("", String)
      @fork_point = T.let("", String)
      @unreachable_upstream = T.let(nil, T.nilable(String))
      @conflicts = T.let([], T::Array[String])
      @squashed = T.let(0, Integer)
      @head_before_squash = T.let(nil, T.nilable(String))
      @in_progress = T.let(false, T::Boolean)
    end

    # Whether the rebase is waiting in the working tree: it stopped on
    # conflicts and has been neither continued nor aborted. The object that
    # started it is the one that finishes it, so the state is its own.
    #
    # @return [Boolean]
    sig { returns(T::Boolean) }
    def in_progress?
      @in_progress
    end

    # Finish a stopped rebase whose markers were resolved in the working
    # tree and staged.
    #
    # @return [void]
    # @raise [UnresolvedError] paths still unmerged; aborted
    # @raise [ContinueFailedError] git could not continue on the resolved tree; aborted
    sig { void }
    def continue!
      unresolved = unmerged_paths
      unless unresolved.empty?
        abort!
        raise UnresolvedError, "the rebase onto #{@base} was left unresolved (#{unresolved.join(", ")}) — " \
                               "aborted; the branch is as it was"
      end

      _out, err, ok = git("rebase", "--continue")
      if ok
        @in_progress = false
        return
      end

      abort!
      raise ContinueFailedError, "git rebase --continue onto #{@base} failed (#{err.strip}) — " \
                                 "aborted; the branch is as it was"
    end

    # Abort the rebase and undo the squash before it: the branch's commits
    # are as they were.
    #
    # @return [void]
    sig { void }
    def abort!
      git("rebase", "--abort")
      @in_progress = false
      return unless @head_before_squash

      # The aborted rebase left the squashed commit's tree checked out, the
      # same tree the head before the squash has: moving the ref back is
      # all there is to undo.
      run!("git", "reset", "--soft", @head_before_squash)
      @head_before_squash = nil
      @squashed = 0
    end

    private

    # Fetch the base, squash the branch to one commit when it holds several
    # above its fork point, and replay what is above the fork point onto
    # the base; a stop with unmerged paths is a stopped rebase, any other
    # failure is aborted and raised.
    #
    # @return [void]
    # @raise [FailedError]
    sig { void }
    def start!
      run!("git", "fetch", "origin", @base)
      @base_head = capture!("git", "rev-parse", "origin/#{@base}").strip
      @head_before = capture!("git", "rev-parse", "HEAD").strip
      @fork_point = resolve_fork_point
      squash!(@fork_point)
      _out, err, ok = git("rebase", "--onto", "origin/#{@base}", @fork_point)
      return if ok

      conflicts = unmerged_paths
      if conflicts.empty?
        abort!
        raise FailedError, "git rebase --onto origin/#{@base} failed: #{err.strip}"
      end

      @conflicts = conflicts
      @in_progress = true
    end

    # The recorded upstream while the branch still holds it, else the
    # merge-base with the base — then lifted over the commits above it
    # whose patch the base already holds. The checkout is a full clone of
    # the branch, so a fork point the branch holds is present without a
    # fetch; one it does not hold (the branch was rewritten outside
    # /build, or the sha is gone) is unusable whether or not the object
    # exists — `--onto` from it would replay the branch's whole history —
    # and is reported rather than failing the build.
    #
    # @return [String] the fork point's sha
    sig { returns(String) }
    def resolve_fork_point
      lift_over_base_patches(recorded_fork_point)
    end

    # @return [String] the recorded upstream, or the merge-base with the base
    sig { returns(String) }
    def recorded_fork_point
      upstream = @upstream
      if upstream
        _out, _err, ok = @executor.capture("git", "merge-base", "--is-ancestor", upstream, "HEAD", chdir: @workdir)
        return upstream if ok

        @unreachable_upstream = upstream
      end
      capture!("git", "merge-base", "origin/#{@base}", "HEAD").strip
    end

    # A stacked branch holds its dependency's commits by sha. Once the
    # dependency was rebased before its merge, the base holds the same
    # patches under other shas, and the merge-base — or a marker written
    # before the rewrite — sits below them: a squash from there folds the
    # dependency into the branch and takes its message (ai-flow#266).
    # `git cherry` marks each commit above the fork point `-` when the base
    # holds its patch; the fork point moves up to the last of the leading
    # run of them. A `-` above a `+` is the branch's own commit that the
    # base happens to hold (a fix cherry-picked across) and stays the
    # branch's — the rebase drops it on its own.
    #
    # @param fork_point [String]
    # @return [String] the fork point, lifted
    sig { params(fork_point: String).returns(String) }
    def lift_over_base_patches(fork_point)
      out = capture!("git", "cherry", "origin/#{@base}", "HEAD", fork_point)
      lifted = fork_point
      out.each_line do |line|
        mark, sha = line.split
        break unless mark == "-" && sha

        lifted = sha
      end
      lifted
    end

    # Fold the branch's commits above its fork point into one commit, as
    # the identity; nothing to do for a branch of one commit.
    #
    # @param fork_point [String]
    # @return [void]
    # @raise [FailedError] the squashed commit could not be made; the head is
    #   back where it was
    sig { params(fork_point: String).void }
    def squash!(fork_point)
      messages = branch_messages(fork_point)
      return if messages.size < 2

      run!("git", "reset", "--soft", fork_point)
      _out, err, ok = git("commit", "-m", CommitIdentity.squashed_message(messages))
      unless ok
        run!("git", "reset", "--soft", @head_before)
        raise FailedError, "git commit of the squashed branch failed: #{err.strip}"
      end

      @squashed = messages.size
      @head_before_squash = @head_before
    end

    # @param fork_point [String] the sha everything above is the branch's own
    # @return [Array<String>] the messages of the branch's commits above it,
    #   oldest first
    sig { params(fork_point: String).returns(T::Array[String]) }
    def branch_messages(fork_point)
      # -z separates the messages with NULs, the one byte a message cannot hold.
      out = capture!("git", "log", "-z", "--reverse", "--format=%B", "#{fork_point}..HEAD")
      out.split("\0").map(&:strip).reject(&:empty?)
    end

    # @return [Array<String>] the working tree's unmerged paths
    sig { returns(T::Array[String]) }
    def unmerged_paths
      out, = @executor.capture("git", "diff", "--name-only", "--diff-filter=U", chdir: @workdir)
      out.split("\n").map(&:strip).reject(&:empty?)
    end

    # `git <identity> rebase …`, no editor.
    #
    # @param args [Array<String>]
    # @return [Array(String, String, Boolean)] stdout, stderr, success
    sig { params(args: String).returns([String, String, T::Boolean]) }
    def git(*args)
      # T.unsafe: splatting a runtime-built argv into capture's rest param
      # is beyond Sorbet's static splat support (srb.help/7019).
      T.unsafe(@executor).capture("git", *@identity, *args, chdir: @workdir, env: NO_EDITOR)
    end

    # @param argv [Array<String>]
    # @return [void]
    # @raise [GitHub::Error] when the command fails
    sig { params(argv: String).void }
    def run!(*argv)
      _out, err, ok = T.unsafe(@executor).capture(*argv, chdir: @workdir)
      raise GitHub::Error, "#{argv.take(2).join(" ")} failed: #{err.strip}" unless ok
    end

    # @param argv [Array<String>]
    # @return [String] the command's stdout
    # @raise [GitHub::Error] when the command fails
    sig { params(argv: String).returns(String) }
    def capture!(*argv)
      out, err, ok = T.unsafe(@executor).capture(*argv, chdir: @workdir)
      raise GitHub::Error, "#{argv.take(2).join(" ")} failed: #{err.strip}" unless ok

      out
    end
  end
end
