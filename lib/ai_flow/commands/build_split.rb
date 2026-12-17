# typed: strict
# frozen_string_literal: true

module AiFlow
  module Commands
    # /build --split — orchestrator: read the sub-issues and their native
    # `blocked_by` edges, topologically sort into waves, fan each wave out
    # as one /build per sub-issue, and ensure a final integration sub-issue
    # exists (created if the split didn't) built last. Progress is a live
    # checklist edited in place in the command comment — one comment for
    # the whole orchestration, one writer.
    #
    # Three GitHub facts are the decomposition (ai-flow#200): the sub-issue
    # relationship, the `blocked_by` edge, and the assignee — a sub-issue a
    # human holds is that human's step, never dispatched. No prose in any
    # body is read for the decomposition.
    #
    # A child is a `/build` comment this App posts on the sub-issue
    # (ai-flow#115) — `--base=<pr urls>` for the dependency PRs it stacks
    # on, `--for=<login>` for the human whose run this is — which the
    # workflow dispatches like a human's command (the authorize gate admits
    # comments performed via this App). The children of a wave run at once
    # on whatever runner slots their repos see; this job holds its own slot
    # and polls their comments for the outcome trailer each /build panel
    # ends in (Build::Outcome::Trailer), then moves to the next wave. The
    # orchestrator never builds in-process: without the App there is no
    # identity to post as, and the run refuses.
    #
    # Nodes the orchestrator cannot drive — intended-repo fallbacks (App not
    # installed where the work must land) and human-held steps — are
    # listed with an explicit reason, and their dependents are reported as
    # blocked until those issues close. No silent skips. An issue another
    # plan owns is never a sub-issue here; it gates its dependents through
    # the `blocked_by` edge alone, satisfied once it closes. An adopted
    # issue is the plan's own: reparented at /split --apply, a native
    # sub-issue like a created one, and driven like one.
    class BuildSplit
      extend T::Sig

      INTEGRATION_TITLE_PREFIX = "Integration:"

      # Seconds between polls of a wave's children. Each poll is one API
      # read per running child; a child run is minutes long.
      DEFAULT_INTERVAL = 30

      # Where the run narrates itself unless told otherwise: the job log.
      DEFAULT_LOG = T.let(->(line) { $stdout.puts(line) }, T.proc.params(line: String).void)

      class Error < StandardError; end

      # No App in the job env: the children would have to be posted as
      # github-actions[bot], whose comments the workflow never dispatches.
      class NoAppError < Error; end

      # The child /build posted on a sub-issue: the command comment the
      # orchestrator reads the outcome off, and the child's Actions run
      # once its dispatcher's panel has named it. Every node a child was
      # posted for keeps its child, so the panel links both for the row's
      # whole life.
      class Child
        extend T::Sig

        sig { returns(String) }
        attr_reader :repo

        sig { returns(Integer) }
        attr_reader :comment_id

        sig { returns(String) }
        attr_reader :comment_url

        sig { returns(T.nilable(String)) }
        attr_reader :run_url

        # @param repo [String] the sub-issue's repo (the comment's)
        # @param comment_id [Integer] the posted /build comment
        # @param comment_url [String]
        # @param run_url [String, nil] the child's Actions run, once known
        sig { params(repo: String, comment_id: Integer, comment_url: String, run_url: T.nilable(String)).void }
        def initialize(repo:, comment_id:, comment_url:, run_url: nil)
          @repo = repo
          @comment_id = comment_id
          @comment_url = comment_url
          @run_url = run_url
        end

        # @param run_url [String]
        # @return [Child] the same child, with its run known
        sig { params(run_url: String).returns(Child) }
        def with_run(run_url)
          Child.new(repo: @repo, comment_id: @comment_id, comment_url: @comment_url, run_url: run_url)
        end
      end

      # One sub-issue's orchestration state, rendered exhaustively by
      # checklist_lines. Absence from the progress map means "queued": the
      # run will post it once its dependencies have built.
      module Progress
        extend T::Helpers
        include Kernel # is_a? for srb without the experimental requires_ancestor
        sealed!

        # A node whose child was posted: the child is kept for the panel's
        # links whatever the outcome.
        module Dispatched
          extend T::Sig
          extend T::Helpers
          include Progress
          abstract!
          sealed!

          sig { abstract.returns(Child) }
          def child; end
        end

        # /build opened PRs for the sub-issue (one per changed target;
        # multi-target sub-issues open several). The PR objects (not just
        # urls) are kept: dependents stack on their repo/head pairs.
        class Built
          extend T::Sig
          include Dispatched

          sig { returns(T::Array[GitHub::PullRequest]) }
          attr_reader :prs

          sig { override.returns(Child) }
          attr_reader :child

          # @param prs [Array<GitHub::PullRequest>] non-empty, primary first
          # @param child [Child]
          sig { params(prs: T::Array[GitHub::PullRequest], child: Child).void }
          def initialize(prs:, child:)
            @prs = prs
            @child = child
          end
        end

        # /build ran but the pass produced no code changes.
        class NoChanges
          extend T::Sig
          include Dispatched

          sig { override.returns(Child) }
          attr_reader :child

          # @param child [Child]
          sig { params(child: Child).void }
          def initialize(child:)
            @child = child
          end
        end

        # The orchestrator cannot drive this node (intended-repo fallback:
        # the App is not installed where the work lands) — never enters a
        # wave.
        class Skipped
          extend T::Sig
          include Progress

          sig { returns(String) }
          attr_reader :reason

          # @param reason [String]
          sig { params(reason: String).void }
          def initialize(reason:)
            @reason = reason
          end
        end

        # A human step — a sub-issue with a human assignee (`manual: true` in
        # the spec puts the champion there at apply; a human who assigns
        # themself an agent shard makes it theirs the same way): a ruleset,
        # a grant, an App install. Not failure, not an external owner — just
        # not /build's to do. Dependents wait until the human closes it.
        # Known before the run (never enters a wave), or reported by a
        # child whose issue a human took after the run read it — then the
        # child is kept for the row's links.
        class Manual
          extend T::Sig
          include Progress

          sig { returns(T.nilable(Child)) }
          attr_reader :child

          # @param child [Child, nil] the child that found the hold, when
          #   one was posted
          sig { params(child: T.nilable(Child)).void }
          def initialize(child: nil)
            @child = child
          end
        end

        # /build found the repo's persistent workspace held by another
        # process and did not start (Build::Outcome::Busy). The lock dies
        # with its holder, so a held tree means a process is alive there
        # unobserved: a human finds it, then re-runs. Dependents wait.
        class Deferred
          extend T::Sig
          include Dispatched

          sig { override.returns(Child) }
          attr_reader :child

          # @param child [Child]
          sig { params(child: Child).void }
          def initialize(child:)
            @child = child
          end
        end

        # The child /build is posted and has not reported yet.
        class Running
          extend T::Sig
          include Dispatched

          sig { override.returns(Child) }
          attr_reader :child

          # @param child [Child]
          sig { params(child: Child).void }
          def initialize(child:)
            @child = child
          end
        end

        # The child /build failed (its panel is the ⚠️ one). Blocks
        # dependents like any undrivable node; the rest of the plan goes on.
        class Failed
          extend T::Sig
          include Dispatched

          sig { override.returns(Child) }
          attr_reader :child

          # @param child [Child]
          sig { params(child: Child).void }
          def initialize(child:)
            @child = child
          end
        end

        # A dependency is skipped, manual, blocked, deferred, failed, or an
        # open external issue. Every such dependency is kept: the row
        # points the reader at each one.
        class Blocked
          extend T::Sig
          include Progress

          sig { returns(T::Array[String]) }
          attr_reader :blockers

          # @param blockers [Array<String>] "owner/repo#n" refs, dependency order
          sig { params(blockers: T::Array[String]).void }
          def initialize(blockers:)
            @blockers = blockers
          end
        end
      end

      # @param context [AiFlow::Context]
      # @param github [AiFlow::GitHub]
      # @param result_writer [AiFlow::ResultWriter]
      # @param interval [Integer] seconds between polls
      # @param sleeper [#call] what waits `interval` seconds — Kernel#sleep,
      #   or a recorder in tests
      # @param log [#call] where the run narrates itself, one line at a
      #   time — the job log (stdout) in Actions, a recorder in tests
      #   (ai-flow#128)
      # @param summary_path [String, nil] the run page's step summary file
      #   (GITHUB_STEP_SUMMARY); each checklist publish overwrites it so the
      #   run page shows the latest. nil outside Actions.
      sig do
        params(
          context: Context,
          github: GitHub,
          result_writer: ResultWriter,
          interval: Integer,
          sleeper: T.proc.params(seconds: Integer).void,
          log: T.proc.params(line: String).void,
          summary_path: T.nilable(String),
        ).void
      end
      def initialize(context:, github:, result_writer:, interval: DEFAULT_INTERVAL, sleeper: ->(seconds) { sleep(seconds) },
        log: DEFAULT_LOG, summary_path: self.class.summary_path_from_env)
        @context = context
        @github = github
        @result_writer = result_writer
        @interval = interval
        @sleeper = sleeper
        @log = log
        @summary_path = summary_path
        # The blocked_by edges, read once per sub-issue: the wave sort, the
        # blockage propagation and the base-PR lookup all walk them.
        @blockers = T.let({}, T::Hash[String, T::Array[GitHub::Issue]])
      end

      class << self
        extend T::Sig

        # @return [String, nil] GITHUB_STEP_SUMMARY when Actions set it
        sig { returns(T.nilable(String)) }
        def summary_path_from_env
          path = ENV["GITHUB_STEP_SUMMARY"].to_s
          path.empty? ? nil : path
        end
      end

      # @param segment [CommentParser::Segment]
      # @return [void]
      sig { params(segment: CommentParser::Segment).void }
      def run(segment)
        unless @context.app_configured?
          raise NoAppError, "/build --split fans out as /build comments posted by the ai-flow App, " \
                            "and this run has no App (allow_token_fallback) — register the App to use it."
        end

        parent = @github.issue(@context.owner_repo, @context.number)
        sub_issues = open_sub_issues
        raise GitHub::Error, "no open sub-issues — run /split first" if sub_issues.empty?

        sub_issues = ensure_integration_sub_issue(parent, sub_issues)
        # The panel lists every node in dependency order, driven or not;
        # the waves schedule the driven ones.
        ordered = topological_waves(sub_issues, {}).flatten
        progress = undrivable_progress(sub_issues)
        waves = topological_waves(sub_issues, progress)
        @log.call("/build --split: #{waves.flatten.size} sub-issues in #{waves.size} waves")
        publish_checklist(segment, ordered, progress)

        waves.each_with_index do |wave, index|
          @log.call("::group::wave #{index + 1}/#{waves.size} — #{wave.size} children")
          wave.each do |issue|
            progress[ref_of(issue)] = blocked_by_run(issue, progress) || post_child(issue, progress)
          end
          publish_checklist(segment, ordered, progress)
          await_wave(segment, wave, ordered, progress)
          @log.call("::endgroup::")
        end
      end

      private

      # Post one sub-issue's child /build, carrying its dependencies' PRs
      # and the requesting human.
      #
      # @param issue [GitHub::Issue]
      # @param progress [Hash{String => Progress}] ref => progress so far
      # @return [Progress::Running]
      sig { params(issue: GitHub::Issue, progress: T::Hash[String, Progress]).returns(Progress::Running) }
      def post_child(issue, progress)
        comment = @github.post_issue_comment(issue.repo, issue.number, child_command(issue, progress))
        @log.call("#{ref_of(issue)} posted → #{comment.html_url}")
        Progress::Running.new(child: Child.new(repo: issue.repo, comment_id: comment.id, comment_url: comment.html_url))
      end

      # @param issue [GitHub::Issue]
      # @param progress [Hash{String => Progress}]
      # @return [String] the child's command line
      sig { params(issue: GitHub::Issue, progress: T::Hash[String, Progress]).returns(String) }
      def child_command(issue, progress)
        urls = base_prs_for(issue, progress).map(&:html_url)
        words = ["/build"]
        words << "--base=#{urls.join(",")}" unless urls.empty?
        words << "--for=#{@context.commenter_login}" if @context.commenter_login
        words.join(" ")
      end

      # Poll the wave's running children until every one has reported,
      # re-publishing the checklist after each poll — one writer, reading
      # the children's own comments rather than trusting memory.
      #
      # @return [void] mutates `progress` in place
      sig do
        params(
          segment: CommentParser::Segment,
          wave: T::Array[GitHub::Issue],
          ordered: T::Array[GitHub::Issue],
          progress: T::Hash[String, Progress],
        ).void
      end
      def await_wave(segment, wave, ordered, progress)
        loop do
          running = wave.select { |issue| progress[ref_of(issue)].is_a?(Progress::Running) }
          break if running.empty?

          @sleeper.call(@interval)
          running.each do |issue|
            entry = T.cast(progress.fetch(ref_of(issue)), Progress::Running)
            progress[ref_of(issue)] = read_child(ref_of(issue), entry)
          end
          # A child that failed or found its tree held blocks downstream
          # now, not when its dependents' wave comes up — and a node
          # already blocked gains it as a second pointer.
          propagate_blocked(ordered, ordered.map { |issue| ref_of(issue) }, progress)
          publish_checklist(segment, ordered, progress)
        end
      end

      # Read a child's comment: no trailer yet means still running;
      # otherwise the trailer's kind is the node's progress. Either way
      # the same body names the child's run once its dispatcher has
      # posted a panel — noted the first time it shows (ai-flow#128).
      #
      # @param ref [String] "owner/repo#n", for the log
      # @param entry [Progress::Running]
      # @return [Progress]
      sig { params(ref: String, entry: Progress::Running).returns(Progress) }
      def read_child(ref, entry)
        body = @github.issue_comment(entry.child.repo, entry.child.comment_id).body
        child = note_run(ref, entry.child, ResultWriter.run_url_of(body))
        trailer = Build::Outcome::Trailer.parse(body)
        return Progress::Running.new(child: child) unless trailer

        outcome = outcome_of(trailer, child)
        @log.call("#{ref} #{describe(outcome)}")
        outcome
      end

      # @param ref [String]
      # @param child [Child]
      # @param run_url [String, nil] what the child's panel names now
      # @return [Child] the child, with the run once known
      sig { params(ref: String, child: Child, run_url: T.nilable(String)).returns(Child) }
      def note_run(ref, child, run_url)
        return child if run_url.nil? || child.run_url

        @log.call("#{ref} run: #{run_url}")
        child.with_run(run_url)
      end

      # What a child's trailer resolves to — a reported node, never Running.
      Reported = T.type_alias do
        T.any(Progress::Built, Progress::NoChanges, Progress::Deferred, Progress::Failed, Progress::Manual)
      end

      # @param trailer [Build::Outcome::Trailer]
      # @param child [Child]
      # @return [Reported] the node's progress, read off the trailer's kind
      sig { params(trailer: Build::Outcome::Trailer, child: Child).returns(Reported) }
      def outcome_of(trailer, child)
        case (kind = trailer.kind)
        when Build::Outcome::Trailer::Kind::PrOpened, Build::Outcome::Trailer::Kind::AlreadyOpen
          prs = trailer.pr_urls.map { |url| @github.pull_request(*GitHub.parse_pull_request_url(url)) }
          Progress::Built.new(prs: prs, child: child)
        when Build::Outcome::Trailer::Kind::NothingToBuild then Progress::NoChanges.new(child: child)
        when Build::Outcome::Trailer::Kind::Busy then Progress::Deferred.new(child: child)
        when Build::Outcome::Trailer::Kind::Failed then Progress::Failed.new(child: child)
        when Build::Outcome::Trailer::Kind::Held then Progress::Manual.new(child: child)
        else T.absurd(kind)
        end
      end

      # @param outcome [Reported] a child's read outcome
      # @return [String] its log line, minus the ref
      sig { params(outcome: Reported).returns(String) }
      def describe(outcome)
        case outcome
        when Progress::Built then "built: #{outcome.prs.map(&:html_url).join(", ")}"
        when Progress::NoChanges then "no changes"
        when Progress::Deferred then "deferred: its persistent workspace is held (#{outcome.child.comment_url})"
        when Progress::Failed then "failed: #{outcome.child.comment_url}"
        when Progress::Manual then "held by a human: #{T.must(outcome.child).comment_url}"
        else T.absurd(outcome)
        end
      end

      # Blockage that arose during this run — a dependency deferred by a
      # held workspace, or failed — which the pre-run pass
      # (undrivable_progress) could not know.
      #
      # @param issue [GitHub::Issue]
      # @param progress [Hash{String => Progress}] ref => progress so far
      # @return [Progress::Blocked, nil]
      sig { params(issue: GitHub::Issue, progress: T::Hash[String, Progress]).returns(T.nilable(Progress::Blocked)) }
      def blocked_by_run(issue, progress)
        blockers = dependencies_of(issue).select { |dep| undrivable?(progress[dep]) }
        return nil if blockers.empty?

        @log.call("#{ref_of(issue)} blocked by #{blockers.join(", ")}")
        Progress::Blocked.new(blockers: blockers)
      end

      # The dependency PRs a stacked build cuts its branches from: every
      # already-built dependency contributes its PRs, dependency order
      # preserved. Satisfied externals and no-change builds have no PRs —
      # a dependent left with none forks from the default branch (Build
      # owns that fallback, per target repo).
      #
      # @param issue [GitHub::Issue]
      # @param progress [Hash{String => Progress}] ref => progress so far
      # @return [Array<GitHub::PullRequest>]
      sig do
        params(issue: GitHub::Issue, progress: T::Hash[String, Progress])
          .returns(T::Array[GitHub::PullRequest])
      end
      def base_prs_for(issue, progress)
        dependencies_of(issue).flat_map do |dep|
          entry = progress[dep]
          entry.is_a?(Progress::Built) ? entry.prs : []
        end
      end

      # @return [String] "owner/repo#n" — the dependency key (numbers alone
      #   collide across repos now that sub-issues route cross-repo)
      sig { params(issue: GitHub::Issue).returns(String) }
      def ref_of(issue)
        "#{issue.repo}##{issue.number}"
      end

      # @return [Array<GitHub::Issue>]
      sig { returns(T::Array[GitHub::Issue]) }
      def open_sub_issues
        @github.sub_issues(@context.owner_repo, @context.number).select(&:open?)
      end

      # Pre-mark every node the orchestrator does not drive (human-held
      # step, fallback placeholder), plus everything (transitively)
      # depending on one — those enter the checklist under "not driven" and
      # never reach the build loop. A held node is a human's whatever else
      # is true of it, so the assignee wins over the fallback note.
      #
      # @return [Hash{String => Progress}] ref => progress
      sig { params(sub_issues: T::Array[GitHub::Issue]).returns(T::Hash[String, Progress]) }
      def undrivable_progress(sub_issues)
        refs = sub_issues.map { |issue| ref_of(issue) }
        progress = T.let({}, T::Hash[String, Progress])

        sub_issues.each do |issue|
          ref = ref_of(issue)
          if issue.assigned?
            progress[ref] = Progress::Manual.new
          elsif (intended = issue.body[/^Intended repo:\s*(.+)$/, 1])
            progress[ref] = Progress::Skipped.new(
              reason: "Fallback placeholder: the work lands in #{intended.strip}, " \
                      "where the ai-flow App is not installed",
            )
          end
        end

        propagate_blocked(sub_issues, refs, progress)
        progress
      end

      # A dependent is blocked by every dependency that is not driven
      # (skipped, manual, blocked) and every external issue (outside the
      # sub-issue set) still open. A closed manual step is not in the open
      # sub-issue set at all, so its dependents are free on the next run.
      # Fixpoint loop, since blockage travels along dependency chains and a
      # node's blocker list grows as its dependencies get blocked.
      #
      # @return [void] mutates `progress` in place
      sig do
        params(
          sub_issues: T::Array[GitHub::Issue],
          refs: T::Array[String],
          progress: T::Hash[String, Progress],
        ).void
      end
      def propagate_blocked(sub_issues, refs, progress)
        loop do
          changed = T.let(false, T::Boolean)
          sub_issues.each do |issue|
            ref = ref_of(issue)
            current = progress[ref]
            next if current && !current.is_a?(Progress::Blocked)

            blockers = dependencies_of(issue).select { |dep| blocking?(dep, refs, progress) }
            next if blockers.empty? || (current.is_a?(Progress::Blocked) && current.blockers == blockers)

            progress[ref] = Progress::Blocked.new(blockers: blockers)
            changed = true
          end
          break unless changed
        end
      end

      # @return [Boolean]
      sig do
        params(dep: String, refs: T::Array[String], progress: T::Hash[String, Progress])
          .returns(T::Boolean)
      end
      def blocking?(dep, refs, progress)
        return undrivable?(progress[dep]) if refs.include?(dep)

        external_issue_open?(dep)
      end

      # @return [Boolean] whether the entry marks a node the orchestration
      #   will not build
      sig { params(entry: T.nilable(Progress)).returns(T::Boolean) }
      def undrivable?(entry)
        entry.is_a?(Progress::Skipped) || entry.is_a?(Progress::Manual) || entry.is_a?(Progress::Blocked) ||
          entry.is_a?(Progress::Deferred) || entry.is_a?(Progress::Failed)
      end

      # @return [Boolean] whether an out-of-set blocker is still open — a
      #   closed one is satisfied. The edge carries the blocker's state, so
      #   nothing is fetched; a blocker the edge does not name (it cannot
      #   happen: refs come from the edges) counts as open — fail closed.
      sig { params(ref: String).returns(T::Boolean) }
      def external_issue_open?(ref)
        blocker = @blockers.values.flatten.find { |issue| ref_of(issue) == ref }
        blocker.nil? || blocker.open?
      end

      # The issue's native `blocked_by` edges, read once.
      #
      # @return [Array<GitHub::Issue>] the blocking issues
      sig { params(issue: GitHub::Issue).returns(T::Array[GitHub::Issue]) }
      def blockers_of(issue)
        @blockers[ref_of(issue)] ||= @github.blocked_by(issue.repo, issue.number)
      end

      # @return [Array<String>] "owner/repo#n" refs of the issue's blockers
      sig { params(issue: GitHub::Issue).returns(T::Array[String]) }
      def dependencies_of(issue)
        blockers_of(issue).map { |blocker| ref_of(blocker) }
      end

      # The integration step must be its own sub-issue, built last. When the
      # split didn't create one, we do — blocked by every other sub-issue
      # (so it stays blocked while any skipped node's work is outstanding).
      # An edge GitHub refuses is logged; the integration still waits on the
      # rest.
      #
      # @return [Array<GitHub::Issue>] sub-issues including the integration one
      sig do
        params(parent: GitHub::Issue, sub_issues: T::Array[GitHub::Issue])
          .returns(T::Array[GitHub::Issue])
      end
      def ensure_integration_sub_issue(parent, sub_issues)
        return sub_issues if sub_issues.any? { |issue| issue.title.start_with?(INTEGRATION_TITLE_PREFIX) }

        body = "Integrate the sub-issue builds of ##{parent.number} into a coherent whole " \
               "(cross-cutting wiring, shared refactors, end-to-end verification).\n\n" \
               "#{integration_targets_line(parent, sub_issues)}"
        created = @github.create_issue(
          @context.owner_repo,
          title: "#{INTEGRATION_TITLE_PREFIX} #{parent.title}",
          body: "#{body.rstrip}\n",
        )
        sub_issue_id = @github.api("repos/#{@context.owner_repo}/issues/#{created.number}").fetch("id")
        @github.add_sub_issue(@context.owner_repo, @context.number, sub_issue_id)
        sub_issues.each do |issue|
          @github.add_blocked_by(created.repo, created.number, blocking_repo: issue.repo, blocking_number: issue.number)
        rescue GitHub::Error => e
          @log.call("#{ref_of(created)}: could not record blocked by #{ref_of(issue)} (#{e.message})")
        end
        sub_issues + [created]
      end

      # The integration build must check out the code the siblings landed
      # in, not this (possibly code-less) planning repo: inherit the
      # parent's Target repos: line, else declare the sub-issues' own
      # repos. Same-repo plans keep an unadorned body — the issue's repo is
      # the implicit target.
      #
      # @return [String] a "Target repos: …\n" line, "" when the parent's
      #   repo is the only target
      sig { params(parent: GitHub::Issue, sub_issues: T::Array[GitHub::Issue]).returns(String) }
      def integration_targets_line(parent, sub_issues)
        declared = parent.body[/^Target repos?:\s*(.+)$/, 1]
        return "Target repos: #{declared.strip}\n" if declared

        repos = sub_issues.map(&:repo).uniq
        repos == [@context.owner_repo] ? "" : "Target repos: #{repos.join(", ")}\n"
      end

      # Kahn's algorithm over the `blocked_by` edges, yielding waves
      # (all issues whose dependencies are already built). Skipped/blocked
      # nodes never enter a wave; satisfied external dependencies (closed
      # issues) are ignored; a cycle is a hard error.
      #
      # @return [Array<Array<GitHub::Issue>>]
      sig do
        params(sub_issues: T::Array[GitHub::Issue], progress: T::Hash[String, Progress])
          .returns(T::Array[T::Array[GitHub::Issue]])
      end
      def topological_waves(sub_issues, progress)
        remaining = sub_issues.reject { |issue| progress.key?(ref_of(issue)) }
                              .to_h { |issue| [ref_of(issue), issue] }
        dependencies = remaining.transform_values do |issue|
          dependencies_of(issue).select { |dep| remaining.key?(dep) }
        end

        waves = T.let([], T::Array[T::Array[GitHub::Issue]])
        until remaining.empty?
          built = waves.flatten.map { |issue| ref_of(issue) }
          ready = remaining.values.select { |issue| (dependencies.fetch(ref_of(issue)) - built).empty? }
          raise GitHub::Error, "dependency cycle among sub-issues: #{remaining.keys.join(", ")}" if ready.empty?

          waves << ready.sort_by(&:number)
          ready.each { |issue| remaining.delete(ref_of(issue)) }
        end
        waves
      end

      # The live checklist: one in-place edit per wave posted and per poll.
      # One flat list in dependency order, every node with its glyph —
      # nodes the run does not drive included, with what they wait on.
      #
      # @param ordered [Array<GitHub::Issue>] every open sub-issue, in
      #   dependency order
      # @return [void]
      sig do
        params(
          segment: CommentParser::Segment,
          ordered: T::Array[GitHub::Issue],
          progress: T::Hash[String, Progress],
        ).void
      end
      def publish_checklist(segment, ordered, progress)
        lines = [checklist_headline(ordered, progress), ""]
        ordered.each { |issue| lines.concat(checklist_lines(issue, progress[ref_of(issue)])) }
        @result_writer.write(@context, [[segment, lines.join("\n")]])
        # The run page too — overwritten, so it shows the latest checklist
        # (the dispatcher's own summaries append; this one is a status).
        File.write(@summary_path, "#{lines.join("\n")}\n") if @summary_path
      end

      # The glyph that opens a row: what this run did with the node.
      GLYPHS = T.let(
        {
          Progress::Built => "🛠️",
          Progress::NoChanges => "➖",
          Progress::Running => "⏳",
          Progress::Manual => "✋",
          Progress::Skipped => "⚠️",
          Progress::Deferred => "🔒",
          Progress::Failed => "❌",
          Progress::Blocked => "⛔",
        }.freeze,
        T::Hash[T::Class[Progress], String],
      )
      QUEUED_GLYPH = "🕒"

      # The headline counts the nodes by what they ask of the reader:
      # built (a PR to review, or nothing to do), processing (the run's),
      # needs you (a human's: their step, a config gap, a held tree, a
      # failure — named, since each is an action), blocked (downstream of
      # one of those, or of an open external issue — follow the pointer).
      #
      # @return [String]
      sig { params(ordered: T::Array[GitHub::Issue], progress: T::Hash[String, Progress]).returns(String) }
      def checklist_headline(ordered, progress)
        entries = ordered.map { |issue| progress[ref_of(issue)] }
        built = entries.count { |entry| entry.is_a?(Progress::Built) || entry.is_a?(Progress::NoChanges) }
        processing = entries.count { |entry| entry.nil? || entry.is_a?(Progress::Running) }
        needs_you = ordered.select { |issue| needs_human?(progress[ref_of(issue)]) }
        blocked = entries.count { |entry| entry.is_a?(Progress::Blocked) }

        counts = []
        counts << "built #{built}" if built.positive?
        counts << "processing #{processing}" if processing.positive?
        counts << "needs you #{needs_you.size} (#{needs_you.map { |issue| "[#{ref_of(issue)}](#{issue.html_url})" }.join(", ")})" unless needs_you.empty?
        counts << "blocked #{blocked}" if blocked.positive?

        icon =
          if processing.positive? then "🔄"
          elsif needs_you.any? || blocked.positive? then "⚠️"
          else "✅"
          end
        "#{icon} **/build --split** — #{ordered.size} sub-issues · #{counts.join(" · ")}"
      end

      # @return [Boolean] whether the node is a human's to move: their own
      #   step, a placeholder for an uninstalled App, a held workspace, a
      #   failed child
      sig { params(entry: T.nilable(Progress)).returns(T::Boolean) }
      def needs_human?(entry)
        entry.is_a?(Progress::Manual) || entry.is_a?(Progress::Skipped) ||
          entry.is_a?(Progress::Deferred) || entry.is_a?(Progress::Failed)
      end

      # A node's row: `glyph – owner/repo#n`, then the child's links when
      # one was posted; under it, one nested line per PR or blocker and a
      # sentence where the state needs one. A bare `owner/repo#n` is
      # written only where its GitHub unfurl (icon, title, state) is wanted
      # — the issue, each PR, each blocker — and never two to a line;
      # every other link is explicit, so no title repeats.
      #
      # @return [Array<String>] the row and its nested lines
      sig { params(issue: GitHub::Issue, entry: T.nilable(Progress)).returns(T::Array[String]) }
      def checklist_lines(issue, entry)
        child = child_of(entry)
        head = "- #{entry ? GLYPHS.fetch(entry.class) : QUEUED_GLYPH} – #{ref_of(issue)}"
        head += " – #{child_links(child)}" if child
        nested =
          case entry
          when nil, Progress::Running, Progress::Failed then []
          when Progress::Built then entry.prs.map { |pr| "- #{pr.repo}##{pr.number}" }
          when Progress::NoChanges then ["- No changes needed"]
          when Progress::Skipped then ["- #{entry.reason}"]
          when Progress::Deferred
            ["- Workspace for #{issue.repo} is held by another process — find the holder on the runner box " \
             "(see comment), then re-run `/build --split`"]
          when Progress::Manual
            ["- #{holders_of(issue)} step; close it when done",
             *blocked_by_lines(blockers_of(issue).select(&:open?).map { |blocker| ref_of(blocker) })]
          when Progress::Blocked then blocked_by_lines(entry.blockers)
          else T.absurd(entry)
          end
        [head, *nested.map { |line| "  #{line}" }]
      end

      # @return [Child, nil] the child posted for the node, when one was
      sig { params(entry: T.nilable(Progress)).returns(T.nilable(Child)) }
      def child_of(entry)
        case entry
        when Progress::Dispatched, Progress::Manual then entry.child
        else nil
        end
      end

      # @return [String] "@a, @b's" — or "A human's" when the issue was
      #   unassigned as the run read it and a child found it held since
      sig { params(issue: GitHub::Issue).returns(String) }
      def holders_of(issue)
        return "A human's" unless issue.assigned?

        "#{issue.assignees.map { |login| "@#{login}" }.join(", ")}'s"
      end

      # @param child [Child]
      # @return [String] the child's command comment and, once its
      #   dispatcher named it, its Actions run
      sig { params(child: Child).returns(String) }
      def child_links(child)
        links = ["[comment](#{child.comment_url})"]
        links << "[workflow run](#{child.run_url})" if child.run_url
        "⚙️ #{links.join(", ")}"
      end

      # @param refs [Array<String>] "owner/repo#n" refs
      # @return [Array<String>] a `Blocked by:` line and one nested line per
      #   ref; nothing when there are none
      sig { params(refs: T::Array[String]).returns(T::Array[String]) }
      def blocked_by_lines(refs)
        return [] if refs.empty?

        ["- Blocked by:", *refs.map { |ref| "  - #{ref}" }]
      end
    end
  end
end
