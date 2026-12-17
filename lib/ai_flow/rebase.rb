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

    # The number of iteration commits the branch held since its merge-base
    # with the base, folded into one before the rebase; 0 when it held one
    # commit and was rebased as it was.
    sig { returns(Integer) }
    attr_reader :squashed

    class << self
      extend T::Sig

      # Fetch the base and start the rebase.
      #
      # @param base [String] the base branch name
      # @param executor [Executor] process seam
      # @param workdir [String] the checkout, the branch checked out
      # @param identity [Array<String>] git's `-c user.name=… -c user.email=…` flags
      # @return [Rebase] applied (no conflicts) or stopped (its conflicts)
      # @raise [FailedError] stopped for any reason but conflicts; aborted
      sig { params(base: String, executor: Executor, workdir: String, identity: T::Array[String]).returns(Rebase) }
      def onto(base, executor:, workdir:, identity:)
        rebase = new(base: base, executor: executor, workdir: workdir, identity: identity)
        rebase.send(:start!)
        rebase
      end
    end

    # @param base [String]
    # @param executor [Executor]
    # @param workdir [String]
    # @param identity [Array<String>]
    sig { params(base: String, executor: Executor, workdir: String, identity: T::Array[String]).void }
    def initialize(base:, executor:, workdir:, identity:)
      @base = base
      @executor = executor
      @workdir = workdir
      @identity = identity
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

    # Fetch the base, squash the branch to one commit when it holds several,
    # and run the rebase; a stop with unmerged paths is a stopped rebase,
    # any other failure is aborted and raised.
    #
    # @return [void]
    # @raise [FailedError]
    sig { void }
    def start!
      run!("git", "fetch", "origin", @base)
      squash!
      _out, err, ok = git("rebase", "origin/#{@base}")
      return if ok

      conflicts = unmerged_paths
      if conflicts.empty?
        abort!
        raise FailedError, "git rebase origin/#{@base} failed: #{err.strip}"
      end

      @conflicts = conflicts
      @in_progress = true
    end

    # Fold the branch's commits since its merge-base with the base into one
    # commit, as the identity; nothing to do for a branch of one commit.
    #
    # @return [void]
    # @raise [FailedError] the squashed commit could not be made; the head is
    #   back where it was
    sig { void }
    def squash!
      merge_base = capture!("git", "merge-base", "origin/#{@base}", "HEAD").strip
      messages = branch_messages(merge_base)
      return if messages.size < 2

      head = capture!("git", "rev-parse", "HEAD").strip
      run!("git", "reset", "--soft", merge_base)
      _out, err, ok = git("commit", "-m", CommitIdentity.squashed_message(messages))
      unless ok
        run!("git", "reset", "--soft", head)
        raise FailedError, "git commit of the squashed branch failed: #{err.strip}"
      end

      @squashed = messages.size
      @head_before_squash = head
    end

    # @param merge_base [String] the sha the branch forks from the base at
    # @return [Array<String>] the messages of the branch's commits since it,
    #   oldest first
    sig { params(merge_base: String).returns(T::Array[String]) }
    def branch_messages(merge_base)
      # -z separates the messages with NULs, the one byte a message cannot hold.
      out = capture!("git", "log", "-z", "--reverse", "--format=%B", "#{merge_base}..HEAD")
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
