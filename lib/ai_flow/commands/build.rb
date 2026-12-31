# typed: strict
# frozen_string_literal: true

require "time"

module AiFlow
  module Commands
    # /build on a PR (top-level conversation comment only): iterate on the
    # head branch. Bare /build sweeps the outstanding feedback — unresolved
    # review threads plus conversation comments newer than the last ai-flow
    # commit — and addresses it; an instruction takes priority with the
    # sweep as context. Each swept thread gets a threaded reply with its
    # disposition and the commit link; resolving stays with the human.
    #
    # /build on an issue is PlanBuild — the one line naming the assignment
    # that hands a plan to its driver — and this class has nothing of it.
    class Build
      extend T::Sig

      # The App deliberately lacks the `workflows` permission (see
      # docs/attribution.md): GitHub rejects any App push touching workflow
      # files wholesale, and a workflow pushed to a branch could execute on
      # pull_request events before any human merges it. Every commit this
      # pass makes or rewrites leaves `WorkflowsPatch::DIR` as the base has
      # it; the diff surfaces in the result panel as a `WorkflowsPatch` —
      # the marked block `dev plan apply-workflows` pushes as an operator —
      # and the PR carries `WorkflowsPatch::LABEL` until it is pushed.
      #
      # A rebase rewrites every commit above the fork point, the ones a
      # human pushed included (dev#1174: a human had applied the patch, and
      # the next rebase folded their commit into the App's). So after a
      # rebase the exclusion is read against the base, not against the
      # agent's staging: whatever the branch carried under the directory is
      # left out of the rewritten commit, re-proposed as the patch, and
      # named as the branch's — never as the agent's proposal.

      # A commit of the branch that touched a workflow file before the
      # rebase rewrote it: the sha as it was on the PR, and its author as
      # GitHub names them. What the panel credits the re-proposed patch to.
      class WorkflowCommit < T::Struct
        const :sha, String
        const :author, String
      end

      # What the pass runs before the work counts as done: the suite and
      # `dev coverage`, the two verbs the CI test job runs in that order
      # (plans#51). The gate prints each uncovered added line as
      # `path:line`, so the agent covers it in the pass instead of
      # learning about it from a red check after the push. The named
      # misses are the ones a natural implementation leaves: the arm no
      # test reaches, the default no test exercises.
      DONE_RULE = "Run the test suite and `dev coverage`; the work is not done while either fails. " \
        "The usual miss is an untested `rescue`/`else`/nil arm or a never-run default; `:nocov:` is not a fix."

      # The build's stamp on a PR body, `<!-- ai-flow:build #N base:<sha> -->`:
      # the issue the PR implements, and — for a stacked build — the commit
      # the branch was cut from: the dependency's head, or the fan-in merge
      # of several. dev's node build writes it when it opens the PR;
      # Projects automation reads the issue; the PR's own rebases read the
      # sha as the branch's upstream, the commit everything above is the
      # branch's own (ai-flow#242): a stacked branch holds its dependency's
      # commits by sha, and once the dependency rewrote itself the
      # merge-base with the base falls below them. After a rebase the sha
      # is the base head the branch was moved onto. A build cut from a
      # branch of the repo records none — nothing below its commits
      # changes, so the merge-base is its fork point.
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
          #   PR no build opened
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

      # @param context [AiFlow::Context]
      # @param github [AiFlow::GitHub]
      # @param agent [AiFlow::Agent]
      # @param result_writer [AiFlow::ResultWriter]
      # @param executor [AiFlow::Executor]
      # @param workdir [String] the job's checkout of the PR's repo
      # @param prefix [String] the command prefix, for recognizing command
      #   comments in the sweep
      # @param org_invariants [AiFlow::OrgInvariants] the always-on org rules
      #   injected into the prompt (see plans#13)
      # @param learn [AiFlow::Commands::Learn] owns the iteration's learning
      #   capture (the rubric section, the seed/extract/land mechanics)
      # @param provisioner [AiFlow::WorkspaceProvisioner] equips the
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

        iterate_on_pull_request(segment)
      end

      private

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
        carried = rebase ? workflow_commits(rebase) : []
        carried_patch = rebase ? withhold_carried_workflows(rebase) : nil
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
            blocks = [headline] + rebase_warnings(rebase) + workflows_notes(carried_patch, carried)
            @result_writer.write(@context, [[segment, blocks.join("\n\n")]])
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
        # After a rebase the staging holds the branch's carried workflow
        # changes too (a stopped rebase stages them against the base head;
        # a clean one left them in the tree for the agent), so this one
        # diff is the whole patch the branch owes an operator.
        workflows_patch = extract_workflows_patch(@workdir)
        rebase.continue! if rebase&.in_progress?
        sha = commit_and_push(segment, rebased: !rebase.nil?)
        record_fork_point(rebase) if rebase
        capture_notes = landed_capture_notes(capture, output)
        reply_to_threads(threads, parsed, sha)
        @result_writer.write(
          @context,
          [[segment, iteration_result(parsed, threads, sha, capture_notes, workflows_patch, carried, rebase: rebase)]],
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

      # @param workflows_patch [WorkflowsPatch, nil] the workflow diff left out of the commit
      # @param carried [Array<WorkflowCommit>] the branch's commits a rebase rewrote that touched workflows
      # @return [String]
      sig do
        params(
          parsed: AgentOutput::Parsed,
          threads: T::Array[GitHub::ReviewThread],
          sha: T.nilable(String),
          capture_notes: T::Array[String],
          workflows_patch: T.nilable(WorkflowsPatch),
          carried: T::Array[WorkflowCommit],
          rebase: T.nilable(Rebase),
        ).returns(String)
      end
      def iteration_result(parsed, threads, sha, capture_notes, workflows_patch, carried, rebase: nil)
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
        warnings = rebase ? rebase_warnings(rebase) : []
        ([headline] + (summary ? [summary] : []) + warnings + capture_notes + workflows_notes(workflows_patch, carried)).join("\n\n")
      end

      # The panel's blocks for a workflow patch, and the label that goes
      # with it: both or neither, from this one place. The label is written
      # first; a write GitHub refused or swallowed is said on the panel
      # rather than failing a pass whose commit is already pushed — the
      # patch below is still what `dev plan apply-workflows` reads.
      #
      # @param patch [WorkflowsPatch, nil] nil when nothing was left out
      # @param carried [Array<WorkflowCommit>]
      # @return [Array<String>] empty without a patch
      sig { params(patch: T.nilable(WorkflowsPatch), carried: T::Array[WorkflowCommit]).returns(T::Array[String]) }
      def workflows_notes(patch, carried)
        return [] unless patch

        label_notes = label_workflows_patch
        [workflows_apply_note(pull_request_url, patch, carried)] + label_notes
      end

      # @return [Array<String>] zero or one warning blocks
      sig { returns(T::Array[String]) }
      def label_workflows_patch
        label = WorkflowsPatch::LABEL
        after = @github.add_labels(@context.owner_repo, @context.number, [label])
        return [] if after.include?(label)

        ["⚠️ labelling the PR `#{label}` failed: the label did not read back after the write — add it by hand."]
      rescue GitHub::Error => e
        ["⚠️ labelling the PR `#{label}` failed: #{e.message} — add it by hand."]
      end

      # @return [String] the PR under iteration — this mode only runs on PR
      #   comments, so the context number is the PR number
      sig { returns(String) }
      def pull_request_url
        "https://github.com/#{@context.owner_repo}/pull/#{@context.number}"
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

      # ---- Workflow-file exclusion ----

      # Capture the staged `WorkflowsPatch::DIR` diff, then unstage and
      # revert those files so the commit never carries them. Ordered
      # checkout-last: the diff must be read before the working tree is
      # restored.
      #
      # @return [WorkflowsPatch, nil] the excluded patch, nil when the
      #   staging touched no workflow file
      sig { params(dir: String).returns(T.nilable(WorkflowsPatch)) }
      def extract_workflows_patch(dir)
        patch, = @executor.capture(
          "git", "diff", "--cached", "--", WorkflowsPatch::DIR, chdir: dir,
        )
        return nil if patch.strip.empty?

        log_workflows_patch(patch)
        run!(["git", "reset", "-q", "HEAD", "--", WorkflowsPatch::DIR], chdir: dir)
        # Working-tree restore is hygiene (the commit reads the index only)
        # and best-effort: checkout errors when the agent only *added*
        # workflow files (no tracked paths match), which clean covers.
        @executor.capture("git", "checkout", "-q", "--", WorkflowsPatch::DIR, chdir: dir)
        @executor.capture("git", "clean", "-fdq", "--", WorkflowsPatch::DIR, chdir: dir)
        WorkflowsPatch.new(diff: patch)
      end

      # The branch's commits the rebase rewrote that touched a workflow
      # file — read by sha after the squash folded them, since the objects
      # outlive their refs — each with its author as GitHub names them,
      # asked while the shas are still the PR's.
      #
      # @param rebase [Rebase]
      # @return [Array<WorkflowCommit>] oldest first; empty when none did
      sig { params(rebase: Rebase).returns(T::Array[WorkflowCommit]) }
      def workflow_commits(rebase)
        out, = @executor.capture(
          "git", "log", "--reverse", "--format=%H", "#{rebase.fork_point}..#{rebase.head_before}", "--", WorkflowsPatch::DIR,
          chdir: @workdir,
        )
        out.split("\n").map(&:strip).reject(&:empty?).map do |sha|
          WorkflowCommit.new(sha: sha, author: @github.commit_author(@context.owner_repo, sha))
        end
      end

      # After a clean rebase the replayed commit may carry the branch's
      # workflow changes, which the App's push of a rewritten commit is
      # refused for: the commit is amended to hold the directory as the base
      # head has it, and the diff it carried is the patch. The working tree
      # keeps the files as the branch had them, so an agent that follows
      # sees the branch's intent and its `git add -A` re-stages them into
      # `extract_workflows_patch`'s one diff. A stopped rebase withholds
      # nothing here: its staging is read against the base head already.
      #
      # @param rebase [Rebase]
      # @return [WorkflowsPatch, nil] nil when the rebased commit carries no
      #   workflow change, or the rebase is still in progress
      sig { params(rebase: Rebase).returns(T.nilable(WorkflowsPatch)) }
      def withhold_carried_workflows(rebase)
        return nil if rebase.in_progress?

        patch, = @executor.capture("git", "diff", rebase.base_head, "HEAD", "--", WorkflowsPatch::DIR, chdir: @workdir)
        return nil if patch.strip.empty?

        log_workflows_patch(patch)
        run!(["git", "reset", "-q", rebase.base_head, "--", WorkflowsPatch::DIR], chdir: @workdir)
        run!(["git", *CommitIdentity.git_flags(@github), "commit", "--amend", "--no-edit"], chdir: @workdir)
        WorkflowsPatch.new(diff: patch)
      end

      # In the run log too: the log is the surface that survives every
      # later edit of the comment.
      #
      # @param patch [String]
      # @return [void]
      sig { params(patch: String).void }
      def log_workflows_patch(patch)
        $stdout.puts "::group::ai-flow: excluded workflow changes (App has no workflows permission)"
        $stdout.puts patch
        $stdout.puts "::endgroup::"
      end

      # The patch as the panel carries it: what it is and how it lands,
      # the copy-paste command, then the marked block `dev plan
      # apply-workflows` reads (`WorkflowsPatch#section`). The paste
      # command stays one release beside the verb: it lands the patch on
      # the PR branch under the human's own credentials — the workflows
      # restriction is on who pushes, not whose PR it is. Its patch travels
      # base64-encoded: a unified diff is whitespace-exact (a blank line in
      # the file is a context line of one space), and a blockquoted panel
      # is what GitHub's renderer and a copy-paste both trim, which left
      # `git apply` with a corrupt patch whenever a hunk touched a blank
      # line (ai-flow#179). --index stages new files too, which `commit -a`
      # would miss. The marked block is delivered outside the blockquote
      # (ResultWriter) for the same reason, read by a tool instead of a
      # paste.
      #
      # @param pr_url [String]
      # @param patch [WorkflowsPatch]
      # @param carried [Array<WorkflowCommit>] the rewritten commits the patch came from, if any
      # @return [String]
      sig { params(pr_url: String, patch: WorkflowsPatch, carried: T::Array[WorkflowCommit]).returns(String) }
      def workflows_apply_note(pr_url, patch, carried)
        <<~NOTE.strip
          #{workflows_intro(carried)} The PR carries the `#{WorkflowsPatch::LABEL}` label until an operator pushes them: `dev plan apply-workflows #{pr_url}`, or paste this in your clone to apply them onto the PR under your own credentials:

          <details><summary>apply the workflow patch (one paste)</summary>

          ```bash
          gh pr checkout #{pr_url} && base64 -d <<'B64' | git apply --index && git commit -m "Apply ai-flow's proposed workflow changes" && git push
          #{[patch.diff].pack("m").strip}
          B64
          ```

          </details>

          #{patch.section}
        NOTE
      end

      # Whose change the patch is: the agent's proposal, or — after a
      # rebase rewrote commits that carried it — the branch's, credited to
      # the commits it came from (dev#1174: a human's applied patch was
      # re-proposed as the agent's).
      #
      # @param carried [Array<WorkflowCommit>]
      # @return [String]
      sig { params(carried: T::Array[WorkflowCommit]).returns(String) }
      def workflows_intro(carried)
        wall = "the ai-flow App has no `workflows` permission (by design; see d3mlabs/ai-flow docs/attribution.md)"
        return "⚠️ The agent proposed changes under `#{WorkflowsPatch::DIR}/` — #{wall}, so they were left out of the commit." if carried.empty?

        from = carried.map { |commit| "`#{commit.sha[0, 7]}` by `#{commit.author}`" }.join(", ")
        "⚠️ Rebased as the App — #{wall}: the branch carried workflow changes (from #{from}) the App cannot carry " \
          "across a rebase; they are left out and re-proposed below."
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
