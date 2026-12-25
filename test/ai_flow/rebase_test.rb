# typed: true
# frozen_string_literal: true

require "test_helper"

transform!(RSpock::AST::Transformation)
class AiFlow::RebaseTest < Minitest::Test
  IDENTITY = ["-c", "user.name=ai-flow[bot]", "-c", "user.email=bot@example"].freeze
  MERGE_BASE = "0bade000"
  HEAD = "4ead0000"
  BASE_HEAD = "ba5e4ead"
  UPSTREAM = "ab5700ea"
  REBASE = "git #{IDENTITY.join(" ")} rebase --onto origin/main".freeze

  # Records git invocations. `fail_on` substrings make matching command
  # lines fail; `unmerged` is what each successive `--diff-filter=U`
  # listing answers (the last value repeats); `commits` are the messages
  # of the branch's commits above its fork point, oldest first, as the
  # `log -z` listing answers them; `cherry` is what `git cherry` answers
  # for the commits above the fork point, oldest first — `-` for one whose
  # patch the base already holds, `+` for one it does not.
  class RecordingExecutor < AiFlow::Executor
    attr_reader :command_lines, :envs

    def initialize(fail_on: [], unmerged: [[]], commits: ["ai-flow /build: the feature"], cherry: ["+ 0000000a"])
      @fail_on = fail_on
      @unmerged = unmerged.dup
      @commits = commits
      @cherry = cherry
      @command_lines = []
      @envs = []
    end

    def capture(*argv, stdin: nil, chdir: nil, env: {})
      line = argv.join(" ")
      @command_lines << line
      @envs << env
      return ["", "simulated failure: #{line}", false] if @fail_on.any? { |needle| line.include?(needle) }

      out =
        if argv.include?("--diff-filter=U")
          listing = @unmerged.size > 1 ? @unmerged.shift : @unmerged.first
          listing.map { |path| "#{path}\n" }.join
        elsif argv.take(2) == %w[git merge-base]
          argv.include?("--is-ancestor") ? "" : "#{MERGE_BASE}\n"
        elsif argv.take(2) == %w[git rev-parse]
          argv.last == "origin/main" ? "#{BASE_HEAD}\n" : "#{HEAD}\n"
        elsif argv.take(3) == %w[git log -z]
          @commits.map { |message| "#{message}\n" }.join("\0")
        elsif argv.take(2) == %w[git cherry]
          @cherry.map { |line| "#{line}\n" }.join
        else
          ""
        end
      [out, "", true]
    end
  end

  def onto(executor, upstream: nil)
    AiFlow::Rebase.onto("main", executor: executor, workdir: "/work", identity: IDENTITY, upstream: upstream)
  end

  test "onto fetches the base and rebases as the identity with no editor; a clean rebase has no conflicts and is not in progress" do
    Given "a base to rebase onto, a branch of one commit"
    executor = RecordingExecutor.new

    When "starting the rebase"
    rebase = onto(executor)

    Then "fetch, the base head and the head read, the fork point found and checked against the base's patches, the branch's commits read, then rebase with the identity flags and GIT_EDITOR=true; the value reads clean and names what it read"
    executor.command_lines.fetch(0) == "git fetch origin main"
    executor.command_lines.fetch(1) == "git rev-parse origin/main"
    executor.command_lines.fetch(2) == "git rev-parse HEAD"
    executor.command_lines.fetch(3) == "git merge-base origin/main HEAD"
    executor.command_lines.fetch(4) == "git cherry origin/main HEAD #{MERGE_BASE}"
    executor.command_lines.fetch(5) == "git log -z --reverse --format=%B #{MERGE_BASE}..HEAD"
    executor.command_lines.fetch(6) == "#{REBASE} #{MERGE_BASE}"
    executor.envs.fetch(6) == { "GIT_EDITOR" => "true" }
    rebase.base == "main"
    rebase.base_head == BASE_HEAD
    rebase.head_before == HEAD
    rebase.fork_point == MERGE_BASE
    rebase.conflicts.empty?
    !rebase.in_progress?
  end

  # ai-flow#242: a stacked branch holds its dependency's commits by sha; once
  # the dependency rewrote itself the merge-base falls below them, and a
  # squash and rebase from there fold and replay the dependency. The
  # recorded upstream is the fork point instead.
  test "with an upstream the branch still holds, it is the fork point: the squash resets to it and the rebase replays what is above it" do
    Given "a branch of two commits above a recorded upstream"
    executor = RecordingExecutor.new(commits: ["ai-flow /build: the feature", "ai-flow /build: rename per review"])

    When "starting the rebase from the upstream"
    rebase = onto(executor, upstream: UPSTREAM)

    Then "the upstream is checked as an ancestor, the log, the reset and the rebase all take it, and no merge-base is computed"
    lines = executor.command_lines
    lines.include?("git merge-base --is-ancestor #{UPSTREAM} HEAD")
    lines.none? { |line| line == "git merge-base origin/main HEAD" }
    lines.include?("git log -z --reverse --format=%B #{UPSTREAM}..HEAD")
    lines.include?("git reset --soft #{UPSTREAM}")
    lines.include?("#{REBASE} #{UPSTREAM}")
    rebase.squashed == 2
    rebase.unreachable_upstream.nil?
  end

  test "an upstream the branch no longer holds falls back to the merge-base and is reported, never fails the rebase" do
    Given "a recorded upstream that is not an ancestor of the head — the branch was rewritten outside /build"
    executor = RecordingExecutor.new(fail_on: ["--is-ancestor"])

    When "starting the rebase from it"
    rebase = onto(executor, upstream: UPSTREAM)

    Then "the merge-base is the fork point, the rebase ran from it, and the value names the upstream it could not use"
    lines = executor.command_lines
    lines.include?("git merge-base origin/main HEAD")
    lines.include?("git log -z --reverse --format=%B #{MERGE_BASE}..HEAD")
    lines.include?("#{REBASE} #{MERGE_BASE}")
    lines.none? { |line| line.include?(UPSTREAM) && !line.include?("--is-ancestor") }
    rebase.unreachable_upstream == UPSTREAM
    !rebase.in_progress?
  end

  # ai-flow#266: the same stacked branch with no marker — a PR another tool
  # opened — has only the merge-base to start from, and the dependency's
  # commits sit above it by sha while the base holds their patches under
  # the shas its own rebase gave them. The fork point is lifted over the
  # leading commits whose patch the base already holds.
  test "commits above the merge-base whose patch the base already holds are below the fork point: a dependency rewritten before its merge is neither squashed nor replayed" do
    Given "no upstream, and two dependency commits the base holds by patch under two branch commits it does not"
    executor = RecordingExecutor.new(
      commits: ["dev plan build-node: the feature", "dev plan build-node: rename per review"],
      cherry: ["- dddd0001", "- dddd0002", "+ 00000001", "+ 00000002"],
    )

    When "starting the rebase"
    rebase = onto(executor)

    Then "the last commit the base holds is the fork point: the log, the reset and the rebase all take it, the value names it, and the squash holds the branch's own commits only"
    lines = executor.command_lines
    lines.include?("git cherry origin/main HEAD #{MERGE_BASE}")
    lines.include?("git log -z --reverse --format=%B dddd0002..HEAD")
    lines.include?("git reset --soft dddd0002")
    lines.include?("#{REBASE} dddd0002")
    lines.none? { |line| line.include?("#{MERGE_BASE}..HEAD") || line == "#{REBASE} #{MERGE_BASE}" }
    rebase.fork_point == "dddd0002"
    rebase.squashed == 2
  end

  test "only the leading run lifts the fork point: a branch commit the base happens to hold above one it does not stays the branch's" do
    Given "a branch whose second commit's patch is on the base — a fix cherry-picked to main — under a first that is not"
    executor = RecordingExecutor.new(commits: ["first", "second", "third"], cherry: ["+ 00000001", "- 00000002", "+ 00000003"])

    When "starting the rebase"
    onto(executor)

    Then "the merge-base stays the fork point"
    lines = executor.command_lines
    lines.include?("git log -z --reverse --format=%B #{MERGE_BASE}..HEAD")
    lines.include?("#{REBASE} #{MERGE_BASE}")
  end

  test "a recorded upstream the branch holds is lifted the same way" do
    Given "a marker whose sha sits below a dependency commit the base now holds by patch"
    executor = RecordingExecutor.new(commits: ["the feature"], cherry: ["- dddd0001", "+ 00000001"])

    When "starting the rebase from the upstream"
    rebase = onto(executor, upstream: UPSTREAM)

    Then "the patches above the upstream are checked and the fork point lifted over the one the base holds"
    lines = executor.command_lines
    lines.include?("git cherry origin/main HEAD #{UPSTREAM}")
    lines.include?("#{REBASE} dddd0001")
    rebase.unreachable_upstream.nil?
  end

  test "with no upstream no ancestry is checked: the merge-base is the fork point" do
    Given "a branch with nothing recorded"
    executor = RecordingExecutor.new

    When "starting the rebase"
    onto(executor)

    Then "no --is-ancestor call"
    executor.command_lines.none? { |line| line.include?("--is-ancestor") }
  end

  test "a branch of one commit since the merge-base is rebased as it is: nothing squashed" do
    Given "a branch of one commit"
    executor = RecordingExecutor.new(commits: ["ai-flow /build: the feature"])

    When "starting the rebase"
    rebase = onto(executor)

    Then "no reset, no commit, and the value says so"
    executor.command_lines.none? { |line| line.include?("reset --soft") }
    executor.command_lines.none? { |line| line.include?(" commit ") }
    rebase.squashed == 0
  end

  test "a branch of several commits is squashed to one before the rebase: the first commit's message, every requester's trailer" do
    Given "a branch of three iteration commits, each crediting its requester"
    commits = [
      "ai-flow /build: the feature\n\nCo-authored-by: alice <1+alice@users.noreply.github.com>",
      "ai-flow /build: rename per review\n\nCo-authored-by: alice <1+alice@users.noreply.github.com>",
      "ai-flow /build: tighten the method\n\nCo-authored-by: bob <2+bob@users.noreply.github.com>",
    ]
    executor = RecordingExecutor.new(commits: commits)

    When "starting the rebase"
    rebase = onto(executor)

    Then "the head is reset softly to the merge-base and committed as the identity, before the rebase; the count is the value's"
    lines = executor.command_lines
    reset_at = T.must(lines.index("git reset --soft #{MERGE_BASE}"))
    commit_at = T.must(lines.index { |line| line.start_with?("git #{IDENTITY.join(" ")} commit -m ") })
    rebase_at = T.must(lines.index("#{REBASE} #{MERGE_BASE}"))
    T.must(lines.index("git rev-parse HEAD")) < reset_at
    reset_at < commit_at
    commit_at < rebase_at
    lines.fetch(commit_at) == "git #{IDENTITY.join(" ")} commit -m ai-flow /build: the feature\n\n" \
                              "Co-authored-by: alice <1+alice@users.noreply.github.com>\n" \
                              "Co-authored-by: bob <2+bob@users.noreply.github.com>"
    rebase.squashed == 3
  end

  test "a squash whose commit fails moves the head back and raises FailedError before any rebase" do
    Given "a branch of two commits whose squashed commit git refuses"
    executor = RecordingExecutor.new(fail_on: [" commit -m "], commits: ["first", "second"])

    When "starting the rebase"
    error = assert_raises(AiFlow::Rebase::FailedError) { onto(executor) }

    Then "the head is back where it was, no rebase ran, and the error carries git's words"
    error.message.include?("squashed branch")
    error.message.include?("simulated failure")
    executor.command_lines.last == "git reset --soft #{HEAD}"
    executor.command_lines.none? { |line| line.include?("rebase --onto origin/main") }
  end

  test "an aborted rebase of a squashed branch moves the head back to the branch's commits" do
    Given "a squashed branch whose rebase stops, then is aborted"
    executor = RecordingExecutor.new(fail_on: ["rebase --onto origin/main"], unmerged: [["lib/x.rb"]], commits: ["first", "second"])
    rebase = onto(executor)

    When "aborting"
    rebase.abort!

    Then "the abort is followed by a soft reset to the head before the squash, and the value reads unsquashed"
    executor.command_lines.last(2) == ["git #{IDENTITY.join(" ")} rebase --abort", "git reset --soft #{HEAD}"]
    rebase.squashed == 0
    !rebase.in_progress?
  end

  test "an aborted rebase of a one-commit branch has no squash to undo" do
    Given "a one-commit branch whose rebase stops, then is aborted"
    executor = RecordingExecutor.new(fail_on: ["rebase --onto origin/main"], unmerged: [["lib/x.rb"]])
    rebase = onto(executor)

    When "aborting"
    rebase.abort!

    Then "the abort is the last git call"
    executor.command_lines.last == "git #{IDENTITY.join(" ")} rebase --abort"
  end

  test "a rebase that stops on conflicts carries the unmerged paths and is in progress" do
    Given "a rebase that stops on two files"
    executor = RecordingExecutor.new(fail_on: ["rebase --onto origin/main"], unmerged: [["docs/DECISIONS.md", "lib/x.rb"]])

    When "starting the rebase"
    rebase = onto(executor)

    Then "the paths are its conflicts and nothing was aborted"
    rebase.conflicts == ["docs/DECISIONS.md", "lib/x.rb"]
    rebase.in_progress?
    executor.command_lines.none? { |line| line.include?("rebase --abort") }
  end

  test "a rebase that fails for any reason but conflicts is aborted and raises FailedError with git's words" do
    Given "the rebase fails and nothing is unmerged — a dirty tree, an unknown ref"
    executor = RecordingExecutor.new(fail_on: ["rebase --onto origin/main"], unmerged: [[]])

    When "starting the rebase"
    error = assert_raises(AiFlow::Rebase::FailedError) { onto(executor) }

    Then "it was aborted and the error carries git's words"
    error.message.include?("git rebase --onto origin/main failed")
    error.message.include?("simulated failure")
    executor.command_lines.last == "git #{IDENTITY.join(" ")} rebase --abort"
  end

  test "continue! runs rebase --continue with no editor once every path is merged" do
    Given "a stopped rebase whose markers the agent cleared"
    executor = RecordingExecutor.new(fail_on: ["rebase --onto origin/main"], unmerged: [["docs/DECISIONS.md"], []])
    rebase = onto(executor)

    When "continuing"
    rebase.continue!

    Then "rebase --continue ran with no editor and the rebase is done"
    executor.command_lines.last == "git #{IDENTITY.join(" ")} rebase --continue"
    executor.envs.last == { "GIT_EDITOR" => "true" }
    executor.command_lines.none? { |line| line.include?("rebase --abort") }
    !rebase.in_progress?
  end

  test "continue! with markers still in the tree aborts and raises UnresolvedError naming the paths" do
    Given "a stopped rebase the agent did not resolve"
    executor = RecordingExecutor.new(fail_on: ["rebase --onto origin/main"], unmerged: [["docs/DECISIONS.md"]])
    rebase = onto(executor)

    When "continuing"
    error = assert_raises(AiFlow::Rebase::UnresolvedError) { rebase.continue! }

    Then "it was aborted without a --continue and the error names the file"
    error.message.include?("docs/DECISIONS.md")
    error.message.include?("main")
    executor.command_lines.last == "git #{IDENTITY.join(" ")} rebase --abort"
    executor.command_lines.none? { |line| line.include?("rebase --continue") }
    !rebase.in_progress?
  end

  test "continue! that git refuses on the resolved tree aborts and raises ContinueFailedError with git's words" do
    Given "a stopped rebase whose --continue fails"
    executor = RecordingExecutor.new(fail_on: ["rebase --onto origin/main", "rebase --continue"], unmerged: [["docs/DECISIONS.md"], []])
    rebase = onto(executor)

    When "continuing"
    error = assert_raises(AiFlow::Rebase::ContinueFailedError) { rebase.continue! }

    Then "it was aborted and the error carries git's words"
    error.message.include?("rebase --continue onto main failed")
    error.message.include?("simulated failure")
    executor.command_lines.last == "git #{IDENTITY.join(" ")} rebase --abort"
    !rebase.in_progress?
  end

  test "each error is a GitHub::Error, so the command boundary reports it as any other failed git step" do
    Expect "each error class descends from GitHub::Error"
    AiFlow::Rebase::FailedError.ancestors.include?(AiFlow::GitHub::Error)
    AiFlow::Rebase::UnresolvedError.ancestors.include?(AiFlow::GitHub::Error)
    AiFlow::Rebase::ContinueFailedError.ancestors.include?(AiFlow::GitHub::Error)
  end
end
