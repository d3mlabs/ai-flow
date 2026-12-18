# typed: strict
# frozen_string_literal: true

module AiFlow
  # In-place result appending — the noise-minimization protocol (plan,
  # Component 6): acting commands never reply; the dispatcher edits the
  # command comment so one comment carries both the ask and the outcome.
  # Each segment's result interleaves directly under the quote+command that
  # produced it (a mini-thread per segment); batch-level material (the plan
  # diff) appends once at the bottom under a horizontal rule.
  #
  # Review summaries (pull_request_review) are the one surface without an
  # editable command comment (reviews accept no edits by the App), so their
  # ⏳ status and results ride a single bot-owned PR comment instead — the
  # review panel: posted once, updated thereafter, quoting the review text
  # so the panel stays self-contained. One comment either way.
  class ResultWriter
    extend T::Sig

    # The two places a command comment names its run — the ⏳ running line
    # while the dispatcher works (.running_line), the ⚙️ footer once it has
    # reported (#footer) — and the one reader of both (.run_url_of).
    RUN_LINK = T.let(%r{(?:⏳ ai-flow is running — \[follow the run\]|⚙️ \[workflow run\])\((\S+)\)}, Regexp)

    # @param github [AiFlow::GitHub]
    # @param agent [AiFlow::Agent, nil] source of truth for the models the
    #   run actually used; nil (e.g. in tests) leaves the footer run-link-only
    # @param host_posture [AiFlow::HostPosture] the host's posture as the
    #   job found it; converged by default, so only a job that checked and
    #   found drift renders the line
    # @param org_invariants [AiFlow::OrgInvariants, nil] the pass's
    #   invariants read; a failed read renders the line (dev#860). nil (a
    #   command that injects none, tests) renders nothing
    sig do
      params(
        github: GitHub,
        agent: T.nilable(Agent),
        host_posture: HostPosture,
        org_invariants: T.nilable(OrgInvariants),
      ).void
    end
    def initialize(github:, agent: nil, host_posture: HostPosture.from_env({}), org_invariants: nil)
      @github = github
      @agent = agent
      @host_posture = host_posture
      @org_invariants = org_invariants
      # Set on the review-panel surface's first write (see
      # upsert_review_panel); later writes edit that comment in place.
      @review_panel_comment_id = T.let(nil, T.nilable(Integer))
    end

    # Pure body transformation. Per-segment panels insert after each
    # segment's owned region (descending, so earlier indices stay valid);
    # the human's text is otherwise untouched. Panels are blockquote-wrapped
    # so they read as one visual unit (the left accent bar) distinct from
    # the human's command text. Batch-level material — the appendix (plan
    # diff) and the permanent run-link footer — lands at the bottom under
    # one --- rule.
    #
    # @param original_body [String] the command comment as posted
    # @param results [Array<Array(CommentParser::Segment, String)>]
    # @param appendix [String, nil] batch-level block (the plan diff)
    # @param run_url [String, nil] the Actions run that produced the results
    # @return [String] the updated comment body
    sig do
      params(
        original_body: String,
        results: T::Array[[CommentParser::Segment, String]],
        appendix: T.nilable(String),
        run_url: T.nilable(String),
      ).returns(String)
    end
    def render(original_body, results, appendix: nil, run_url: nil)
      lines = original_body.gsub("\r\n", "\n").split("\n", -1)
      results.sort_by { |segment, _result| -segment.end_line }.each do |segment, result|
        # Splice assignment instead of insert: Sorbet can't type a splat of
        # a runtime-sized array into insert's rest param (srb.help/7019).
        lines[segment.end_line + 1, 0] = ["", *blockquote(result)]
      end

      body = lines.join("\n").rstrip
      bottom = [appendix, wants_block, org_invariants_line, host_posture_line, footer(run_url)].compact.join("\n\n")
      body = "#{body}\n\n---\n\n#{blockquote(bottom).join("\n")}" unless bottom.empty?
      body
    end

    # @param run_url [String, nil]
    # @return [String, nil] the post-hoc observability line: run link, plus
    #   the model(s) the agent actually ran on when it ran at all
    sig { params(run_url: T.nilable(String)).returns(T.nilable(String)) }
    def footer(run_url)
      return nil unless run_url

      note = self.class.models_note(@agent&.models_used || {})
      resumes = self.class.resumes_note(@agent&.transport_resumes || [])
      "⚙️ #{["[workflow run](#{run_url})", note, resumes].compact.join(" · ")}"
    end

    # In practice this renders one name: a job launches under a single
    # command policy (a batch is one agent pass — run as /edit when any
    # edit is present — and /build --split's fan-out passes all share the
    # Build key), and inner passes inherit the request's policy (#49).
    # Distinct values list out rather than hide each other — uniq works
    # because ModelSelection carries value equality. nil for an empty hash
    # (no agent pass: failure before launch, /split --apply) so the
    # caller's line stays run-link-only. A class method so the
    # dispatcher's ⏳ status line renders its pre-launch prediction with
    # the same grammar as the footer.
    #
    class << self
      extend T::Sig

      # @param models [Hash{AiFlow::Command => Array<AiFlow::ModelSelection>}]
      # @return [String, nil]
      sig { params(models: T::Hash[Command, T::Array[ModelSelection]]).returns(T.nilable(String)) }
      def models_note(models)
        return nil if models.empty?

        "model: #{models.values.flatten.uniq.map { |selection| "`#{model_label(selection)}`" }.join(", ")}"
      end

      # The turns the agent CLI's transport dropped and the launch resumed
      # in-session (ai-flow#225), as a count: the run log carries each
      # line; the footer says it happened, so a host that drops often is
      # seen from the comments alone. nil when nothing was resumed.
      #
      # @param resumes [Array<String>] the CLI error lines resumed from
      # @return [String, nil]
      sig { params(resumes: T::Array[String]).returns(T.nilable(String)) }
      def resumes_note(resumes)
        return nil if resumes.empty?

        "resumed after #{resumes.length} transport error#{resumes.length == 1 ? "" : "s"}"
      end

      # The ⏳ status the dispatcher writes on the command comment while
      # it runs; the models note is appended after it.
      #
      # @param run_url [String]
      # @return [String]
      sig { params(run_url: String).returns(String) }
      def running_line(run_url)
        "⏳ ai-flow is running — [follow the run](#{run_url})"
      end

      # The run a command comment names — the ⏳ running line from the
      # dispatcher's first write, the ⚙️ footer from its last — the inverse
      # of .running_line and #footer, beside them so the shapes have one
      # owner. The orchestrator reads it off each child's comment
      # (ai-flow#128, #134).
      #
      # @param body [String] a command comment as rendered
      # @return [String, nil] nil before the dispatcher wrote anything
      sig { params(body: String).returns(T.nilable(String)) }
      def run_url_of(body)
        body[RUN_LINK, 1]
      end

      private

      # This boundary's rendering of a selection — the comment-footer
      # vocabulary (deliberately distinct from Agent's run-log label).
      #
      # @param selection [AiFlow::ModelSelection]
      # @return [String]
      sig { params(selection: ModelSelection).returns(String) }
      def model_label(selection)
        case selection
        when ModelSelection::Named then selection.handle
        when ModelSelection::AccountDefault then "cursor default"
        else T.absurd(selection)
        end
      end
    end

    # @param text [String]
    # @return [Array<String>] the text's lines, each quote-prefixed
    sig { params(text: String).returns(T::Array[String]) }
    def blockquote(text)
      text.split("\n", -1).map { |line| line.empty? ? ">" : "> #{line}" }
    end

    # Deliver the results: edit the command comment in place, or upsert the
    # review panel on the review-summary surface.
    #
    # @param context [AiFlow::Context]
    # @param results [Array<Array(CommentParser::Segment, String)>]
    # @param appendix [String, nil]
    # @return [void]
    sig do
      params(
        context: Context,
        results: T::Array[[CommentParser::Segment, String]],
        appendix: T.nilable(String),
      ).void
    end
    def write(context, results, appendix: nil)
      if context.review_summary?
        upsert_review_panel(context, render_review_panel(context, results, appendix: appendix))
      else
        write_raw(context, render(context.comment_body, results, appendix: appendix, run_url: context.run_url))
      end
    end

    # The temporary status line while a command runs. On comment surfaces
    # it appends to the command comment (every final render starts from the
    # payload body, so it vanishes when results land); on the review-summary
    # surface it seeds the review panel that the results later overwrite.
    #
    # @param context [AiFlow::Context]
    # @param status [String] the ⏳ line, composed by the dispatcher
    # @return [void]
    sig { params(context: Context, status: String).void }
    def announce(context, status)
      if context.review_summary?
        body = [review_panel_header(context), "", *blockquote(context.comment_body.gsub("\r\n", "\n")), "", status]
        upsert_review_panel(context, body.join("\n"))
      else
        write_raw(context, "#{context.comment_body.rstrip}\n\n> #{status}")
      end
    end

    # The review panel's quoting is the in-place edit's inverse: the review
    # text is blockquoted (it is the human's words inside a bot comment) and
    # each panel lands plain under its segment. blockquote maps lines 1:1,
    # so the segment line anchors hold unchanged.
    #
    # @param context [AiFlow::Context]
    # @param results [Array<Array(CommentParser::Segment, String)>]
    # @param appendix [String, nil]
    # @return [String] the panel comment's body
    sig do
      params(
        context: Context,
        results: T::Array[[CommentParser::Segment, String]],
        appendix: T.nilable(String),
      ).returns(String)
    end
    def render_review_panel(context, results, appendix: nil)
      lines = blockquote(context.comment_body.gsub("\r\n", "\n"))
      results.sort_by { |segment, _result| -segment.end_line }.each do |segment, result|
        lines.insert(segment.end_line + 1, "", result)
      end

      body = [review_panel_header(context), "", *lines].join("\n").rstrip
      bottom = [appendix, wants_block, org_invariants_line, host_posture_line, footer(context.run_url)].compact.join("\n\n")
      body = "#{body}\n\n---\n\n#{bottom}" unless bottom.empty?
      body
    end

    # Edit the command comment to an exact body — the reply path's revert of
    # the status line. Comment surfaces only; the review-summary surface has
    # no editable command comment (its flows go through write/announce).
    #
    # @param context [AiFlow::Context]
    # @param body [String]
    # @return [void]
    sig { params(context: Context, body: String).void }
    def write_raw(context, body)
      if context.review_comment?
        @github.update_review_comment(context.owner_repo, context.comment_id, body: body)
      else
        @github.update_issue_comment(context.owner_repo, context.comment_id, body: body)
      end
    end

    private

    # The boundary-wants block for the bottom section (plans#33): every
    # want the run surfaced, with its triage-ladder resolution — visible
    # right where the human reads the outcome, so a boundary hit is never
    # buried in the run log.
    #
    # @return [String, nil] nil when the run surfaced nothing
    sig { returns(T.nilable(String)) }
    def wants_block
      wants = @agent&.wants || []
      return nil if wants.empty?

      ["🚧 **Boundary wants** — a human decides each:", *Denials.render(wants)].join("\n")
    end

    # A pass that ran without its org invariants (dev#860) where the human
    # reads the outcome: the agent worked under the repo's rules alone, and
    # the line says why, naming the runner the read failed on so the remedy
    # (provision dev there, sync the knowledge cache) has an address.
    #
    # @return [String, nil] nil when the invariants were read, or no pass
    #   reads them
    sig { returns(T.nilable(String)) }
    def org_invariants_line
      failure = @org_invariants&.failure
      return nil unless failure

      "⚠️ org invariants were not injected into this pass — `dev learnings invariants` failed on " \
        "`#{@host_posture.runner_name}`: #{failure}"
    end

    # Host drift (ai-flow#140) where the human reads the outcome: the job
    # log carries `dev runner status --check`'s ledger, this line says a
    # ledger exists and what to run. Host facts are `dev runner up`'s to
    # converge, as the operator; the ledger names the verb per red line
    # (a slot's own facts name its register run), so the line points at it.
    #
    # @return [String, nil] nil when the host is converged
    sig { returns(T.nilable(String)) }
    def host_posture_line
      return nil unless @host_posture.drifted?

      "🩺 host posture drifted on `#{@host_posture.runner_name}` — `dev runner up` there; the job log's ledger names each red fact"
    end

    # @return [String] the panel's attribution line — the panel is a bot
    #   comment, so it must name whose review it answers
    sig { params(context: Context).returns(String) }
    def review_panel_header(context)
      "In reply to #{context.commenter_login}'s [review](#{context.comment_url}):"
    end

    # First write posts the panel comment; every later write edits it, so
    # the surface keeps the one-comment protocol of the other surfaces.
    #
    # @param context [AiFlow::Context]
    # @param body [String]
    # @return [void]
    sig { params(context: Context, body: String).void }
    def upsert_review_panel(context, body)
      panel_id = @review_panel_comment_id
      if panel_id
        @github.update_issue_comment(context.owner_repo, panel_id, body: body)
      else
        comment = @github.post_issue_comment(context.owner_repo, context.number, body)
        @review_panel_comment_id = comment.id
      end
    end
  end
end
