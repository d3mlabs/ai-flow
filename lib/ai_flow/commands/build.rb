# typed: strict
# frozen_string_literal: true

require "fileutils"
require "pathname"
require "shellwords"
require "time"
require "tmpdir"

module AiFlow
  module Commands
    # /build — the code command, on both lifecycle ends.
    #
    # On a plan issue: run the headless agent in an isolated worktree on
    # branch ai/<n>-<slug>, then push and open the PR ourselves (`gh pr
    # create` equivalent) with the closing reference and the ai-flow marker
    # in the body — deterministic because the script authors the PR, not
    # the agent.
    #
    # On a PR (top-level conversation comment only): iterate on the head
    # branch. Bare /build sweeps the outstanding feedback — unresolved
    # review threads plus conversation comments newer than the last ai-flow
    # commit — and addresses it; an instruction takes priority with the
    # sweep as context. Each swept thread gets a threaded reply with its
    # disposition and the commit link; resolving stays with the human.
    class Build
      extend T::Sig

      # A /build pass could not start: the workspace never reached the
      # state the agent is promised. Dispatcher reports these as the ⚠️
      # panel (the run goes red with the reason on the comment, not a
      # stack trace in the job log).
      class Error < StandardError; end

      # A repo-owned mcp.session.start hook failed: the pass's tool surface
      # (e.g. the editor that serves the MCP port) never came up, so the
      # build must not run half-equipped. The stop hook still fires via the
      # ensure before this surfaces.
      class McpSessionError < Error; end

      # How many of a failed session hook's stderr lines ride into its
      # error or warning — the newest ones; the whole stream is in the job
      # log.
      HOOK_STDERR_LINES = 5

      # A `--base` value that names no pull request — the orchestrator's
      # child command was malformed (ai-flow#115).
      class BadBaseError < Error; end

      # Under the container strategy the agent can enter one tree: the
      # slot's own repo in its containerized checkout. An issue whose
      # `Target repos:` names another repo asks for a checkout no container
      # on this host holds (plans#61: out of scope until a need appears) —
      # refused here with the line, never a host-side spawn.
      class UncontainedTargetError < Error; end

      # The App deliberately lacks the `workflows` permission (see
      # docs/attribution.md): GitHub rejects any App push touching workflow
      # files wholesale, and a workflow pushed to a branch could execute on
      # pull_request events before any human merges it. Excluded from every
      # commit; the diff surfaces in the result panel as a suggested patch.
      WORKFLOWS_DIR = ".github/workflows"

      # What both passes run before the work counts as done: the suite and
      # `dev coverage`, the two verbs the CI test job runs in that order
      # (plans#51). The gate prints each uncovered added line as
      # `path:line`, so the agent covers it in the pass instead of
      # learning about it from a red check after the push. The named
      # misses are the ones a natural implementation leaves: the arm no
      # test reaches, the default no test exercises.
      DONE_RULE = "Run the test suite and `dev coverage`; the work is not done while either fails. " \
        "The usual miss is an untested `rescue`/`else`/nil arm or a never-run default; `:nocov:` is not a fix."

      # /build's stamp on the PR body, `<!-- ai-flow:build #N base:<sha> -->`:
      # the issue the PR implements, and — for a stacked build — the commit
      # the branch was cut from: the dependency's head, or the fan-in merge
      # of several. Projects automation reads the issue; the PR's own
      # rebases read the sha as the branch's upstream, the commit everything
      # above is the branch's own (ai-flow#242): a stacked branch holds its
      # dependency's commits by sha, and once the dependency rewrote itself
      # the merge-base with the base falls below them. After a rebase the
      # sha is the base head the branch was moved onto. A build cut from a
      # branch of the repo records none — nothing below its commits changes,
      # so the merge-base is its fork point.
      class Marker
        extend T::Sig
        include ValueEquality::Derived

        PATTERN = /<!-- ai-flow:build #(?<issue>\d+)(?: base:(?<upstream>\h{7,40}))? -->/

        # @return [Integer] the issue the PR implements
        sig { returns(Integer) }
        attr_reader :issue_number

        # @return [String, nil] the sha the branch's own commits sit on;
        #   nil for a build cut from a branch of the repo
        sig { returns(T.nilable(String)) }
        attr_reader :upstream

        # @param issue_number [Integer]
        # @param upstream [String, nil]
        sig { params(issue_number: Integer, upstream: T.nilable(String)).void }
        def initialize(issue_number:, upstream:)
          @issue_number = issue_number
          @upstream = upstream
        end

        sig { override.returns(T::Array[Object]) }
        def equality_members
          [@issue_number, @upstream]
        end

        class << self
          extend T::Sig

          # @param body [String] a PR body, as fetched
          # @return [Marker, nil] nil when the body carries no marker — a
          #   PR /build did not open
          sig { params(body: String).returns(T.nilable(Marker)) }
          def parse(body)
            match = PATTERN.match(body)
            return nil unless match

            new(issue_number: Integer(T.must(match[:issue])), upstream: match[:upstream])
          end
        end

        # @param upstream [String] the sha the branch's commits sit on now
        # @return [Marker] this marker recording it
        sig { params(upstream: String).returns(Marker) }
        def with_upstream(upstream)
          Marker.new(issue_number: issue_number, upstream: upstream)
        end

        # @param body [String] a PR body carrying a marker
        # @return [String] the body with its marker replaced by this one
        sig { params(body: String).returns(String) }
        def write_into(body)
          body.sub(PATTERN, to_s)
        end

        # @return [String] the HTML comment
        sig { returns(String) }
        def to_s
          base = upstream ? " base:#{upstream}" : ""
          "<!-- ai-flow:build ##{issue_number}#{base} -->"
        end
      end

      # What building one plan issue produced. Sealed so the issue-mode
      # panel and the --split orchestrator dispatch exhaustively instead of
      # interpreting a nilable PR hash; carries the per-build panel notes
      # that used to live as instance state reset between sub-builds.
      class Outcome
        extend T::Sig
        extend T::Helpers
        abstract!
        sealed!

        # @return [Array<String>] the landed learning-capture panel notes —
        #   empty when capture was off or the pass yielded nothing
        sig { returns(T::Array[String]) }
        attr_reader :capture_notes

        # @return [String, nil] the workflow diff excluded from the commit
        #   (the App has no workflows permission) — nil when the agent
        #   never touched workflow files
        sig { returns(T.nilable(String)) }
        attr_reader :workflows_patch

        # @param capture_notes [Array<String>]
        # @param workflows_patch [String, nil]
        sig { params(capture_notes: T::Array[String], workflows_patch: T.nilable(String)).void }
        def initialize(capture_notes:, workflows_patch:)
          @capture_notes = capture_notes
          @workflows_patch = workflows_patch
        end

        # @return [Trailer] this outcome as a child run reports it
        sig { abstract.returns(Trailer) }
        def trailer; end

        # The outcome's wire form across the comment boundary (ai-flow#115):
        # the last line of every issue-mode /build panel, an HTML comment
        # GitHub never renders, so the --split orchestrator can read a
        # child run's result off the comment it posted — the one surface
        # the child writes to, at the one moment it finishes. Four kinds:
        # the three outcomes plus `failed`, which the dispatcher stamps on
        # its ⚠️ panel so a crashed child is distinguishable from one still
        # running (no trailer at all).
        class Trailer
          extend T::Sig
          include ValueEquality::Derived

          # A trailer whose kind this dispatcher's vocabulary lacks — a
          # child on a newer ai-flow than its orchestrator.
          class UnknownKindError < StandardError; end

          class Kind < T::Enum
            enums do
              PrOpened = new("pr_opened")
              NothingToBuild = new("nothing_to_build")
              Busy = new("busy")
              Failed = new("failed")
              AlreadyOpen = new("already_open")
              Held = new("held")
            end
          end

          PATTERN = /<!-- ai-flow:outcome (?<fields>[^>]*?) -->/

          sig { returns(Kind) }
          attr_reader :kind

          # @return [Array<String>] the PRs' html urls, primary first;
          #   empty for every kind but PrOpened and AlreadyOpen
          sig { returns(T::Array[String]) }
          attr_reader :pr_urls

          # @param kind [Kind]
          # @param pr_urls [Array<String>]
          sig { params(kind: Kind, pr_urls: T::Array[String]).void }
          def initialize(kind:, pr_urls: [])
            @kind = kind
            @pr_urls = pr_urls
          end

          sig { override.returns(T::Array[Object]) }
          def equality_members
            [@kind, @pr_urls]
          end

          class << self
            extend T::Sig

            # @return [Trailer] the dispatcher's stamp on a failed /build
            sig { returns(Trailer) }
            def failed
              new(kind: Kind::Failed)
            end

            # @param body [String] a command comment's body, as fetched
            # @return [Trailer, nil] nil when the body carries no trailer —
            #   the run has not reported yet
            # @raise [UnknownKindError]
            sig { params(body: String).returns(T.nilable(Trailer)) }
            def parse(body)
              match = PATTERN.match(body)
              return nil unless match

              fields = T.must(match[:fields]).split.to_h { |pair| T.cast(pair.split("=", 2), [String, String]) }
              kind = Kind.try_deserialize(fields["kind"])
              raise UnknownKindError, "unknown /build outcome kind #{fields["kind"].inspect} in #{match[0]}" unless kind

              new(kind: kind, pr_urls: fields.fetch("prs", "").split(",").reject(&:empty?))
            end
          end

          # @return [String] the HTML comment
          sig { returns(String) }
          def to_s
            prs = pr_urls.empty? ? "" : " prs=#{pr_urls.join(",")}"
            "<!-- ai-flow:outcome kind=#{kind.serialize}#{prs} -->"
          end
        end

        # The agent's changes were committed, pushed, and opened as PRs —
        # one per declared target the pass actually changed (multi-target
        # plans open several coordinated PRs, plans#30).
        class PrOpened < Outcome
          extend T::Sig

          # @return [Array<GitHub::PullRequest>] the created PRs, primary
          #   first — the --split orchestrator stacks dependent builds on
          #   their repo/head pairs
          sig { returns(T::Array[GitHub::PullRequest]) }
          attr_reader :prs

          # @param prs [Array<GitHub::PullRequest>] non-empty, primary first
          # @param capture_notes [Array<String>]
          # @param workflows_patch [String, nil]
          sig do
            params(
              prs: T::Array[GitHub::PullRequest],
              capture_notes: T::Array[String],
              workflows_patch: T.nilable(String),
            ).void
          end
          def initialize(prs:, capture_notes:, workflows_patch:)
            super(capture_notes: capture_notes, workflows_patch: workflows_patch)
            @prs = prs
          end

          # @return [Array<String>] the created PRs' html urls, primary first
          sig { returns(T::Array[String]) }
          def urls
            prs.map(&:html_url)
          end

          sig { override.returns(Trailer) }
          def trailer
            Trailer.new(kind: Trailer::Kind::PrOpened, pr_urls: urls)
          end
        end

        # The agent changed nothing committable — possibly only workflow
        # files, which never commit (workflows_patch carries them).
        class NothingToBuild < Outcome
          extend T::Sig

          sig { override.returns(Trailer) }
          def trailer
            Trailer.new(kind: Trailer::Kind::NothingToBuild)
          end
        end

        # The repo's persistent workspace is held by another run (or an
        # operator's on-box reset) — the overlap the runner layer cannot
        # see (ai-flow#116). Nothing ran, nothing failed: the holder is
        # doing this repo's work, and this build is to be re-run when the
        # workspace is free. Exits clean, so the job is not a red check.
        class Busy < Outcome
          extend T::Sig

          # @return [String] the hold, in PersistentWorkspace's words
          #   (the lockfile and how to find the holder)
          sig { returns(String) }
          attr_reader :reason

          # @param reason [String]
          sig { params(reason: String).void }
          def initialize(reason:)
            super(capture_notes: [], workflows_patch: nil)
            @reason = reason
          end

          sig { override.returns(Trailer) }
          def trailer
            Trailer.new(kind: Trailer::Kind::Busy)
          end
        end

        # The issue's branch already heads an open PR. Nothing ran: a
        # build would replace that PR's content under its reviewers, so the
        # PR is the place to iterate, and closing it is how to rebuild.
        class AlreadyOpen < Outcome
          extend T::Sig

          # @return [GitHub::PullRequest] the PR open on the branch
          sig { returns(GitHub::PullRequest) }
          attr_reader :pull_request

          # @param pull_request [GitHub::PullRequest]
          sig { params(pull_request: GitHub::PullRequest).void }
          def initialize(pull_request:)
            super(capture_notes: [], workflows_patch: nil)
            @pull_request = pull_request
          end

          sig { override.returns(Trailer) }
          def trailer
            Trailer.new(kind: Trailer::Kind::AlreadyOpen, pr_urls: [pull_request.html_url])
          end
        end

        # A human holds the issue (it has an assignee): the step is theirs,
        # not the agent's — what /split --apply records for a `manual:`
        # entry and what a human who takes a shard means by it. Nothing
        # ran. The --split orchestrator reads this as a human's step, so
        # dependents stay blocked rather than passing as "no changes".
        class Held < Outcome
          extend T::Sig

          # @return [Array<String>] the holders' logins
          sig { returns(T::Array[String]) }
          attr_reader :assignees

          # @param assignees [Array<String>] non-empty
          sig { params(assignees: T::Array[String]).void }
          def initialize(assignees:)
            super(capture_notes: [], workflows_patch: nil)
            @assignees = assignees
          end

          sig { override.returns(Trailer) }
          def trailer
            Trailer.new(kind: Trailer::Kind::Held)
          end
        end
      end

      # @param context [AiFlow::Context]
      # @param github [AiFlow::GitHub]
      # @param agent [AiFlow::Agent]
      # @param result_writer [AiFlow::ResultWriter]
      # @param executor [AiFlow::Executor]
      # @param workdir [String] the job's repo checkout
      # @param prefix [String] configured command prefix (to recognize old
      #   command comments during the feedback sweep)
      # @param org_invariants [AiFlow::OrgInvariants] the always-on org rules
      #   injected into both prompts — /build checkouts are fresh, so the
      #   dev-rendered org-invariants.mdc is never present (see plans#13)
      # @param learn [AiFlow::Commands::Learn] owns build-time learning
      #   capture (the rubric section, the seed/extract/land mechanics)
      # @param provisioner [AiFlow::WorkspaceProvisioner] equips each target
      #   checkout before the pass
      sig do
        params(
          context: Context,
          github: GitHub,
          agent: Agent,
          result_writer: ResultWriter,
          executor: Executor,
          workdir: String,
          prefix: String,
          org_invariants: OrgInvariants,
          learn: Learn,
          provisioner: WorkspaceProvisioner,
        ).void
      end
      def initialize(context:, github:, agent:, result_writer:, executor:, workdir:, prefix: "",
        org_invariants: OrgInvariants.new(executor: executor),
        learn: Learn.new(
          context: context, github: github, agent: agent, result_writer: result_writer,
          executor: executor, workdir: workdir, prefix: prefix, org_invariants: org_invariants,
        ),
        provisioner: WorkspaceProvisioner.new(executor: executor))
        @context = context
        @github = github
        @agent = agent
        @result_writer = result_writer
        @executor = executor
        @workdir = workdir
        @prefix = prefix
        @org_invariants = org_invariants
        @learn = learn
        @provisioner = provisioner
        @provenance = T.let(Provenance.new(github: github, owner_repo: context.owner_repo), Provenance)
      end

      # @param segment [CommentParser::Segment]
      # @return [void]
      sig { params(segment: CommentParser::Segment).void }
      def run(segment)
        return refuse_review_thread(segment) if @context.review_comment?
        return iterate_on_pull_request(segment) if @context.pull_request?

        issue = @github.issue(@context.owner_repo, @context.number)
        return refuse_staged_spec(segment) if SubtasksSection.spec?(issue.body)

        delegate_requester!(segment)
        outcome = build_issue(issue, extra_instruction: segment.instruction, base_prs: base_prs_from(segment))
        headline =
          case outcome
          when Outcome::PrOpened then "✅ **/build** — opened #{outcome.urls.join(", ")}"
          when Outcome::NothingToBuild then "⚠️ **/build** — the agent made no changes, so no PR was opened."
          when Outcome::Busy then busy_headline(outcome)
          when Outcome::AlreadyOpen then already_open_headline(outcome)
          when Outcome::Held then held_headline(outcome)
          else T.absurd(outcome)
          end
        blocks = [headline] + outcome.capture_notes + workflows_notes(outcome) + sub_issues_notes
        blocks << outcome.trailer.to_s
        @result_writer.write(@context, [[segment, blocks.join("\n\n")]])
      end

      # Build one issue end to end. A --split child stacks on its
      # dependencies' PRs (`--base=`): each target checkout starts from the
      # matching base heads (and the PR opens against the last one) instead
      # of the default branch. An issue a human holds is not built at all.
      #
      # @param issue [GitHub::Issue]
      # @param extra_instruction [String]
      # @param base_prs [Array<GitHub::PullRequest>] dependency PRs to
      #   stack on, dependency order; repos with no matching PR fork from
      #   the default branch
      # @return [Outcome]
      sig do
        params(issue: GitHub::Issue, extra_instruction: String, base_prs: T::Array[GitHub::PullRequest])
          .returns(Outcome)
      end
      def build_issue(issue, extra_instruction: "", base_prs: [])
        return Outcome::Held.new(assignees: issue.assignees) if issue.assigned?

        issue_repo = issue.repo
        code_repos = target_repos_for(issue, issue_repo)
        branch = branch_name(issue)
        # Re-read, whatever the caller held: a dependency PR that merged
        # since (the orchestrator queued this child a wave ago; a human
        # merged in between) has no head branch to stack on any more.
        bases_by_repo = base_prs.map { |pr| @github.pull_request(pr.repo, pr.number) }.group_by(&:repo)
        open_pr = code_repos.filter_map { |repo| @github.open_pull_request_for_head(repo, branch) }.first
        return Outcome::AlreadyOpen.new(pull_request: open_pr) if open_pr

        build_in_workspaces(code_repos, issue, issue_repo, branch, bases_by_repo, extra_instruction)
      rescue PersistentWorkspace::BusyError => e
        Outcome::Busy.new(reason: e.message)
      end

      private

      # The dependency PRs a child command names (`--base=<url>,<url>`,
      # ai-flow#115), fetched by url — the same bases the in-process
      # orchestrator passes as objects.
      #
      # @param segment [CommentParser::Segment]
      # @return [Array<GitHub::PullRequest>] dependency order
      # @raise [BadBaseError]
      sig { params(segment: CommentParser::Segment).returns(T::Array[GitHub::PullRequest]) }
      def base_prs_from(segment)
        urls = segment.option("base").to_s.split(",").reject(&:empty?)
        urls.map do |url|
          repo, number = GitHub.parse_pull_request_url(url)
          @github.pull_request(repo, number)
        rescue GitHub::Error => e
          raise BadBaseError, "--base #{url.inspect}: #{e.message}"
        end
      end

      # `--for=<login>` on a comment this App authored re-points the
      # requesting human (ai-flow#115); on anyone else's comment the flag
      # is inert — a human signs their own name.
      #
      # @param segment [CommentParser::Segment]
      # @return [void]
      sig { params(segment: CommentParser::Segment).void }
      def delegate_requester!(segment)
        login = segment.option("for")
        return unless login && @context.app_authored?

        login = login.delete_prefix("@")
        @context.on_behalf_of!(login: login, id: @github.user_id(login))
      end

      # The build proper, once the workspaces are the run's: stack, branch,
      # provision, agent pass, commit, PR.
      #
      # @param code_repos [Array<String>]
      # @param issue [GitHub::Issue]
      # @param issue_repo [String]
      # @param branch [String]
      # @param bases_by_repo [Hash{String => Array<GitHub::PullRequest>}]
      # @param extra_instruction [String]
      # @return [Outcome]
      sig do
        params(
          code_repos: T::Array[String],
          issue: GitHub::Issue,
          issue_repo: String,
          branch: String,
          bases_by_repo: T::Hash[String, T::Array[GitHub::PullRequest]],
          extra_instruction: String,
        ).returns(Outcome)
      end
      def build_in_workspaces(code_repos, issue, issue_repo, branch, bases_by_repo, extra_instruction)
        in_workspaces(code_repos) do |checkouts|
          upstreams = T.let({}, T::Hash[String, String])
          checkouts.each do |repo, checkout|
            upstream = stack_on_bases(checkout, bases_by_repo.fetch(repo, []))
            upstreams[repo] = upstream if upstream
            create_branch(checkout, branch)
            @provisioner.provision(repo, checkout)
          end
          # The first declared target is the primary: the agent's working
          # directory, the capture surface, and the PR that closes the plan.
          primary_repo, primary = T.must(checkouts.first)
          capture = capture_learnings?(primary_repo, primary)
          @learn.seed_capture(primary, issue_capture_source(issue, issue_repo)) if capture
          output = with_mcp_session(primary) do
            @agent.launch(
              prompt: build_prompt(issue, extra_instruction, capture: capture, checkouts: checkouts),
              workdir: primary, command: Command::Build.new,
              force: true,
            )
          end
          # The agent may have run for close to the token's lifetime; the
          # write phase (commit, push, PR) starts on a fresh mint.
          @executor.refresh_auth!
          workflow_patches = T.let([], T::Array[String])
          committed = checkouts.select do |repo, checkout|
            run!(["git", "add", "-A"], chdir: checkout)
            @learn.extract_capture(checkout) if capture && repo == primary_repo
            if (patch = extract_workflows_patch(checkout))
              # Multi-target patches carry a repo header so the human applies
              # each hunk in the matching checkout.
              workflow_patches << (checkouts.size == 1 ? patch : "# #{repo}\n#{patch}")
            end
            commit_staged(checkout, issue)
          end
          workflows_patch = workflow_patches.empty? ? nil : workflow_patches.join("\n")
          if committed.empty?
            # A pass may yield learnings without code changes — land them
            # even though no code PR opens.
            next Outcome::NothingToBuild.new(
              capture_notes: landed_capture_notes(capture, output), workflows_patch: workflows_patch,
            )
          end

          created = committed.map do |repo, checkout|
            refuse_open_pull_request!(repo, branch)
            push_branch(checkout, branch)
            pr, body = open_pull_request(
              repo, issue_repo, issue, branch,
              primary: repo == primary_repo,
              base: base_branch_for(repo, bases_by_repo.fetch(repo, [])),
              upstream: upstreams[repo],
            )
            [repo, pr, body]
          end
          cross_link_pull_requests(created)
          Outcome::PrOpened.new(
            prs: created.map { |_repo, pr, _body| pr },
            capture_notes: landed_capture_notes(capture, output), workflows_patch: workflows_patch,
          )
        end
      end

      # ---- Split-state guards (issue mode) ----

      # An unapplied /split proposal makes the plan-of-record ambiguous;
      # building past it would silently discard the human's own staging —
      # refuse, naming the next command (never silent).
      #
      # @return [void]
      sig { params(segment: CommentParser::Segment).void }
      def refuse_staged_spec(segment)
        @result_writer.write(
          @context,
          [[segment, "ℹ️ **/build** — this plan has a staged /split proposal. `/split --apply` it " \
                     "or delete the `#{SubtasksSection::HEADER}` section, then re-run /build."]],
        )
      end

      # Applied sub-issues are a committed valid state: building the whole
      # plan across them is a legitimate deliberate call, so the human is
      # informed, never blocked. No open sub-issues contributes no blocks.
      #
      # @return [Array<String>] zero or one informational panel blocks
      sig { returns(T::Array[String]) }
      def sub_issues_notes
        open_subs = open_sub_issues
        open_subs.empty? ? [] : [sub_issues_note(open_subs)]
      end

      # @return [Array<AiFlow::GitHub::Issue>] the plan's open sub-issues
      sig { returns(T::Array[GitHub::Issue]) }
      def open_sub_issues
        @github.sub_issues(@context.owner_repo, @context.number).select(&:open?)
      end

      # @param open_subs [Array<AiFlow::GitHub::Issue>] non-empty
      # @return [String]
      sig { params(open_subs: T::Array[GitHub::Issue]).returns(String) }
      def sub_issues_note(open_subs)
        listing = open_subs.map { |issue| "#{issue.repo}##{issue.number}" }.join(", ")
        "ℹ️ This plan has #{open_subs.size} open sub-issue(s) (#{listing}) — this /build covered the " \
          "whole plan; close or /build them individually if they were meant to scope the work."
      end

      # ---- PR-iteration mode ----

      # /build is PR-scoped (the sweep), so firing it from one review thread
      # would look thread-scoped and act PR-scoped — refuse at the point of
      # use, without failing the run.
      #
      # @return [void]
      sig { params(segment: CommentParser::Segment).void }
      def refuse_review_thread(segment)
        @result_writer.write(
          @context,
          [[segment, "ℹ️ **/build** — /build runs from the PR conversation, not a review thread. " \
                     "Leave the feedback as a plain comment here and post /build as a top-level " \
                     "comment — the sweep picks this thread up."]],
        )
      end

      # @param segment [CommentParser::Segment]
      # @return [void]
      sig { params(segment: CommentParser::Segment).void }
      def iterate_on_pull_request(segment)
        branch = checkout_head_branch
        # Provision on the branch as checked out, before the rebase: a
        # rebase that stops leaves conflict markers in the tree for the
        # agent, and `dev deps install` must not read them — in dev's own
        # repo, dev is the checkout (dev#689), so a marker in lib/ is a
        # SyntaxError at provisioning (dev#729). A base that moved the lock
        # is the agent's own `dev up` to pick up after the pass. The org
        # invariants are read here for the same reason: `dev learnings
        # invariants` loads dev from this checkout, and a marker in lib/
        # fails the load (dev#860).
        @provisioner.provision(@context.owner_repo, @workdir)
        @org_invariants.read!
        rebase = rebase_onto_base
        threads = sweepable_threads
        comments = fresh_conversation_comments
        if segment.instruction.empty? && threads.empty? && comments.empty?
          # A conflicting PR is something to address on its own: a clean
          # rebase is pushed as is, no agent needed; a stopped one goes on
          # to the agent with the conflicts as its whole scope.
          if rebase.nil?
            @result_writer.write(
              @context,
              [[segment, "ℹ️ **/build** — nothing to address: no instruction, no unresolved review " \
                         "threads, and no new discussion since the last ai-flow commit."]],
            )
            return
          elsif !rebase.in_progress?
            sha = commit_and_push(segment, rebased: true)
            record_fork_point(rebase)
            headline = "✅ **/build** — #{rebase_note(rebase)}; head is #{commit_link(T.must(sha))}. Nothing else to address."
            @result_writer.write(@context, [[segment, ([headline] + rebase_warnings(rebase)).join("\n\n")]])
            return
          end
        end

        # A learning proposal PR's learning files are its content: the pass
        # edits them on the branch, and nothing is split out to a capture.
        capture = RepoConfig.load(@workdir).learn_on_build? && !Learn.proposal_branch?(branch)
        @learn.seed_capture(@workdir, pr_capture_source) if capture
        output = begin
          @agent.launch(
            prompt: iteration_prompt(segment, branch, threads, comments, capture: capture, rebase: rebase),
            workdir: @workdir, command: Command::Build.new, force: true,
          )
        rescue Agent::Error
          # A launch that fails with the rebase stopped (a refused key, a
          # dead transport) leaves the checkout as it was, not mid-rebase
          # with the markers the agent never saw (dev#860).
          rebase.abort! if rebase&.in_progress?
          raise
        end
        parsed = AgentOutput.parse(output)
        # The agent may have run for close to the token's lifetime; the
        # write phase (push + replies + panel) starts on a fresh mint.
        @executor.refresh_auth!
        run!(["git", "add", "-A"], chdir: @workdir)
        @learn.extract_capture(@workdir) if capture
        workflows_patch = extract_workflows_patch(@workdir)
        rebase.continue! if rebase&.in_progress?
        sha = commit_and_push(segment, rebased: !rebase.nil?)
        record_fork_point(rebase) if rebase
        capture_notes = landed_capture_notes(capture, output)
        reply_to_threads(threads, parsed, sha)
        @result_writer.write(
          @context,
          [[segment, iteration_result(parsed, threads, sha, capture_notes, workflows_patch, rebase: rebase)]],
        )
      end

      # A PR GitHub reports as not mergeable (`mergeable: false`; `null` is
      # "still computing" and reads as mergeable — the next iteration sees
      # the verdict) is rebased onto its base before the agent runs
      # (ai-flow#148): the policy is here, the git is Rebase's. A branch of
      # several iteration commits is squashed to one first, so the rebase
      # stops at most once. Both start from the fork point the PR's marker
      # records when it does (a stacked branch: the dependency head it was
      # cut from, ai-flow#242), else from the merge-base. Stopped on
      # conflicts, the markers stay in the working tree for the agent;
      # Build continues the rebase after the pass. Resolution never takes
      # the shape of a merge of the base into the branch (the org's
      # rebase-onto-base rule).
      #
      # @return [Rebase, nil] nil when the PR needs no rebase
      # @raise [Rebase::FailedError] a rebase that stopped for any reason but conflicts
      sig { returns(T.nilable(Rebase)) }
      def rebase_onto_base
        pull = @github.api("repos/#{@context.owner_repo}/pulls/#{@context.number}")
        return nil unless pull["mergeable"] == false

        base = pull.dig("base", "ref") || @github.default_branch(@context.owner_repo)
        marker = Marker.parse(pull["body"].to_s)
        Rebase.onto(
          base, executor: @executor, workdir: @workdir, identity: CommitIdentity.git_flags(@github),
          upstream: marker&.upstream,
        )
      end

      # Once a rebase is pushed, the branch's own commits sit on the base
      # head it was moved onto: a marker recording a fork point is rewritten
      # with it, so the next rebase forks from there (ai-flow#242) — the
      # dependency's commits the branch used to hold are the base's now. A
      # marker recording none, or no marker, is left alone: the merge-base
      # is that branch's fork point. Re-read now, not kept from the
      # pre-rebase read: the body may have moved under a long pass.
      #
      # @param rebase [Rebase] the rebase this run pushed
      # @return [void]
      sig { params(rebase: Rebase).void }
      def record_fork_point(rebase)
        path = "repos/#{@context.owner_repo}/pulls/#{@context.number}"
        body = @github.api(path)["body"].to_s
        marker = Marker.parse(body)
        return unless marker&.upstream

        @github.api(path, method: "PATCH", payload: { body: marker.with_upstream(rebase.base_head).write_into(body) })
      end

      # The panel's clause for a rebase this run made: the squash that
      # preceded it when the branch held several commits, the base, the
      # conflicts the agent resolved.
      #
      # @param rebase [Rebase]
      # @return [String]
      sig { params(rebase: Rebase).returns(String) }
      def rebase_note(rebase)
        # A squash folds two commits at least, so the count is never singular.
        squash = rebase.squashed.zero? ? "" : "squashed #{rebase.squashed} iteration commits, "
        conflicts = rebase.conflicts
        return "#{squash}rebased onto `#{rebase.base}`" if conflicts.empty?

        "#{squash}rebased onto `#{rebase.base}` — #{conflicts.size} conflict#{"s" unless conflicts.size == 1} resolved " \
          "(#{conflicts.join(", ")})"
      end

      # The recorded fork point the rebase could not use, as a panel block:
      # the branch was rewritten outside /build, or the commit is gone. The
      # rebase went ahead from the merge-base — the pre-ai-flow#242
      # behavior, which replays a rewritten dependency on a stacked
      # branch — and the marker now records the base head, so this is said
      # once.
      #
      # @param rebase [Rebase]
      # @return [Array<String>] zero or one blocks
      sig { params(rebase: Rebase).returns(T::Array[String]) }
      def rebase_warnings(rebase)
        upstream = rebase.unreachable_upstream
        return [] unless upstream

        ["⚠️ The PR's recorded fork point `#{upstream[0, 7]}` is not in the branch's history (the branch was " \
         "rewritten outside /build, or the commit is gone), so the rebase forked from the merge-base with " \
         "`#{rebase.base}` instead — a stacked branch whose dependency rewrote itself may have replayed its " \
         "commits. The PR now records `#{rebase.base_head[0, 7]}`, the base head it sits on."]
      end

      # @return [String] the PR head branch, checked out in the job checkout
      sig { returns(String) }
      def checkout_head_branch
        branch =
          case (context = @context)
          when Context::ReviewComment, Context::ReviewSummary then context.pr_head_ref
          when Context::IssueComment
            # A PR conversation comment arrives as issue_comment: the payload
            # carries no head ref, so ask the API which branch the PR is on.
            @github.api("repos/#{context.owner_repo}/pulls/#{context.number}").fetch("head").fetch("ref")
          else T.absurd(context)
          end
        run!(["git", "fetch", "origin", branch], chdir: @workdir)
        run!(["git", "checkout", branch], chdir: @workdir)
        branch
      end

      # Unresolved review threads as feedback: threads a command started are
      # dropped or rewritten (feedback_thread), and each surviving thread
      # carries only its write-authorized comments (plans#24) — the pass runs
      # with force, so third-party thread content is an injection surface.
      #
      # @return [Array<AiFlow::GitHub::ReviewThread>]
      sig { returns(T::Array[GitHub::ReviewThread]) }
      def sweepable_threads
        @github.unresolved_review_threads(@context.owner_repo, @context.number)
               .filter_map { |thread| feedback_thread(thread) }
               .filter_map { |thread| trusted_thread(thread) }
      end

      # A thread a command started is a handled conversation only on
      # evidence: the bot's reply is the thread's last word (a threaded /ask
      # and its answer; a /build-led thread this sweep already replied to).
      # Otherwise it is outstanding (ai-flow#75: a dropped or refused
      # command would stay invisible forever) — and a human writing after
      # the bot reopens it, as any plain thread stays open until resolved.
      # An outstanding command comment is swept as the feedback it carries:
      # its quote and instruction stand in for the first comment's text —
      # the command line and any appended panel (the /build refusal, which
      # promised exactly this pickup) are not feedback. A bare command
      # leaves only the thread's replies.
      #
      # @param thread [AiFlow::GitHub::ReviewThread]
      # @return [AiFlow::GitHub::ReviewThread, nil] nil when the thread is a
      #   handled conversation or nothing sweepable remains
      sig { params(thread: GitHub::ReviewThread).returns(T.nilable(GitHub::ReviewThread)) }
      def feedback_thread(thread)
        first = thread.comments.first
        return thread unless first

        segments = CommentParser.new(prefix: @prefix).parse(first.body)
        return thread if segments.empty?
        return nil if thread.comments.last&.author == CommitIdentity.bot_login

        feedback = segments.map { |segment| [segment.quote, segment.instruction].compact.join("\n\n") }.join("\n\n").strip
        replies = thread.comments.drop(1)
        comments = feedback.empty? ? replies : [first.with_body(feedback), *replies]
        return nil if comments.empty?

        GitHub::ReviewThread.new(
          path: thread.path,
          diff_hunk: thread.diff_hunk,
          first_comment_id: thread.first_comment_id,
          comments: comments,
        )
      rescue CommentParser::ParseError
        nil
      end

      # The thread reduced to its trusted comments; nil when none remain (a
      # fully third-party thread is never swept — and never replied to,
      # which is the right non-engagement for drive-by content).
      #
      # @param thread [AiFlow::GitHub::ReviewThread]
      # @return [AiFlow::GitHub::ReviewThread, nil]
      sig { params(thread: GitHub::ReviewThread).returns(T.nilable(GitHub::ReviewThread)) }
      def trusted_thread(thread)
        kept = thread.comments.select { |comment| @provenance.trusted?(comment.author) }
        return nil if kept.empty?

        GitHub::ReviewThread.new(
          path: thread.path,
          diff_hunk: thread.diff_hunk,
          first_comment_id: thread.first_comment_id,
          comments: kept,
        )
      end

      # Conversation comments have no resolved state, so "unaddressed" is a
      # heuristic: comments newer than the last ai-flow commit on the branch
      # (all of them when the bot never committed), excluding the command
      # comment itself, the bot's own comments, and earlier command comments
      # (their own runs already handled them). Only write-authorized authors
      # pass (plans#24): a trusted user includes third-party feedback by
      # quoting it in their own comment.
      #
      # @return [Array<AiFlow::GitHub::Comment>]
      sig { params(since: T.nilable(Time)).returns(T::Array[GitHub::Comment]) }
      def fresh_conversation_comments(since: last_bot_commit_time)
        @github.issue_comments(@context.owner_repo, @context.number)
               .reject { |comment| comment.id == @context.comment_id }
               .reject { |comment| comment.author == CommitIdentity.bot_login }
               .reject { |comment| since && comment.created_at <= since }
               .reject { |comment| command_comment?(comment.body) }
               .select { |comment| @provenance.trusted?(comment.author) }
               .map { |comment| comment.with_body(strip_details(comment.body)) }
      end

      # @return [Time, nil] committer time of the bot's last commit on the
      #   checked-out branch, nil when the bot never committed
      sig { returns(T.nilable(Time)) }
      def last_bot_commit_time
        out, _err, ok = @executor.capture(
          "git", "log", "-1", "--format=%cI", "--author=#{CommitIdentity.bot_login}", chdir: @workdir,
        )
        time = out.strip
        ok && !time.empty? ? Time.parse(time) : nil
      end

      # @return [Boolean] whether the body parses to at least one command
      sig { params(body: String).returns(T::Boolean) }
      def command_comment?(body)
        CommentParser.new(prefix: @prefix).parse(body).any?
      rescue CommentParser::ParseError
        true
      end

      # Collapsed <details> blocks carry appended word/source diffs — noise
      # describing stale states, not feedback.
      #
      # @return [String]
      sig { params(text: String).returns(String) }
      def strip_details(text)
        text.gsub(%r{<details>.*?</details>}m, "(collapsed diff omitted)")
      end

      # @return [String] the PR-iteration pass's prompt
      sig do
        params(
          segment: CommentParser::Segment,
          branch: String,
          threads: T::Array[GitHub::ReviewThread],
          comments: T::Array[GitHub::Comment],
          capture: T::Boolean,
          rebase: T.nilable(Rebase),
        ).returns(String)
      end
      def iteration_prompt(segment, branch, threads, comments, capture: false, rebase: nil)
        summary_index = threads.size + 1
        <<~PROMPT
          You are ai-flow, iterating on pull request #{@context.owner_repo}##{@context.number} in this checkout (branch `#{branch}`).

          INSTRUCTION: #{segment.instruction.empty? ? "(none — address the outstanding feedback below)" : segment.instruction}
          #{segment.quote ? "Quoted context:\n#{segment.quote}\n" : ""}
          #{rebase_section(rebase)}OUTSTANDING FEEDBACK:
          #{feedback_descriptions(threads, comments)}

          #{org_invariants_section}Rules:
          - #{Provenance::FENCE_RULE}
          - The instruction, when present, is the priority; the feedback items are scope and context.
          - Address each review thread on its merits — a thread may need a code change, or just an explanation of why none is needed.
          - `gh` is available: inspect failing checks with `gh pr checks #{@context.number}` and `gh run view` when CI is part of the feedback.
          - #{DONE_RULE}
          - Do not create commits, branches, or PRs — the surrounding tooling owns git. Work only inside this checkout.
          - In any text destined for GitHub, reference files as GitHub URLs (https://github.com/<owner>/<repo>/blob/HEAD/<path>), never as local filesystem paths.
          #{capture_section(capture)}
          OUTPUT FORMAT — follow exactly, no other text before or after:
          <<<AI-FLOW:SEGMENT 1>>>
          (one line: what you did about THREAD 1, or why no change was needed)
          (…one block per THREAD, in order)
          <<<AI-FLOW:SEGMENT #{summary_index}>>>
          (a short summary of the whole iteration)
        PROMPT
      end

      # The stopped rebase as the agent must see it: which files carry
      # markers, and that the tooling owns the rebase itself.
      #
      # @param rebase [Rebase, nil]
      # @return [String] the block, blank-line terminated; empty when no
      #   rebase is waiting on the agent
      sig { params(rebase: T.nilable(Rebase)).returns(String) }
      def rebase_section(rebase)
        return "" unless rebase&.in_progress?

        <<~SECTION
          REBASE IN PROGRESS: this branch is being rebased onto `#{rebase.base}` and stopped on conflicts. These files carry conflict markers:
          #{rebase.conflicts.map { |path| "- #{path}" }.join("\n")}
          Resolve each by hand in the working tree, keeping both sides' intent; never merge `#{rebase.base}` into this branch, and do not run `git rebase --continue`, `--abort` or `--skip` — the surrounding tooling continues the rebase once you are done.

        SECTION
      end

      # @return [String] the learning-capture rubric block (blank line
      #   padded), empty when capture is off for this pass
      sig { params(capture: T::Boolean).returns(String) }
      def capture_section(capture)
        capture ? "\n#{@learn.capture_prompt_section}\n" : ""
      end

      # Learn's nilable land_capture contract flattens to a panel-block
      # contribution at this single boundary — capture off and "nothing
      # landed" both contribute no blocks. The rubric's FIX lines ride
      # along (ai-flow#103): the capture prompt asks for them, so the
      # capture surface relays them — in the run log alone they go unread.
      #
      # @param capture [Boolean] whether capture ran for this pass
      # @param output [String] the pass's agent output (may carry a PROMOTE
      #   declaration — see Learn's org routing — and FIX lines)
      # @return [Array<String>] the landed-capture block, if any, then one
      #   block per declared root-cause fix
      sig { params(capture: T::Boolean, output: String).returns(T::Array[String]) }
      def landed_capture_notes(capture, output)
        return [] unless capture

        note = @learn.land_capture(result: output)
        (note ? [note] : []) + @learn.fix_notes(output)
      end

      # @return [String] numbered THREAD blocks, then the fresh conversation
      sig do
        params(
          threads: T::Array[GitHub::ReviewThread],
          comments: T::Array[GitHub::Comment],
        ).returns(String)
      end
      def feedback_descriptions(threads, comments)
        thread_blocks = threads.each_with_index.map do |thread, index|
          conversation = thread.comments.map { |comment| "@#{comment.author}: #{comment.body}" }.join("\n")
          "<<<THREAD #{index + 1}>>> (#{thread.path})\n#{thread.diff_hunk}\n#{conversation}"
        end
        comment_blocks = comments.map do |comment|
          "Conversation comment from @#{comment.author}:\n#{comment.body}"
        end
        blocks = thread_blocks + comment_blocks
        blocks.empty? ? "(none — the instruction is the whole scope)" : blocks.join("\n\n")
      end

      # Every swept thread gets its disposition (a generic note when the
      # agent skipped its block) — never resolved by the bot, and a failed
      # reply never fails the iteration.
      #
      # @return [void]
      sig do
        params(
          threads: T::Array[GitHub::ReviewThread],
          parsed: AgentOutput::Parsed,
          sha: T.nilable(String),
        ).void
      end
      def reply_to_threads(threads, parsed, sha)
        threads.each_with_index do |thread, index|
          anchor = thread.first_comment_id
          next unless anchor

          disposition = parsed.segments[index + 1] || "Considered in this iteration."
          body = [disposition, sha && "Addressed in #{commit_link(sha)}."].compact.join("\n\n")
          begin
            @github.reply_to_review_comment(@context.owner_repo, @context.number, anchor, body)
          rescue GitHub::Error => e
            warn "ai-flow: reply to review thread (comment #{anchor}) failed: #{e.message}"
          end
        end
      end

      # @return [String]
      sig do
        params(
          parsed: AgentOutput::Parsed,
          threads: T::Array[GitHub::ReviewThread],
          sha: T.nilable(String),
          capture_notes: T::Array[String],
          workflows_patch: T.nilable(String),
          rebase: T.nilable(Rebase),
        ).returns(String)
      end
      def iteration_result(parsed, threads, sha, capture_notes, workflows_patch, rebase: nil)
        # The agent may not have emitted its summary segment — then the
        # panel simply carries no summary block.
        summary = parsed.segments[threads.size + 1]
        headline =
          if sha && rebase
            "✅ **/build** — #{rebase_note(rebase)}; head is #{commit_link(sha)}."
          elsif sha
            "✅ **/build** — committed #{commit_link(sha)}."
          else
            "⚠️ **/build** — the agent made no changes."
          end
        # This mode always iterates an existing PR, so a patch always gets
        # the apply-command form.
        patch_notes = workflows_patch ? [workflows_apply_note(pull_request_url, workflows_patch)] : []
        warnings = rebase ? rebase_warnings(rebase) : []
        ([headline] + (summary ? [summary] : []) + warnings + capture_notes + patch_notes).join("\n\n")
      end

      # @return [String] the PR under iteration — this mode only runs on PR
      #   comments, so the context number is the PR number
      sig { returns(String) }
      def pull_request_url
        "https://github.com/#{@context.owner_repo}/pull/#{@context.number}"
      end

      # ---- Workflow-file exclusion (both modes) ----

      # Capture the staged #{WORKFLOWS_DIR} diff, then unstage and revert
      # those files so the commit never carries them. Ordered checkout-last:
      # the diff must be read before the working tree is restored.
      #
      # @return [String, nil] the excluded patch, nil when the agent never
      #   touched workflow files
      sig { params(dir: String).returns(T.nilable(String)) }
      def extract_workflows_patch(dir)
        patch, = @executor.capture(
          "git", "diff", "--cached", "--", WORKFLOWS_DIR, chdir: dir,
        )
        return nil if patch.strip.empty?

        # Always in the run log too — the --split orchestrator's checklist
        # panel doesn't carry per-build notes, so the log is the guaranteed
        # surface.
        $stdout.puts "::group::ai-flow: excluded workflow changes (App has no workflows permission)"
        $stdout.puts patch
        $stdout.puts "::endgroup::"
        run!(["git", "reset", "-q", "HEAD", "--", WORKFLOWS_DIR], chdir: dir)
        # Working-tree restore is hygiene (the commit reads the index only)
        # and best-effort: checkout errors when the agent only *added*
        # workflow files (no tracked paths match), which clean covers.
        @executor.capture("git", "checkout", "-q", "--", WORKFLOWS_DIR, chdir: dir)
        @executor.capture("git", "clean", "-fdq", "--", WORKFLOWS_DIR, chdir: dir)
        patch
      end

      # The excluded patch renders against the sealed outcome: an opened PR
      # gets the apply-command form onto its branch, no PR leaves only the
      # bare diff. No patch contributes no blocks.
      #
      # @param outcome [Outcome]
      # @return [Array<String>] zero or one suggested-patch panel blocks
      sig { params(outcome: Outcome).returns(T::Array[String]) }
      def workflows_notes(outcome)
        patch = outcome.workflows_patch
        return [] unless patch

        case outcome
        when Outcome::PrOpened then [workflows_apply_note(outcome.urls.fetch(0), patch)]
        # Busy, AlreadyOpen and Held carry no patch (nothing ran), so they
        # never reach here; listed for exhaustiveness, not behavior.
        when Outcome::NothingToBuild, Outcome::Busy, Outcome::AlreadyOpen, Outcome::Held then [workflows_diff_note(patch)]
        else T.absurd(outcome)
        end
      end

      # @param outcome [Outcome::Held]
      # @return [String] the result headline for an issue a human holds
      sig { params(outcome: Outcome::Held).returns(String) }
      def held_headline(outcome)
        holders = outcome.assignees.map { |login| "@#{login}" }.join(", ")
        "✋ **/build** — #{holders} holds this issue: a human's step, not the agent's. Nothing ran — " \
          "close it when done, or unassign it to let the agent build it."
      end

      # @param outcome [Outcome::Busy]
      # @return [String] the result headline for a held workspace
      sig { params(outcome: Outcome::Busy).returns(String) }
      def busy_headline(outcome)
        "⏳ **/build** — the persistent workspace for #{@context.owner_repo} is held by another run, so this one " \
          "did not start (#{outcome.reason}); re-run `/build` when it is free."
      end

      # @param outcome [Outcome::AlreadyOpen]
      # @return [String]
      sig { params(outcome: Outcome::AlreadyOpen).returns(String) }
      def already_open_headline(outcome)
        "⏹ **/build** — #{outcome.pull_request.html_url} is open for this issue — " \
          "comment on the PR to iterate it, or close it to rebuild."
      end

      # The branch is about to be force-pushed: a PR opened on it since the
      # pre-flight (another run, a human) would have its content replaced.
      #
      # @param repo [String]
      # @param branch [String]
      # @raise [GitHub::Error] when a PR is open on the branch
      sig { params(repo: String, branch: String).void }
      def refuse_open_pull_request!(repo, branch)
        pr = @github.open_pull_request_for_head(repo, branch)
        return if pr.nil?

        raise GitHub::Error, "not pushing: #{pr.html_url} is open on #{branch} and would be overwritten — " \
          "comment on the PR to iterate it, or close it to rebuild"
      end

      # A copy-paste command that lands the patch on the PR branch under the
      # human's own credentials — the workflows restriction is on who pushes,
      # not whose PR it is. The patch travels base64-encoded: a unified diff
      # is whitespace-exact (a blank line in the file is a context line of
      # one space), and the note is a blockquoted comment that GitHub's
      # renderer and a copy-paste both trim, which left `git apply` with a
      # corrupt patch whenever a hunk touched a blank line (ai-flow#179).
      # The readable diff sits beside it for review. --index stages new
      # files too, which `commit -a` would miss.
      #
      # @return [String]
      sig { params(pr_url: String, patch: String).returns(String) }
      def workflows_apply_note(pr_url, patch)
        <<~NOTE.strip
          #{workflows_intro} Paste this in your clone to apply them onto the PR under your own credentials:

          <details><summary>apply the workflow patch (one paste)</summary>

          ```bash
          gh pr checkout #{pr_url} && base64 -d <<'B64' | git apply --index && git commit -m "Apply ai-flow's proposed workflow changes" && git push
          #{[patch].pack("m").strip}
          B64
          ```

          </details>

          <details><summary>the patch</summary>

          ```diff
          #{patch.strip}
          ```

          </details>
        NOTE
      end

      # No PR to apply onto — the bare diff is all there is to offer.
      #
      # @return [String]
      sig { params(patch: String).returns(String) }
      def workflows_diff_note(patch)
        <<~NOTE.strip
          #{workflows_intro} Apply them yourself if wanted:

          <details><summary>suggested workflow patch</summary>

          ```diff
          #{patch.strip}
          ```

          </details>
        NOTE
      end

      # @return [String]
      sig { returns(String) }
      def workflows_intro
        "⚠️ The agent proposed changes under `#{WORKFLOWS_DIR}/` — the ai-flow App has no `workflows` " \
          "permission (by design; see d3mlabs/ai-flow docs/attribution.md), so they were left out of the commit."
      end

      # @return [String]
      sig { params(sha: String).returns(String) }
      def commit_link(sha)
        "[`#{sha[0, 7]}`](https://github.com/#{@context.owner_repo}/commit/#{sha})"
      end

      # @return [String] the invariants block ready to splice into a prompt
      #   (trailing blank line included), empty on unconfigured machines
      sig { returns(String) }
      def org_invariants_section
        block = @org_invariants.prompt_block
        block ? "#{block}\n\n" : ""
      end

      # Commit the staged changes and push — the caller has already staged
      # the tree and swept the capture and workflow files out of the index.
      #
      # A rebased head is pushed `--force-with-lease` whether or not the
      # pass added a commit (the rebase alone moved it); the lease is the
      # `origin/<branch>` the checkout fetched, so a push that landed on
      # the PR meanwhile is refused, never overwritten.
      #
      # @param segment [CommentParser::Segment]
      # @param rebased [Boolean] whether the head was rebased this run
      # @return [String, nil] the pushed head sha, nil when nothing changed
      sig { params(segment: CommentParser::Segment, rebased: T::Boolean).returns(T.nilable(String)) }
      def commit_and_push(segment, rebased: false)
        status, = @executor.capture("git", "diff", "--cached", "--name-only", chdir: @workdir)
        staged = !status.strip.empty?
        return nil unless staged || rebased

        if staged
          # The trailing to_s narrows the slice's T.nilable(String): a slice
          # starting at 0 never returns nil.
          headline = segment.instruction.lines.first.to_s.strip[0, 60].to_s
          headline = "iterate on PR feedback" if headline.empty?
          message = CommitIdentity.message_with_requester("ai-flow /build: #{headline}", @context)
          run!(["git", *CommitIdentity.git_flags(@github), "commit", "-m", message], chdir: @workdir)
        end
        run!(rebased ? ["git", "push", "--force-with-lease"] : ["git", "push"], chdir: @workdir)
        sha, = @executor.capture("git", "rev-parse", "HEAD", chdir: @workdir)
        sha.strip
      end

      # ---- Issue (plan) mode ----

      # Org-wide issues that target code declare it (Target repos: line);
      # otherwise the code repo is the issue's own repo. Every declared
      # entry is honored (plans#30): each gets a checkout, and each the
      # pass actually changed gets a PR. The first entry is the primary —
      # working directory, learning capture, the Closes back-reference.
      #
      # @return [Array<String>] "owner/repo" names, deduped, primary first
      sig { params(issue: GitHub::Issue, issue_repo: String).returns(T::Array[String]) }
      def target_repos_for(issue, issue_repo)
        target_line = issue.body[/^Target repos?:\s*(.+)$/, 1]
        return [issue_repo] unless target_line

        targets = target_line.split(",").map(&:strip).reject(&:empty?).uniq
        targets.empty? ? [issue_repo] : targets
      end

      # @return [String] ai/<n>-<slug>
      sig { params(issue: GitHub::Issue).returns(String) }
      def branch_name(issue)
        slug = issue.title.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-|-\z/, "")[0, 40].to_s.sub(/-\z/, "")
        "ai/#{issue.number}-#{slug.empty? ? "build" : slug}"
      end

      # Isolated checkouts per build — one per declared target, side by side
      # under a single temp parent (an enumerable layout, the substrate
      # plans#31's discovery detection will walk) — so concurrent agents
      # never share a workspace. The command's own repo branches off the job
      # checkout (warm); every other target (org-wide plans, multi-target
      # lists) clones via gh. Repos with `workspace: persistent` in their
      # ai-flow.yml instead reuse one durable flock-guarded checkout for the
      # primary target (PersistentWorkspace), keeping ignored build state
      # warm across runs. Under the container strategy that opt-in is
      # implied — the agent's checkout is the one tree dev keeps a
      # container for, at its stable path (plans#61 D3) — and the own repo
      # is the only target that has one.
      #
      # @yieldparam checkouts [Hash{String => String}] "owner/repo" =>
      #   checkout path, in declared order (primary first)
      # @return [Object] the block's value
      # @raise [UncontainedTargetError] under the container strategy, when
      #   a target is not the job's own repo
      sig do
        type_parameters(:Result)
          .params(
            code_repos: T::Array[String],
            blk: T.proc.params(checkouts: T::Hash[String, String]).returns(T.type_parameter(:Result)),
          ).returns(T.type_parameter(:Result))
      end
      def in_workspaces(code_repos, &blk)
        primary = T.must(code_repos.first)
        if @executor.isolation&.containerized_checkout?
          foreign = code_repos - [@context.owner_repo]
          unless foreign.empty?
            raise UncontainedTargetError,
              "this slot spawns the agent inside #{@context.owner_repo}'s container, which holds no checkout " \
              "of #{foreign.join(", ")} — a /build here can target only #{@context.owner_repo}; build the " \
              "other repos' changes from an issue on their own repo"
          end
          in_persistent_workspace(primary, code_repos, &blk)
        # Persistent mode applies only when the primary target is the job's
        # own repo: the opt-in is read from the job checkout (the workspace
        # doesn't exist yet), and only the own-repo path has a local git
        # dir for the durable worktree to attach to.
        elsif primary == @context.owner_repo && RepoConfig.load(@workdir).persistent_workspace?
          in_persistent_workspace(primary, code_repos, &blk)
        else
          in_disposable_workspaces(code_repos, &blk)
        end
      end

      # The default workspace shape: everything in one disposable tmpdir,
      # gone when the run ends.
      #
      # @yieldparam checkouts [Hash{String => String}]
      # @return [Object] the block's value
      sig do
        type_parameters(:Result)
          .params(
            code_repos: T::Array[String],
            blk: T.proc.params(checkouts: T::Hash[String, String]).returns(T.type_parameter(:Result)),
          ).returns(T.type_parameter(:Result))
      end
      def in_disposable_workspaces(code_repos, &blk)
        # Not mktmpdir's block form: its implicit removal runs as the
        # dispatcher alone and raises on anything the agent left
        # undeletable, failing a build that already landed (#154). The
        # executor's release knows both identities and never raises.
        dir = Dir.mktmpdir("ai-flow-build-", @executor.workspace_base)
        begin
          # Shared while still empty: everything populated inside inherits
          # the agent-shared group via setgid (plans#26; no-op unisolated).
          # The base comes from the executor too — the agent user must be
          # able to traverse to the leaf (nil = mktmpdir default).
          @executor.share_workspace(dir)
          checkouts = T.let({}, T::Hash[String, String])
          worktrees = T.let([], T::Array[String])
          begin
            code_repos.each do |repo|
              checkout = File.join(dir, repo.tr("/", "-"))
              if repo == @context.owner_repo
                default = @github.default_branch(repo)
                run!(["git", "fetch", "origin", default], chdir: @workdir)
                # Long-lived runner checkouts accumulate stale worktree
                # metadata (crashed jobs, tmpdirs GC'd from under git); prune
                # or the add eventually fails.
                run!(["git", "worktree", "prune"], chdir: @workdir)
                run!(["git", "worktree", "add", "--detach", checkout, "origin/#{default}"], chdir: @workdir)
                worktrees << checkout
              else
                run!(["gh", "repo", "clone", repo, checkout], chdir: dir)
              end
              checkouts[repo] = checkout
            end
            yield checkouts
          ensure
            worktrees.each do |worktree|
              @executor.capture("git", "worktree", "remove", "--force", worktree, chdir: @workdir)
            end
          end
        ensure
          @executor.release_workspace(dir)
        end
      end

      # The opt-in shape (workspace: persistent): the primary repo reuses
      # one durable flock-guarded checkout (PersistentWorkspace — warm
      # ignored build state survives across runs; no ensure-removal, the
      # persistence is the point), while secondary targets keep disposable
      # tmpdir clones.
      #
      # @yieldparam checkouts [Hash{String => String}]
      # @return [Object] the block's value
      sig do
        type_parameters(:Result)
          .params(
            primary: String,
            code_repos: T::Array[String],
            blk: T.proc.params(checkouts: T::Hash[String, String]).returns(T.type_parameter(:Result)),
          ).returns(T.type_parameter(:Result))
      end
      def in_persistent_workspace(primary, code_repos, &blk)
        workspace = PersistentWorkspace.new(repo: primary, job_checkout: @workdir, executor: @executor)
        workspace.acquire(base_ref: @github.default_branch(primary)) do |workspace_path|
          checkouts = T.let({ primary => workspace_path }, T::Hash[String, String])
          secondaries = code_repos - [primary]
          next yield checkouts if secondaries.empty?

          dir = Dir.mktmpdir("ai-flow-build-", @executor.workspace_base)
          begin
            @executor.share_workspace(dir)
            secondaries.each do |repo|
              checkout = File.join(dir, repo.tr("/", "-"))
              run!(["gh", "repo", "clone", repo, checkout], chdir: dir)
              checkouts[repo] = checkout
            end
            yield checkouts
          ensure
            @executor.release_workspace(dir)
          end
        end
      end

      # @param worktree [String]
      # @param branch [String]
      # @return [void]
      sig { params(worktree: String, branch: String).void }
      def create_branch(worktree, branch)
        run!(["git", "checkout", "-B", branch], chdir: worktree)
      end

      # The branch the new PR opens against: the last dependency's head
      # while that PR is open, its base once it merged — re-read now, the
      # build may have outlasted the dependency (ai-flow#158). No
      # dependency in this repo means the default branch.
      #
      # @param repo [String]
      # @param base_prs [Array<GitHub::PullRequest>] dependency PRs in this
      #   repo, dependency order
      # @return [String, nil] nil for the default branch
      sig { params(repo: String, base_prs: T::Array[GitHub::PullRequest]).returns(T.nilable(String)) }
      def base_branch_for(repo, base_prs)
        last = base_prs.last
        return nil unless last

        @github.pull_request(repo, last.number).current_ref
      end

      # Move a checkout onto its stacked base before the issue branch is
      # cut: detach on the first dependency head, then merge the rest
      # (fan-in — several dependency PRs in one repo — hands the pass the
      # combined state). No base PRs means today's default-branch start. A
      # failed fetch is a hard error: building against the wrong base must
      # never happen silently.
      #
      # @param checkout [String]
      # @param base_prs [Array<GitHub::PullRequest>] dependency PRs in this
      #   checkout's repo, dependency order
      # @return [String, nil] the commit the checkout was moved onto when it
      #   stacked on open dependency heads — the branch's upstream, for the
      #   PR marker (ai-flow#242); nil when it starts from a branch of the
      #   repo, whose merge-base is the fork point
      sig { params(checkout: String, base_prs: T::Array[GitHub::PullRequest]).returns(T.nilable(String)) }
      def stack_on_bases(checkout, base_prs)
        return nil if base_prs.empty?

        # A merged dependency is already on its base branch; its head is
        # gone. Stack on the open ones; with none left, start from the
        # branch the last dependency merged into (ai-flow#158).
        open_bases, merged_bases = base_prs.partition { |pr| !pr.merged? }
        merged_bases.each do |pr|
          $stderr.puts "ai-flow: --base #{pr.html_url} has merged into #{pr.base_ref} — building on that, not its branch"
        end
        heads = open_bases.map(&:head_ref)
        if heads.empty?
          start = T.must(merged_bases.last).base_ref
          run!(["git", "fetch", "origin", start], chdir: checkout)
          run!(["git", "checkout", "--detach", "origin/#{start}"], chdir: checkout)
          return nil
        end
        run!(["git", "fetch", "origin", *heads], chdir: checkout)
        run!(["git", "checkout", "--detach", "origin/#{heads.fetch(0)}"], chdir: checkout)
        heads.drop(1).each do |head|
          # A merge commit needs an author, same identity as every commit
          # the bot creates.
          run!(["git", *CommitIdentity.git_flags(@github), "merge", "--no-edit", "origin/#{head}"], chdir: checkout)
        end
        sha, = @executor.capture("git", "rev-parse", "HEAD", chdir: checkout)
        sha.strip
      end

      # @return [String] the issue-mode pass's prompt
      sig do
        params(
          issue: GitHub::Issue,
          extra_instruction: String,
          capture: T::Boolean,
          checkouts: T::Hash[String, String],
        ).returns(String)
      end
      def build_prompt(issue, extra_instruction, capture:, checkouts:)
        confinement = checkouts.size > 1 ? "these checkouts" : "this checkout"
        <<~PROMPT
          You are ai-flow, implementing a plan in this repository checkout.

          ISSUE #{issue.repo}##{issue.number}: #{issue.title}
          <<<BODY>>>
          #{PlanBody.from_issue_body(issue.body)}
          <<<END BODY>>>

          #{workspaces_section(checkouts)}#{parent_context(issue)}
          #{extra_instruction.empty? ? "" : "Additional instruction: #{extra_instruction}"}

          #{org_invariants_section}#{Provenance::FENCE_RULE}

          Implement the issue completely: code, tests, and any documentation it calls for. Follow the repository's conventions. #{DONE_RULE} Do not create commits, branches, or PRs — the surrounding tooling owns git. Work only inside #{confinement}. In any text destined for GitHub, reference files as GitHub URLs (https://github.com/<owner>/<repo>/blob/HEAD/<path>), never as local filesystem paths.
          #{capture_section(capture)}
        PROMPT
      end

      # Multi-target plans get an explicit map of the sibling checkouts: the
      # agent CLI only auto-loads the working directory's rules, so sibling
      # learnings indexes must be pointed at by prompt or they'd be silently
      # skipped (plans#30).
      #
      # @param checkouts [Hash{String => String}] repo => checkout path
      # @return [String] empty for single-target builds
      sig { params(checkouts: T::Hash[String, String]).returns(String) }
      def workspaces_section(checkouts)
        return "" if checkouts.size <= 1

        _primary_repo, primary = T.must(checkouts.first)
        listing = checkouts.map do |repo, checkout|
          location = checkout == primary ? "your working directory" : "../#{File.basename(checkout)}"
          "- #{repo} — #{location}"
        end
        <<~SECTION
          WORKSPACES — this plan spans multiple repositories, each checked out side by side:
          #{listing.join("\n")}
          Apply each repository's changes in its own checkout. Before working in a sibling checkout, read its .cursor/rules/learnings-index.mdc (when present) and consult the skills it points to, exactly as you would for your working directory's own rules. Leave targets that need no changes untouched.

        SECTION
      end

      # Build-time learning capture runs for same-repo builds unless the repo
      # switched it off (learn.on_build in .github/ai-flow.yml, default on).
      # Cross-repo builds (org-wide plans) skip it: the capture's branches and
      # panel are keyed to the command's own repo, not the code repo.
      #
      # @return [Boolean]
      sig { params(code_repo: String, config_dir: String).returns(T::Boolean) }
      def capture_learnings?(code_repo, config_dir)
        code_repo == @context.owner_repo && RepoConfig.load(config_dir).learn_on_build?
      end

      # @return [Learn::CaptureSource] the built issue as a capture source —
      #   keyed on the issue (not the comment surface) so --split sub-builds
      #   each get their own learning draft
      sig { params(issue: GitHub::Issue, issue_repo: String).returns(Learn::CaptureSource) }
      def issue_capture_source(issue, issue_repo)
        Learn::CaptureSource.new(
          branch: "ai/learn-issue-#{issue.number}",
          ref: "#{issue_repo}##{issue.number}",
          url: issue.html_url,
        )
      end

      # @return [Learn::CaptureSource] the iterated PR as a capture source —
      #   the same branch a bare /learn sweep uses on this PR, so either
      #   pass refines the other's draft (the linked-update rule)
      sig { returns(Learn::CaptureSource) }
      def pr_capture_source
        Learn::CaptureSource.new(
          branch: "ai/learn-pr-#{@context.number}",
          ref: "#{@context.owner_repo}##{@context.number}",
          url: pull_request_url,
        )
      end

      # Sub-issues are thin tracking shards — the parent plan is the spec.
      # The native parent relationship (never prose) locates it, and the
      # sibling titles bound this subtask's scope so wave-built sub-issues
      # don't overlap. The parent body is auto-ingested (no human pointed the
      # command at it), so it only splices when its author is write-authorized
      # (plans#24); sibling titles ride the write-gated sub-issue attachment.
      #
      # @return [String] empty for parentless issues
      sig { params(issue: GitHub::Issue).returns(String) }
      def parent_context(issue)
        issue_repo = issue.repo
        parent = @github.parent_issue(issue_repo, issue.number)
        return "" unless parent

        # GraphQL always reports the parent's repository (nameWithOwner); the
        # issue's own repo is a defensive fallback, never expected to apply.
        parent_repo = parent.repo
        siblings = @github.sub_issues(parent_repo, parent.number)
                          .reject { |sub| sub.number == issue.number && sub.repo == issue_repo }
        sibling_list = siblings.map { |sub| "- #{sub.title}" }.join("\n")
        <<~CONTEXT
          This issue is one subtask of the parent plan #{parent_repo}##{parent.number}: #{parent.title}
          <<<PARENT PLAN>>>
          #{parent_plan_body(parent)}
          <<<END PARENT PLAN>>>

          Sibling subtasks — OUT OF SCOPE here, implement only this issue's subtask:
          #{sibling_list.empty? ? "(none)" : sibling_list}
        CONTEXT
      end

      # @param parent [AiFlow::GitHub::Issue]
      # @return [String] the parent body, or an omission marker when its
      #   author lacks write access
      sig { params(parent: GitHub::Issue).returns(String) }
      def parent_plan_body(parent)
        unless @provenance.trusted?(parent.author)
          return "(parent plan body omitted — its author has no write access on this repo; " \
                 "a maintainer can quote the relevant parts in the /build instruction)"
        end

        PlanBody.from_issue_body(parent.body)
      end

      # Commit the staged changes — the caller has already staged the tree
      # and swept the capture and workflow files out of the index.
      #
      # @return [Boolean] whether there was anything to commit
      sig { params(worktree: String, issue: GitHub::Issue).returns(T::Boolean) }
      def commit_staged(worktree, issue)
        status, = @executor.capture("git", "diff", "--cached", "--name-only", chdir: worktree)
        return false if status.strip.empty?

        message = CommitIdentity.message_with_requester("ai-flow /build: #{issue.title}", @context)
        run!(["git", *CommitIdentity.git_flags(@github), "commit", "-m", message], chdir: worktree)
        true
      end

      # /build commits are unsigned (plain git in the worktree), so a repo
      # enforcing signed commits rejects the push — fail with the pointer to
      # the documented upgrade path rather than a bare git error.
      #
      # @return [void]
      sig { params(worktree: String, branch: String).void }
      def push_branch(worktree, branch)
        _out, err, ok = @executor.capture(
          "git", "push", "-u", "origin", branch, "--force-with-lease", chdir: worktree,
        )
        return if ok

        raise GitHub::Error,
          "git push failed: #{err.strip} — if this repo enforces signed commits, " \
          "see d3mlabs/ai-flow docs/attribution.md (createCommitOnBranch upgrade path)"
      end

      # Back-references always use the full `owner/repo#n` form (valid
      # same-repo too, so no branching between repo-scoped and org-wide
      # plans). Only the primary PR carries `Closes` — one PR retires the
      # plan; sibling PRs of a multi-target build say `Part of` so merging
      # one leg never closes an issue whose other legs are still open. The
      # PR is the bot's proposal; the accountable human is named in the body
      # and assigned to the PR (see docs/attribution.md).
      #
      # @param base [String, nil] the branch the PR opens against — a
      #   stacked build's last base head; nil means the default branch
      # @param upstream [String, nil] the commit a stacked branch was cut
      #   from, recorded in the marker as its rebases' fork point; nil for
      #   a branch cut from a branch of the repo
      # @return [Array(AiFlow::GitHub::PullRequest, String)] the created PR
      #   and its body as posted (the cross-link pass appends to it)
      sig do
        params(
          code_repo: String, issue_repo: String, issue: GitHub::Issue, branch: String,
          primary: T::Boolean, base: T.nilable(String), upstream: T.nilable(String)
        ).returns([GitHub::PullRequest, String])
      end
      def open_pull_request(code_repo, issue_repo, issue, branch, primary:, base: nil, upstream: nil)
        requested_by = @context.commenter_login ? "Requested by @#{@context.commenter_login}.\n\n" : ""
        back_reference = primary ? "Closes" : "Part of"
        body = <<~BODY
          Implements #{issue.html_url}.

          #{requested_by}#{back_reference} #{issue_repo}##{issue.number}

          #{Marker.new(issue_number: issue.number, upstream: upstream)}
        BODY
        pr = @github.create_pull_request(
          code_repo,
          title: GitHub::Title.fit(issue.title),
          body: body,
          head: branch,
          base: base || @github.default_branch(code_repo),
        )
        requester = @context.commenter_login
        @github.add_assignees(code_repo, pr.number, [requester]) if requester
        [pr, body]
      end

      # A multi-target build's PRs merge independently, so each body lists
      # its coordinated siblings — the reviewer of one leg sees the whole
      # set. Runs after every PR exists (the urls aren't known earlier);
      # single-PR builds have nothing to link.
      #
      # @param created [Array<Array(String, GitHub::PullRequest, String)>]
      #   repo, PR, and body-as-posted for every opened PR, primary first
      # @return [void]
      sig { params(created: T::Array[[String, GitHub::PullRequest, String]]).void }
      def cross_link_pull_requests(created)
        return if created.size < 2

        created.each do |repo, pr, body|
          siblings = created.reject { |other_repo, other_pr, _| other_repo == repo && other_pr.number == pr.number }
          listing = siblings.map { |other_repo, other_pr, _| "- #{other_repo}##{other_pr.number}: #{other_pr.html_url}" }
          @github.api(
            "repos/#{repo}/pulls/#{pr.number}",
            method: "PATCH",
            payload: { body: "#{body.chomp}\n\nCoordinated PRs from this build:\n#{listing.join("\n")}\n" },
          )
        end
      end

      # The repo-owned MCP session around the agent pass (issue #11): when
      # the primary checkout's ai-flow.yml declares mcp.session.start, run
      # it before the launch and mcp.session.stop in an ensure — the stop
      # covers agent failure and a start that half-succeeded (idempotent
      # teardown is the adopter's contract). Hooks run dispatcher-side,
      # never sudo: what they manage (e.g. a GUI editor serving the MCP
      # port) lives in the dispatcher's session; ai-flow never learns what
      # the commands do. Scope: /build passes, incl. --split children
      # (shared build_issue); /edit is future work.
      #
      # @param checkout [String] the primary checkout (hook cwd and config
      #   source — the synced workspace state governs)
      # @return [Object] the block's value
      # @raise [McpSessionError] when the start hook fails
      sig do
        type_parameters(:Result)
          .params(checkout: String, blk: T.proc.returns(T.type_parameter(:Result)))
          .returns(T.type_parameter(:Result))
      end
      def with_mcp_session(checkout, &blk)
        config = RepoConfig.load(checkout)
        start = config.mcp_session_start
        return yield unless start

        begin
          err, ok = session_hook(start, checkout)
          raise McpSessionError, with_stderr_tail("mcp session start failed: #{start}", err) unless ok

          yield
        ensure
          # Best-effort by design: a failed stop must never mask the pass's
          # own outcome (the warn line is the signal).
          if (stop = config.mcp_session_stop)
            err, ok = session_hook(stop, checkout)
            unless ok
              $stdout.puts with_stderr_tail("ai-flow mcp session: stop failed — the session may need manual teardown", err)
            end
          end
        end
      end

      # One session hook, streamed live (an editor build can run minutes;
      # the Actions run page follows a running step's stdout).
      #
      # @param command [String] the hook as declared (shell-split here)
      # @param checkout [String]
      # @return [Array(String, Boolean)] the hook's stderr, and success
      sig { params(command: String, checkout: String).returns([String, T::Boolean]) }
      def session_hook(command, checkout)
        $stdout.puts "ai-flow mcp session: #{command}"
        # T.unsafe: splatting a runtime-built argv (srb.help/7019).
        err, ok = T.unsafe(@executor).stream(*Shellwords.split(command), chdir: checkout) do |line|
          $stdout.puts(line)
        end
        err = err.to_s
        $stdout.puts err unless err.strip.empty?
        [err, ok]
      end

      # A hook's failure line with the hook's last non-empty stderr lines
      # under it, indented — the comment is where the failure is read, and
      # the cause is in the hook's stderr, not in its name. Bounded to the
      # newest HOOK_STDERR_LINES lines, a cut marked with `…`.
      #
      # @param headline [String]
      # @param stderr [String] the hook's stderr
      # @return [String]
      sig { params(headline: String, stderr: String).returns(String) }
      def with_stderr_tail(headline, stderr)
        lines = stderr.split("\n").map(&:rstrip).reject(&:empty?)
        return headline if lines.empty?

        tail = lines.last(HOOK_STDERR_LINES)
        tail.unshift("…") if lines.size > HOOK_STDERR_LINES
        ([headline] + tail.map { |line| "  #{line}" }).join("\n")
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
end
