# typed: strict
# frozen_string_literal: true

module AiFlow
  # Routes a parsed comment to its command. The workflow-level filter already
  # dropped non-command comments (no billed no-op runs); this re-checks
  # everything server-side state depends on: parseability, the permission
  # gate, and batch validity. Failures are reported on the comment itself.
  class Dispatcher
    extend T::Sig

    # @param context [AiFlow::Context]
    # @param workdir [String] the job's repo checkout
    # @param prefix [String] configured command prefix ("" by default)
    # @param github [AiFlow::GitHub]
    # @param agent [AiFlow::Agent]
    # @param executor [AiFlow::Executor]
    # @param host_posture [AiFlow::HostPosture] the host's posture as the
    #   job found it; drift lands in the command's reply (ai-flow#140)
    # @param summary_path [String, nil] the job summary file
    #   (GITHUB_STEP_SUMMARY); nil outside a job
    sig do
      params(
        context: Context,
        workdir: String,
        prefix: String,
        executor: Executor,
        github: GitHub,
        agent: Agent,
        host_posture: HostPosture,
        summary_path: T.nilable(String),
      ).void
    end
    def initialize(context:, workdir:, prefix: "", executor: Executor.new,
                   github: GitHub.new(executor: executor), agent: Agent.new(executor: executor),
                   host_posture: HostPosture.from_env({}), summary_path: nil)
      @context = context
      @workdir = workdir
      @prefix = prefix
      @executor = executor
      @github = github
      @agent = agent
      @summary_path = summary_path
      # One read per job, shared by the passes that inject it and the panel
      # that reports a failed read (dev#860).
      @org_invariants = T.let(OrgInvariants.new(executor: executor), OrgInvariants)
      @result_writer = T.let(
        ResultWriter.new(github: github, agent: agent, host_posture: host_posture, org_invariants: @org_invariants),
        ResultWriter,
      )
      @provisioner = T.let(WorkspaceProvisioner.new(executor: executor), WorkspaceProvisioner)
    end

    # The exit decision belongs to the caller (Cli::Dispatch), which may
    # run several dispatches in one job — the review-unit expansion
    # (ReviewUnit) must reach every comment even when an earlier one failed.
    #
    # @return [Boolean] whether this context's command(s) fully succeeded —
    #   clean no-ops (no command, unauthorized author) count as success
    sig { returns(T::Boolean) }
    def run
      unless authorized?
        warn "ai-flow: comment author is #{@context.author_association} — not authorized, ignoring."
        return true
      end

      segments = CommentParser.new(prefix: @prefix).parse(@context.comment_body)
      return true if segments.empty?

      acknowledge
      announce_running(segments)
      succeeded = route(segments)
      append_knowledge_summary
      append_wants_summary
      return true if succeeded

      # Soft failure: the per-segment ⚠️ is already on the comment; the run
      # itself must still go red so a failed command is visible from Actions.
      warn "ai-flow: one or more segments failed — see the command comment."
      false
    rescue CommentParser::ParseError, GitHub::Error, Agent::Error, RepoConfig::Error,
           WorkspaceProvisioner::ProvisionError, PlanGraphReader::ReadError,
           Commands::PlanBuild::Error, Commands::Split::Error => e
      report_failure(segments, e)
      false
    end

    private

    # The payload's author_association is the cheap first gate, but
    # review-comment payloads under-report it (an org MEMBER can arrive as
    # CONTRIBUTOR), so a miss falls back to the collaborator-permission API —
    # the authoritative answer. A failed lookup denies (fail closed).
    #
    # @return [Boolean]
    sig { returns(T::Boolean) }
    def authorized?
      return true if @context.authorized?

      login = @context.commenter_login
      return false unless login

      permission = @github.collaborator_permission(@context.owner_repo, login)
      %w[admin write].include?(permission)
    rescue GitHub::Error
      false
    end

    # 👀 while running — acknowledgement is a reaction, never a status
    # comment. Review summaries have no reactions API at all, so their
    # acknowledgment is the review panel's ⏳ comment (announce_running).
    #
    # @return [void]
    sig { void }
    def acknowledge
      return if @context.review_summary?

      @github.react_to_comment(
        @context.owner_repo, @context.comment_id, "eyes",
        review_comment: @context.review_comment?,
      )
    rescue GitHub::Error
      # A failed reaction must not block the command.
    end

    # Temporary "follow along" link on the command comment, carrying the
    # model(s) the run is about to use — a pre-launch prediction through the
    # same resolution chain as the launch itself, so it can't drift from
    # what the footer later reports. Every final render starts from the
    # payload body, so this line vanishes when the results land (the run
    # link persists as the ResultWriter footer); the standalone-/ask reply
    # path reverts it explicitly. Placed after the exact parse, so prose
    # mentions never get it. Where the line lands (in-place edit vs the
    # review panel) is the writer's concern.
    #
    # @param segments [Array<CommentParser::Segment>]
    # @return [void]
    sig { params(segments: T::Array[CommentParser::Segment]).void }
    def announce_running(segments)
      url = @context.run_url
      return unless url

      status = [ResultWriter.running_line(url), ResultWriter.models_note(predicted_models(segments))]
      @result_writer.announce(@context, status.compact.join(" · "))
    rescue GitHub::Error
      # A failed status line must not block the command.
    end

    # @param segments [Array<CommentParser::Segment>]
    # @return [Hash{AiFlow::Command => Array<AiFlow::ModelSelection>}] the
    #   effective command => its selection (same shape as Agent#models_used,
    #   which will hold exactly this entry after the pass); empty for a
    #   command that runs no agent of its own (`/build` on an issue and
    #   `/split` are dev's — its node passes resolve their own models)
    sig { params(segments: T::Array[CommentParser::Segment]).returns(T::Hash[Command, T::Array[ModelSelection]]) }
    def predicted_models(segments)
      command = effective_command(segments)
      return {} if command == Command::Split.new || (command == Command::Build.new && !@context.pull_request?)

      { command => [@agent.model_for(command, @workdir)] }
    end

    # The command the job will actually launch under, mirroring #route: a
    # batch is one agent pass, run under the /edit policy when any edit is
    # present; every lifecycle command (/split, /build, /learn) is a
    # comment's only command and launches under its own policy.
    #
    # @param segments [Array<CommentParser::Segment>]
    # @return [AiFlow::Command]
    sig { params(segments: T::Array[CommentParser::Segment]).returns(Command) }
    def effective_command(segments)
      if segments.all? { |segment| CommentParser::BATCHABLE_COMMANDS.include?(segment.command) }
        segments.any? { |segment| segment.command == Command::Edit.new } ? Command::Edit.new : Command::Ask.new
      else
        T.must(segments.first).command
      end
    end

    # @return [Boolean] whether the command(s) fully succeeded — only batches
    #   have per-segment soft failures; the other commands raise on failure.
    sig { params(segments: T::Array[CommentParser::Segment]).returns(T::Boolean) }
    def route(segments)
      # The parser guarantees comment shape — batchable commands may share a
      # comment (the whole comment batches as one pass) and lifecycle
      # commands arrive alone — so the first segment's command routes the
      # comment. Exhaustive over the sealed hierarchy: a new command fails
      # srb here until routed.
      segment = T.must(segments.first)
      case (command = segment.command)
      when Command::Ask, Command::Edit
        return batch.run(segments)
      when Command::Split
        split.run(segment)
      when Command::Learn
        learn.run(segment)
      when Command::Build
        # A PR is iterated here; an issue — a plan or a node — is built by
        # dev, and PlanBuild is the surface over its stream.
        @context.pull_request? ? build.run(segment) : plan_build.run(segment)
      else
        T.absurd(command)
      end
      true
    end

    # @return [Commands::Batch]
    sig { returns(Commands::Batch) }
    def batch
      Commands::Batch.new(
        context: @context, github: @github, agent: @agent,
        rich_diff: RichDiff.new(executor: @executor),
        result_writer: @result_writer, workdir: @workdir, provisioner: @provisioner, checks: plan_checks,
      )
    end

    # @return [Commands::Split]
    sig { returns(Commands::Split) }
    def split
      Commands::Split.new(
        context: @context, github: @github, result_writer: @result_writer, executor: @executor, workdir: @workdir,
        checks: plan_checks,
      )
    end

    # @return [Commands::PlanBuild]
    sig { returns(Commands::PlanBuild) }
    def plan_build
      Commands::PlanBuild.new(
        context: @context, github: @github, result_writer: @result_writer, executor: @executor,
        workdir: @workdir, summary_path: @summary_path,
      )
    end

    # @return [AiFlow::PlanChecks] the `graph --check` rendering `/edit`
    #   and `/split` end on
    sig { returns(PlanChecks) }
    def plan_checks
      PlanChecks.new(
        reader: PlanGraphReader.new(executor: @executor, workdir: @workdir), summary_path: @summary_path,
      )
    end

    # @return [Commands::Build]
    sig { returns(Commands::Build) }
    def build
      Commands::Build.new(
        context: @context, github: @github, agent: @agent, executor: @executor,
        result_writer: @result_writer, workdir: @workdir, prefix: @prefix, provisioner: @provisioner,
        org_invariants: @org_invariants,
      )
    end

    # @return [Commands::Learn]
    sig { returns(Commands::Learn) }
    def learn
      Commands::Learn.new(
        context: @context, github: @github, agent: @agent, executor: @executor,
        result_writer: @result_writer, workdir: @workdir, prefix: @prefix, provisioner: @provisioner,
        org_invariants: @org_invariants,
      )
    end

    # The deduped "knowledge applied" list, appended to the run page's step
    # summary (GITHUB_STEP_SUMMARY renders at the top of the run page). The
    # loop's own telemetry: seeing whether a learning actually gets consulted
    # feeds later retire decisions. Run-page only — deliberately kept off the
    # ⚙️ result footer to avoid cluttering the comment panel.
    #
    # @return [void]
    sig { void }
    def append_knowledge_summary
      path = ENV["GITHUB_STEP_SUMMARY"].to_s
      return if path.empty?

      names = @agent.knowledge_applied
      return if names.empty?

      File.open(path, "a") do |file|
        file.puts("### Knowledge applied")
        file.puts
        names.each { |name| file.puts("- #{name}") }
      end
    end

    # Boundary wants (plans#33) on the run page, each with its
    # triage-ladder resolution — the human's review queue for permission
    # boundaries the agent hit. Renders on the comment panel too (see
    # ResultWriter); the run page copy survives comment edits.
    #
    # @return [void]
    sig { void }
    def append_wants_summary
      path = ENV["GITHUB_STEP_SUMMARY"].to_s
      return if path.empty?

      wants = @agent.wants
      return if wants.empty?

      File.open(path, "a") do |file|
        file.puts("### Boundary wants")
        file.puts
        Denials.render(wants).each { |line| file.puts(line) }
      end
    end

    # Failures land on the command comment too (in place when we know the
    # segments, as a note otherwise) — never silent, never a separate thread.
    #
    # @param segments [Array<CommentParser::Segment>, nil] nil when parsing
    #   itself failed
    # @param error [StandardError]
    # @return [void]
    sig { params(segments: T.nilable(T::Array[CommentParser::Segment]), error: StandardError).void }
    def report_failure(segments, error)
      message = "⚠️ **ai-flow failed:** #{error.message}"
      first_segment = segments&.first
      if first_segment
        @result_writer.write(@context, [[first_segment, message]])
      else
        footer = @result_writer.footer(@context.run_url)
        message = "#{message}\n\n#{footer}" if footer
        @github.post_issue_comment(@context.owner_repo, @context.number, message)
      end
      warn "ai-flow: #{error.class}: #{error.message}"
    end
  end
end
