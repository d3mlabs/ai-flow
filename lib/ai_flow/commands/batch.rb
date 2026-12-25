# typed: strict
# frozen_string_literal: true

module AiFlow
  module Commands
    # Runs an /ask///edit batch — the review work unit (plan, Component 4).
    #
    # /ask and /edit always operate on the document: the issue body or the PR
    # description (the issues API covers both). /build owns code changes.
    #
    # The flow is file-based, mirroring how Cursor handles a chat message
    # with several cmd+L selections: the snapshot is written to a plan file,
    # one agent pass applies every /edit instruction to that file holistically
    # (quotes are focus anchors, not edit boundaries — an instruction's
    # implications land wherever the document needs them), and the file is
    # read back for one guarded PATCH. One comment is one unit of change:
    # per-segment result lines plus a single whole-document rich diff.
    #
    # Two-phase, because every quote was taken against the same body the
    # reviewer read:
    # - Phase 1 resolves all quotes against a snapshot taken at batch start;
    #   the only per-segment failure is a quote missing from that snapshot.
    # - Phase 2 is the single agent pass over the plan file.
    class Batch
      extend T::Sig

      # Where a segment's attention points, decided once by phase 1's
      # resolution ladder (see #resolve_anchors). Sealed so prompt building
      # dispatches exhaustively instead of re-deriving the rung from nil
      # combinations.
      module Anchor
        extend T::Helpers
        sealed!

        # An unscoped segment: the whole document is the focus.
        class WholeDocument
          include Anchor
        end

        # The quote matched the document snapshot; span is the resolved text.
        class DocumentSpan
          extend T::Sig
          include Anchor

          sig { returns(String) }
          attr_reader :span

          # @param span [String]
          sig { params(span: String).void }
          def initialize(span:)
            @span = span
          end
        end

        # The quote wasn't in the document, but its source comment was found
        # in the thread — real context the reviewer pointed at.
        class DiscussionQuote
          extend T::Sig
          include Anchor

          sig { returns(String) }
          attr_reader :quote

          sig { returns(String) }
          attr_reader :author

          sig { returns(String) }
          attr_reader :url

          sig { returns(String) }
          attr_reader :text

          # @param quote [String] the reviewer's quote
          # @param author [String] the source comment's author login
          # @param url [String] the source comment's URL
          # @param text [String] the source comment's full body
          sig { params(quote: String, author: String, url: String, text: String).void }
          def initialize(quote:, author:, url:, text:)
            @quote = quote
            @author = author
            @url = url
            @text = text
          end
        end

        # The quote matched neither the document nor the thread; handed to
        # the agent verbatim, flagged as not-in-document.
        class UnresolvedQuote
          extend T::Sig
          include Anchor

          sig { returns(String) }
          attr_reader :quote

          # @param quote [String]
          sig { params(quote: String).void }
          def initialize(quote:)
            @quote = quote
          end
        end
      end

      # Phase 1's output: a parsed segment plus where it points.
      class ResolvedSegment
        extend T::Sig

        sig { returns(CommentParser::Segment) }
        attr_reader :segment

        sig { returns(Anchor) }
        attr_reader :anchor

        # @param segment [AiFlow::CommentParser::Segment]
        # @param anchor [Anchor]
        sig { params(segment: CommentParser::Segment, anchor: Anchor).void }
        def initialize(segment:, anchor:)
          @segment = segment
          @anchor = anchor
        end
      end

      # @param context [AiFlow::Context]
      # @param github [AiFlow::GitHub]
      # @param agent [AiFlow::Agent]
      # @param rich_diff [AiFlow::RichDiff]
      # @param result_writer [AiFlow::ResultWriter]
      # @param workdir [String] the job's repo checkout
      # @param provisioner [AiFlow::WorkspaceProvisioner] equips the job
      #   checkout before an edit pass
      # @param checks [AiFlow::PlanChecks] the checks an edit ends on
      sig do
        params(
          context: Context,
          github: GitHub,
          agent: Agent,
          rich_diff: RichDiff,
          result_writer: ResultWriter,
          workdir: String,
          provisioner: WorkspaceProvisioner,
          checks: PlanChecks,
        ).void
      end
      def initialize(context:, github:, agent:, rich_diff:, result_writer:, workdir:, provisioner:, checks:)
        @context = context
        @github = github
        @agent = agent
        @rich_diff = rich_diff
        @result_writer = result_writer
        @workdir = workdir
        @provisioner = provisioner
        @checks = checks
        @provenance = T.let(Provenance.new(github: github, owner_repo: context.owner_repo), Provenance)
      end

      # @param segments [Array<CommentParser::Segment>]
      # @return [Boolean] whether every segment succeeded (a ⚠️ result is a
      #   soft failure: it is reported on the comment, and the caller turns it
      #   into a red workflow run)
      sig { params(segments: T::Array[CommentParser::Segment]).returns(T::Boolean) }
      def run(segments)
        issue = @github.issue(@context.owner_repo, @context.number)
        snapshot = PlanBody.from_issue_body(issue.body)

        resolved = resolve_anchors(segments, snapshot)
        parsed, new_body = run_plan_file_pass(resolved, snapshot)
        results = segment_results(resolved, parsed, edits_applied: !new_body.nil?)

        appendix =
          if new_body
            patch_body(snapshot, new_body)
            [plan_diff_appendix(snapshot, new_body), checks_appendix].compact.join("\n\n")
          end

        deliver(segments, results, appendix: appendix)
      end

      private

      # The plan file the agent edits, at the root of the job's checkout (the
      # agent CLI works within its working directory) — never committed, and
      # deleted after the pass.
      #
      # @return [String] filename relative to the workdir
      sig { returns(String) }
      def plan_filename
        "ai-flow-plan-#{@context.number}.md"
      end

      # Phase 2: write the snapshot to the plan file, run one agent pass that
      # edits it (and answers /ask segments), read the result back.
      #
      # @return [Array(AgentOutput::Parsed, String | nil)] the parsed segment
      #   results and the new body (nil when the document was not changed)
      sig do
        params(resolved: T::Array[ResolvedSegment], snapshot: String)
          .returns([AgentOutput::Parsed, T.nilable(String)])
      end
      def run_plan_file_pass(resolved, snapshot)
        path = File.join(@workdir, plan_filename)
        File.write(path, snapshot)

        # An edit pass may run the repo's own tooling (ai-flow#140); a
        # read-only answer needs none of it.
        @provisioner.provision(@context.owner_repo, @workdir) if edits?(resolved)
        output = @agent.launch(
          prompt: batch_prompt(resolved),
          workdir: @workdir,
          command: edits?(resolved) ? Command::Edit.new : Command::Ask.new,
          force: edits?(resolved),
        )

        new_body = File.exist?(path) ? PlanBody.from_issue_body(File.read(path)) : nil
        new_body = nil if new_body == snapshot
        [AgentOutput.parse(output), new_body]
      ensure
        # `path` is nilable here in Sorbet's flow model (an ensure can run
        # before the first assignment), hence the extra guard.
        File.delete(path) if path && File.exist?(path)
      end

      # The batch's single whole-document diff, appended once at the bottom of
      # the command comment (one comment = one unit of change); per-segment
      # results interleave under their quotes.
      #
      # @return [String]
      sig { params(snapshot: String, new_body: String).returns(String) }
      def plan_diff_appendix(snapshot, new_body)
        diff = @rich_diff.render(before: snapshot, after: new_body, backlink_url: @context.subject_url)
        title = @context.pull_request? ? "**Description updated**" : "**Plan updated**"
        header = [title, diff.backlink].compact.join(" — ")
        "#{header}\n\n#{diff.collapsed}"
      end

      # An edit to an issue body may have changed a plan's contract: the
      # batch ends on `dev plan graph <ref> --check`, rendered here and in
      # the job summary. A PR description is no plan and gets no check.
      #
      # @return [String, nil] the checks section, nil when there is nothing to say
      sig { returns(T.nilable(String)) }
      def checks_appendix
        return nil if @context.pull_request?

        section = @checks.report("#{@context.owner_repo}##{@context.number}")
        section.empty? ? nil : section
      end

      # Phase 1, the resolution ladder: each quote resolves to a document
      # span when it matches the snapshot (exact, then markdown-insensitive).
      # A quote that doesn't match is not an error — reviewers also quote
      # agent answers and discussion comments (text that was never in the
      # body) — so the thread is searched for its source comment as context;
      # the last rung is the quote verbatim. Unscoped segments focus the
      # whole document.
      #
      # @return [Array<ResolvedSegment>]
      sig do
        params(segments: T::Array[CommentParser::Segment], snapshot: String)
          .returns(T::Array[ResolvedSegment])
      end
      def resolve_anchors(segments, snapshot)
        comments = T.let(nil, T.nilable(T::Array[GitHub::Comment]))
        segments.map do |segment|
          quote = segment.quote
          anchor =
            if quote.nil?
              Anchor::WholeDocument.new
            elsif (span = PlanBody.locate_quote(snapshot, quote))
              Anchor::DocumentSpan.new(span: span)
            else
              # Fetched once per batch, and only when some quote missed the body.
              comments ||= discussion_comments
              discussion_anchor(quote, comments)
            end
          ResolvedSegment.new(segment: segment, anchor: anchor)
        end
      end

      # The thread to search for quote sources: every comment except the one
      # carrying the slash command (its own "> " quote lines would match
      # trivially), with collapsed <details> blocks stripped — that's where
      # appended word/source diffs live, pure noise describing stale document
      # states.
      #
      # @return [Array<AiFlow::GitHub::Comment>]
      sig { returns(T::Array[GitHub::Comment]) }
      def discussion_comments
        @github.issue_comments(@context.owner_repo, @context.number)
               .reject { |comment| comment.id == @context.comment_id }
               .map { |comment| comment.with_body(strip_details(comment.body)) }
      end

      # The earliest comment containing the quote — later matches are usually
      # re-quotes of the original. The quote itself is trusted content (the
      # command author chose to quote it), but expanding to the source
      # comment's *full body* is auto-ingestion: only write-authorized
      # authors get the expansion (plans#24); an untrusted source degrades to
      # the verbatim quote.
      #
      # @param quote [String]
      # @param comments [Array<AiFlow::GitHub::Comment>] the thread
      #   (see #discussion_comments)
      # @return [Anchor] DiscussionQuote when a trusted source comment was
      #   found, UnresolvedQuote otherwise
      sig { params(quote: String, comments: T::Array[GitHub::Comment]).returns(Anchor) }
      def discussion_anchor(quote, comments)
        comment = comments.find { |candidate| PlanBody.locate_quote(candidate.body, quote) }
        return Anchor::UnresolvedQuote.new(quote: quote) unless comment && @provenance.trusted?(comment.author)

        Anchor::DiscussionQuote.new(
          quote: quote,
          author: comment.author,
          url: comment.html_url,
          text: comment.body,
        )
      end

      # @return [String]
      sig { params(text: String).returns(String) }
      def strip_details(text)
        text.gsub(%r{<details>.*?</details>}m, "(collapsed diff omitted)")
      end

      # @param resolved [Array<ResolvedSegment>]
      # @return [String] the single agent pass's prompt
      sig { params(resolved: T::Array[ResolvedSegment]).returns(String) }
      def batch_prompt(resolved)
        segment_descriptions = resolved.each_with_index.map do |resolved_segment, index|
          segment = resolved_segment.segment
          <<~SEGMENT
            <<<SEGMENT #{index + 1}: /#{CommentParser.word_for(segment.command)}>>>
            #{segment_focus(resolved_segment.anchor)}
            Instruction: #{segment.instruction.empty? ? "(none — the quote itself is the subject)" : segment.instruction}
          SEGMENT
        end.join("\n")

        <<~PROMPT
          You are ai-flow, processing a batch of review commands against a document (#{document_description}). The document is the file `#{plan_filename}` in your working directory; every reviewer quote below was taken against its current content.
          #{review_thread_anchor}
          SEGMENTS:
          #{segment_descriptions}

          Rules:
          - #{Provenance::FENCE_RULE}
          - /edit segments: edit `#{plan_filename}` to apply the instruction. The quote marks where the feedback points, not a boundary — apply the instruction's implications wherever the document needs them, and keep the whole document internally consistent in logic and writing style.
          - Apply ALL /edit segments holistically in one editing pass. If two segments genuinely contradict each other, apply neither, and say so in both segments' results starting with "CONFLICT:".
          - /ask segments: answer the question against the document and the repository you are checked out in. Make no changes for /ask.
          - Do not modify any file other than `#{plan_filename}`.
          - Leave text the instructions do not touch as it is — no gratuitous rewording or reformatting.
          - File references in the document and in results must be GitHub URLs (https://github.com/<owner>/<repo>/blob/HEAD/<path>), never local filesystem paths.

          OUTPUT FORMAT — follow exactly, no other text before or after:
          <<<AI-FLOW:SEGMENT 1>>>
          (for /edit: a one-line summary of what you changed for this item; for /ask: the answer)
          <<<AI-FLOW:SEGMENT 2>>>
          (…one block per segment, in order)
        PROMPT
      end

      # @return [String] what the document is, for the agent's benefit
      sig { returns(String) }
      def document_description
        @context.pull_request? ? "the description of a GitHub pull request" : "a GitHub issue body"
      end

      # A command posted from a code review thread carries a line anchor —
      # the code the reviewer was looking at. The document is still the edit
      # target; the hunk explains what prompted the feedback.
      #
      # @return [String] empty outside review threads
      sig { returns(String) }
      def review_thread_anchor
        context = @context
        return "" unless context.is_a?(Context::ReviewComment)

        <<~ANCHOR
          The command was posted on a code review thread anchored at `#{context.diff_path}` — this code is what prompted the feedback (the document is still the thing to edit or answer about):
          #{context.diff_hunk}
        ANCHOR
      end

      # A quote that resolved to a document span is the feedback's location.
      # One that didn't is still real context the reviewer pointed at: when
      # its source comment was found in the thread, hand over the quote plus
      # that comment (author, link, text); otherwise the quote verbatim,
      # flagged as not-in-document.
      #
      # @param anchor [Anchor]
      # @return [String]
      sig { params(anchor: Anchor).returns(String) }
      def segment_focus(anchor)
        case anchor
        when Anchor::DocumentSpan
          "Focus (the quoted section this feedback concerns):\n#{anchor.span}"
        when Anchor::DiscussionQuote
          <<~FOCUS.strip
            Context (quoted from @#{anchor.author}'s comment #{anchor.url} on this issue — this text is NOT in the document):
            #{anchor.quote}

            The full source comment, for context:
            #{anchor.text}
          FOCUS
        when Anchor::UnresolvedQuote
          "Context (quoted by the reviewer from the discussion — this text is NOT in the document):\n#{anchor.quote}"
        when Anchor::WholeDocument
          "Focus: the whole document"
        else
          T.absurd(anchor)
        end
      end

      # @param edits_applied [Boolean] whether the document changed —
      #   an /edit whose pass left the document untouched must not render ✅
      # @return [Array<Array(Segment, String)>]
      sig do
        params(resolved: T::Array[ResolvedSegment], parsed: AgentOutput::Parsed, edits_applied: T::Boolean)
          .returns(T::Array[[CommentParser::Segment, String]])
      end
      def segment_results(resolved, parsed, edits_applied:)
        resolved.each_with_index.map do |resolved_segment, index|
          segment = resolved_segment.segment
          text = parsed.segments[index + 1]
          if segment.command == Command::Edit.new && text&.start_with?("CONFLICT:")
            [segment, "⚠️ **/edit** — #{text}"]
          elsif segment.command == Command::Edit.new && !edits_applied
            [segment, "⚠️ **/edit** — the agent made no change to the document." \
                      "#{text ? " Its report: #{text}" : ""}"]
          elsif segment.command == Command::Edit.new
            # A missing summary is cosmetic when the edit itself landed — the
            # appended diff carries the change; don't fail the batch over it.
            [segment, "✅ **/edit** — #{text || "(the agent returned no summary — see the diff below)"}"]
          elsif text.nil?
            [segment, "⚠️ **/ask** — the agent returned no answer for this segment."]
          else
            [segment, "✅ **/ask**\n\n#{text}"]
          end
        end
      end

      # One guarded PATCH for the whole batch: refetch and refuse when the body
      # moved since the snapshot (the single updated_at race window).
      #
      # @return [void]
      sig { params(snapshot: String, new_body: String).void }
      def patch_body(snapshot, new_body)
        current = @github.issue(@context.owner_repo, @context.number)
        if PlanBody.from_issue_body(current.body) != snapshot
          raise GitHub::Error,
            "the document changed while the batch was running — no edits were applied; retry"
        end

        @github.update_issue_body(@context.owner_repo, @context.number, body: new_body)
      end

      # @param resolved [Array<ResolvedSegment>]
      # @return [Boolean] whether any segment is an /edit
      sig { params(resolved: T::Array[ResolvedSegment]).returns(T::Boolean) }
      def edits?(resolved)
        resolved.any? { |resolved_segment| resolved_segment.segment.command == Command::Edit.new }
      end

      # Standalone /ask gets a reply (a question-and-answer is a legitimate
      # two-comment conversation); everything else — including /ask inside a
      # batch — lands interleaved in the command comment itself. On the
      # review-summary surface the review panel already is the bot's reply
      # comment, so /ask delivers through it like everything else (a
      # separate reply would orphan the panel's ⏳ line).
      #
      # @param appendix [String, nil] batch-level block (the plan diff)
      # @return [Boolean] whether every segment result is a success
      sig do
        params(
          segments: T::Array[CommentParser::Segment],
          results: T::Array[[CommentParser::Segment, String]],
          appendix: T.nilable(String),
        ).returns(T::Boolean)
      end
      def deliver(segments, results, appendix: nil)
        if !@context.review_summary? && segments.size == 1 && segments.first&.command == Command::Ask.new && appendix.nil?
          reply(with_footer(T.must(results.first).last))
          # The reply doesn't rewrite the command comment, so the dispatcher's
          # ⏳ status line (only added inside Actions, where run_url is set)
          # must be cleared explicitly.
          @result_writer.write_raw(@context, @context.comment_body) if @context.run_url
        else
          @result_writer.write(@context, results, appendix: appendix)
        end
        results.none? { |_segment, text| text.to_s.start_with?("⚠️") }
      end

      # @return [String] the text with the run-link footer, when in Actions
      sig { params(text: String).returns(String) }
      def with_footer(text)
        footer = @result_writer.footer(@context.run_url)
        footer ? "#{text}\n\n#{footer}" : text
      end

      # @param text [String]
      # @return [void]
      sig { params(text: String).void }
      def reply(text)
        if @context.review_comment?
          @github.reply_to_review_comment(@context.owner_repo, @context.number, @context.comment_id, text)
        else
          @github.post_issue_comment(@context.owner_repo, @context.number, text)
        end
      end
    end
  end
end
