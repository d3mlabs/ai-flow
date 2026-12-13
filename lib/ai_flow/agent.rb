# typed: strict
# frozen_string_literal: true

require "bundler"
require "json"

module AiFlow
  # The one seam through which every command runs the Cursor agent (see the
  # ai-flow plan, Decision 4): it drives the `agent` CLI's ACP server
  # (`agent acp`, plans#33) on the self-hosted runner; an alternative
  # backend (e.g. the cloud REST API) would be a change here, not in the
  # four command scripts.
  #
  # Invocation details owned here: binary path (AI_FLOW_AGENT_BIN), model
  # resolution (repo config via RepoConfig, env override) and its catalog
  # handoff to the ACP session, working directory, prompt passing, the
  # permission-request policy (force allows, non-force rejects mutating
  # kinds — the tool gate's successor to the old --force flag), and
  # progress rendering from session updates. Runaway runs are bounded by
  # the workflow job's timeout-minutes, not here. ai-flow code carries no
  # model opinion of its own: per-repo policy lives in .github/ai-flow.yml
  # (see RepoConfig), and no policy means the CLI's account default.
  class Agent
    extend T::Sig

    class Error < StandardError; end

    # What each command actually ran on — every launch's selection, in
    # order, grouped by command. Keying a single selection per command let
    # a later launch erase an earlier one (#49: the promote pass overwrote
    # the drafting pass's name in the footer). Feeds the ResultWriter
    # footer's model note, which dedupes for display.
    #
    # @return [Hash{AiFlow::Command => Array<AiFlow::ModelSelection>}]
    sig { returns(T::Hash[Command, T::Array[ModelSelection]]) }
    attr_reader :models_used

    # Skill and rule reads observed in the event stream — the loop's own
    # telemetry (whether a learning actually gets consulted feeds later
    # retire decisions). Feeds the dispatcher's GITHUB_STEP_SUMMARY list.
    #
    # @return [Array<String>] deduped names, in first-read order
    sig { returns(T::Array[String]) }
    attr_reader :knowledge_applied

    # Boundary wants surfaced across this run's launches (plans#33):
    # declared WANTED lines extracted from final texts (and later, observed
    # denials). Feeds the dispatcher's step summary and the result panel.
    #
    # @return [Array<AiFlow::Denials::Want>] deduped, first-seen order
    sig { returns(T::Array[Denials::Want]) }
    attr_reader :wants

    # A read under one of these paths is knowledge consumption, not generic
    # file reading: on-demand skills (installed user-globally by dev) and a
    # project's Cursor rules (learnings-index.mdc, committed conventions).
    KNOWLEDGE_PATH_PATTERNS = T.let(
      [
        %r{\.cursor/skills/([^/]+)/},
        %r{\.cursor/rules/([^/]+)\.mdc\z},
      ].freeze,
      T::Array[Regexp],
    )

    # The ACP tool kinds a non-force pass may allow — reads of the world,
    # never changes to it. An allowlist, not a mutating-kinds blocklist:
    # a kind this list has never seen (protocol additions, "other") fails
    # closed and surfaces as a want instead of silently passing. force
    # passes allow everything — the boundary is the OS user, plans#26 —
    # same stance as the old --force flag.
    READONLY_TOOL_KINDS = T.let(%w[read search fetch think].freeze, T::Array[String])

    # The agent CLI's own failure, as it tells it: one `Error: <Class>:
    # <message>` line on the message channel, then a turn closed as if
    # complete (ai-flow#219: `Error: RetriableError: [unavailable] PING
    # timed out` after the backend connection dropped). Read off a turn's
    # last line only — the failure ends the turn — so an agent that quotes
    # such a line in the middle of an answer is not misread.
    class CliError < T::Struct
      extend T::Sig

      const :name, String
      const :message, String

      LINE = T.let(/\AError: (?<name>[A-Z]\w*Error): (?<message>.+)\z/, Regexp)

      # The CLI's word for a failure of its own channel to the backend —
      # the connection dropped, a ping timed out, a stream was cancelled —
      # as opposed to one about the request (auth, quota, a bad model).
      RETRIABLE = "RetriableError"

      class << self
        extend T::Sig

        # @param text [String] a turn's whole message text
        # @return [CliError, nil] the failure the turn ended on, if any
        sig { params(text: String).returns(T.nilable(CliError)) }
        def ending(text)
          match = LINE.match(text.strip.lines.last.to_s.strip)
          return nil unless match

          new(name: T.must(match[:name]), message: T.must(match[:message]))
        end
      end

      # @return [Boolean] whether the CLI itself calls this failure retriable
      sig { returns(T::Boolean) }
      def retriable?
        name == RETRIABLE
      end

      # @return [String] the line as the CLI printed it
      sig { returns(String) }
      def to_s
        "Error: #{name}: #{message}"
      end
    end

    # The wait before each resume of a turn the CLI ended on a retriable
    # error — the CLI's process and session outlive the error, so the turn
    # is prompted again in-session rather than the launch failed (#225).
    # A launch resumes as many times as the turn ends that way; the
    # workflow job's timeout-minutes is the bound (#227).
    RESUME_BACKOFF_SECONDS = 20

    # What separates one turn's text from the next in a launch's final
    # text, where a launch took more than one.
    TURN_SEPARATOR = "\n\n"

    # The CLI error lines this agent's launches resumed from, in order —
    # one per resume. Feeds the ResultWriter footer's count, so a flaky
    # host is seen per run.
    #
    # @return [Array<String>]
    sig { returns(T::Array[String]) }
    attr_reader :transport_resumes

    # @param executor [AiFlow::Executor]
    # @param path [String] the PATH a bare agent-CLI name resolves through
    #   (the dispatcher's own, by default) — see #binary
    # @param sleeper [#call] what waits `seconds` before a resume —
    #   Kernel#sleep, injectable for tests
    sig do
      params(
        executor: Executor,
        path: String,
        sleeper: T.proc.params(seconds: Integer).void,
      ).void
    end
    def initialize(executor: Executor.new, path: ENV.fetch("PATH", ""), sleeper: ->(seconds) { sleep(seconds) })
      @executor = executor
      @path = path
      @sleeper = sleeper
      @models_used = T.let({}, T::Hash[Command, T::Array[ModelSelection]])
      @knowledge_applied = T.let([], T::Array[String])
      @wants = T.let([], T::Array[Denials::Want])
      @transport_resumes = T.let([], T::Array[String])
      @mcp_policy_applied = T.let([], T::Array[String])
      # The log line last printed per toolCallId — the enriched-title and
      # outcome lines key on it (see render_update).
      @tool_titles = T.let({}, T::Hash[String, String])
    end

    # Run the agent to completion over ACP and return its final answer text.
    #
    # The CLI runs as an ACP server (`agent acp`, JSON-RPC over stdio) and
    # every session update prints as a concise progress line the moment it
    # arrives — the Actions run page live-streams a running step's stdout,
    # so this is what makes "follow the run" worth following.
    #
    # @param prompt [String]
    # @param workdir [String] repo checkout the agent works in
    # @param command [AiFlow::Command] the policy the pass runs under
    # @param force [Boolean] answer permission requests with allow (used by
    #   /edit-on-PR and /build, which work in disposable worktrees); a
    #   non-force pass rejects mutating tool kinds per request
    # @param policy_root [String] the checkout whose .github/ai-flow.yml
    #   governs the pass — the workdir unless the pass executes on behalf of
    #   another repo's request (a /learn promote pass runs in the knowledge
    #   clone under the source repo's policy, #49)
    # @return [String] the agent's result text
    # @raise [Error] when the agent fails
    sig do
      params(
        prompt: String,
        workdir: String,
        command: Command,
        force: T::Boolean,
        policy_root: String,
      ).returns(String)
    end
    def launch(prompt:, workdir:, command:, force: false, policy_root: workdir)
      selection = model_for(command, policy_root)
      (@models_used[command] ||= []) << selection
      # Display names speak the comment vocabulary, so they come from the
      # parser's table.
      word = CommentParser.word_for(command)
      # Ungrouped so the effective model is scannable on the run page next
      # to the config printout from the Log versions step.
      $stdout.puts "ai-flow model (/#{word}): #{log_label(selection)}"
      apply_mcp_policy(workdir, policy_root)
      # The handle crosses into the session via the ACP catalog — the
      # global --model flag does not apply to ACP sessions.
      handle = case selection
               when ModelSelection::Named then selection.handle
               when ModelSelection::AccountDefault then nil
               else T.absurd(selection)
               end

      # The denial-surfacing contract (plans#33) rides every isolated
      # launch here — the one seam all commands cross — so no command can
      # forget it and non-split hosts see zero prompt change.
      contract = Denials.prompt_contract(@executor.isolation)
      prompt = "#{prompt}\n\n#{contract}" unless contract.empty?

      log_group("ai-flow agent prompt (/#{word})", prompt)
      $stdout.puts "ai-flow agent token (/#{word}): read-only, installation-wide (plans#25)"
      $stdout.puts "ai-flow agent spawn (/#{word}): #{spawn_label(@executor.isolation)} transport=acp"
      chunks = T.let([], T::Array[String])
      # Every tool the turn reached for (a tool_call update or a permission
      # request), by title — the evidence a pass did work (see below).
      tools = T.let([], T::Array[String])
      stop_reason = T.let(nil, T.nilable(String))
      protocol_error = T.let(nil, T.nilable(AcpClient::ProtocolError))
      # The env: overlay wins over the executor's default auth injection, so
      # this is what replaces the dispatcher's full-permission token with the
      # read-only one for the agent subprocess.
      agent_env = @executor.agent_auth_env
      err, _ok, exit_status = @executor.duplex(binary, "acp", chdir: workdir, env: agent_env, isolate: true) do |to_agent, from_agent|
        client = AcpClient.new(
          input: from_agent,
          output: to_agent,
          on_update: ->(params) { render_update(word, params, chunks, tools) },
          on_permission: ->(params) { decide_permission(word, params, force, tools) },
        )
        begin
          stop_reason = client.run(prompt: prompt, cwd: workdir, model: handle)
          stop_reason = resume_transport_errors(word, client, chunks, stop_reason)
        rescue AcpClient::ProtocolError => e
          # Captured, not raised: the transport must still close down and
          # surface its stderr before the failure story is told.
          protocol_error = e
        end
      end

      # The updates already scrolled by live, so the post-hoc groups carry
      # only the prompt (above), the final text, and any stderr.
      final_text = chunks.join
      log_group("ai-flow agent final result (/#{word})", final_text)
      # Declared wants come out of the text before anything downstream
      # parses it, so segment blocks and FIRED: lines never carry them.
      declared, final_text = Denials.extract_declared(final_text)
      declared.each { |want| record_want(word, want) }
      log_group("ai-flow agent stderr (/#{word})", err) unless err.strip.empty?
      raise Error, cli_not_found_message if cli_not_found?(err, protocol_error)

      if protocol_error
        # A spawn that died before it spoke is told by what it printed
        # (the protocol error quotes the stream's noise) and its exit
        # status; stderr where there was any.
        detail = [
          protocol_error.message,
          err.strip.empty? ? nil : "stderr: #{err.strip}",
          exit_status.nil? ? nil : "exit #{exit_status}",
        ].compact.join("; ")
        raise Error, "agent run failed: #{detail}"
      end
      # A completed turn is the success criterion; transport exit noise
      # after end_turn (e.g. a lingering server the reap killed) is logged
      # above but not fatal.
      unless stop_reason == "end_turn"
        detail = err.strip.empty? ? final_text.strip : err.strip
        detail = "see the streamed agent log above" if detail.empty?
        raise Error, "agent run failed (stop: #{stop_reason || "none"}): #{detail}"
      end
      # The CLI reports its own failure as prose and still closes the turn
      # normally, so the stop reason does not see it — the text does.
      cli_error = CliError.ending(final_text)
      raise Error, "agent run failed: the agent CLI reported an error — #{cli_error}" if cli_error
      # A pass permitted to change the checkout that never reached for a
      # tool changed nothing: the turn was an answer where work was asked —
      # a plan or quota refusal, an auth error told as prose, a question
      # asked back — whatever the text says (dev#860: "Upgrade your plan to
      # continue" was taken as a resolved rebase and committed with its
      # markers). A non-force pass answers in text and may need no tool.
      if force && tools.empty?
        detail = final_text.strip
        detail = "see the streamed agent log above" if detail.empty?
        raise Error, "agent run made no tool call on a pass meant to change the checkout — an answer, not work: #{detail}"
      end

      final_text
    end

    # Model precedence: AI_FLOW_MODEL env (ops escape hatch on the runner
    # box) > models.<command> > models.default (both from the repo's
    # .github/ai-flow.yml) > AccountDefault. Absence exists inside the
    # chain (config keys are optional) but dies at this return: callers
    # always receive a ModelSelection, never nil. Public and pure: the
    # dispatcher calls it pre-launch to predict the model for the ⏳
    # status line.
    #
    # @param command [AiFlow::Command]
    # @param workdir [String]
    # @return [AiFlow::ModelSelection]
    sig { params(command: Command, workdir: String).returns(ModelSelection) }
    def model_for(command, workdir)
      config = RepoConfig.load(workdir)
      env_selection || config.models[command] || config.default_model || ModelSelection::AccountDefault.new
    end

    private

    # Resume a turn the CLI ended on a retriable error, for as long as it
    # keeps ending that way: the turn closed normally, so the stop reason
    # is end_turn and the text ends on the CLI's line; the session still
    # holds the conversation and the checkout holds the edits, so a fresh
    # prompt into the same session picks the work up where the transport
    # dropped it. Any other ending — a completed turn, another stop
    # reason, a failure the CLI does not call retriable — is handed back
    # for #launch to judge.
    #
    # @param word [String] the command word, for the log line
    # @param client [AiFlow::AcpClient] the open session
    # @param chunks [Array<String>] the launch's message-text accumulator;
    #   a turn's text is what it appended
    # @param stop_reason [String] the first turn's stopReason
    # @return [String] the last turn's stopReason
    # @raise [AcpClient::ProtocolError] a resumed turn broke the protocol
    sig do
      params(
        word: String,
        client: AcpClient,
        chunks: T::Array[String],
        stop_reason: String,
      ).returns(String)
    end
    def resume_transport_errors(word, client, chunks, stop_reason)
      turn_start = 0
      while stop_reason == "end_turn"
        failure = CliError.ending(chunks.drop(turn_start).join)
        break unless failure&.retriable?

        @transport_resumes << failure.to_s
        $stdout.puts "[/#{word}] transport error (#{failure}) — resuming the turn in-session " \
                     "(resume #{@transport_resumes.length}) in #{RESUME_BACKOFF_SECONDS}s"
        @sleeper.call(RESUME_BACKOFF_SECONDS)
        # Turns are paragraphs of the final text: the error line stays
        # where it fell, and the resumed turn's text does not run into it.
        chunks << TURN_SEPARATOR
        turn_start = chunks.length
        stop_reason = client.turn(prompt: resume_prompt(failure))
      end
      stop_reason
    end

    # @param failure [CliError] the line the previous turn ended on
    # @return [String] the prompt that resumes the work
    sig { params(failure: CliError).returns(String) }
    def resume_prompt(failure)
      <<~PROMPT
        Your previous turn ended on the agent CLI's own transport error, not on a decision of yours:

        #{failure}

        The workspace is as you left it. Continue the task from where you stopped; do not start over or redo work that is already on disk.
      PROMPT
    end

    # MCP policy for the pass (issue #11): enumerate the servers the CLI
    # sees from the workdir (the project's .cursor/mcp.json merged with
    # the spawn user's global config) and converge each onto the repo's
    # allowlist. `mcp enable` IS the approval ("add to the local approved
    # list"), and approval state lives per user + per project slug — so
    # every command here runs under the same isolation seam as the agent
    # spawn itself (same sudo user, same workdir), or the approval would
    # land on the wrong identity. Gated on the policy root declaring an
    # mcp: section (see RepoConfig#mcp_configured?); failures warn and
    # proceed — the pass still runs, the agent just lacks the tools — and
    # the outcome memoizes per workdir so multi-launch passes converge
    # once.
    #
    # @param workdir [String] the checkout the agent will spawn in
    # @param policy_root [String] the checkout whose ai-flow.yml governs
    # @return [void]
    sig { params(workdir: String, policy_root: String).void }
    def apply_mcp_policy(workdir, policy_root)
      return if @mcp_policy_applied.include?(workdir)

      config = RepoConfig.load(policy_root)
      return unless config.mcp_configured?

      @mcp_policy_applied << workdir
      allow = config.mcp_allowlist
      mcp_servers(workdir).each do |name|
        action = allow.include?(name) ? "enable" : "disable"
        _err, ok = @executor.stream(binary, "mcp", action, name, chdir: workdir, isolate: true) { |_line| }
        $stdout.puts "ai-flow mcp policy: #{action} #{name}#{ok ? "" : " failed — proceeding without it"}"
      end
    end

    # The configured MCP server names visible from the workdir, via
    # `agent mcp list` ("name: status" per line — status text may itself
    # carry colons, e.g. "Error: Connection failed", so only the first
    # split counts). A failed list warns and yields [] — never a failed
    # run.
    #
    # @param workdir [String]
    # @return [Array<String>]
    sig { params(workdir: String).returns(T::Array[String]) }
    def mcp_servers(workdir)
      names = T.let([], T::Array[String])
      err, ok = @executor.stream(binary, "mcp", "list", chdir: workdir, isolate: true) do |line|
        next unless line.include?(":")

        name = T.must(line.split(":", 2).first).strip
        names << name unless name.empty?
      end
      return names if ok

      $stdout.puts "ai-flow mcp policy: mcp list failed (#{err.strip.lines.first&.strip}) — proceeding without policy"
      []
    end

    # The AI_FLOW_MODEL override coerced at its boundary: blank is unset.
    #
    # @return [AiFlow::ModelSelection::Named, nil]
    sig { returns(T.nilable(ModelSelection::Named)) }
    def env_selection
      handle = ENV["AI_FLOW_MODEL"].to_s.strip
      handle.empty? ? nil : ModelSelection::Named.new(handle)
    end

    # This boundary's rendering of a selection — the run-log vocabulary.
    #
    # @param selection [AiFlow::ModelSelection]
    # @return [String]
    sig { params(selection: ModelSelection).returns(String) }
    def log_label(selection)
      case selection
      when ModelSelection::Named then selection.handle
      when ModelSelection::AccountDefault then "(CLI account default)"
      else T.absurd(selection)
      end
    end

    # One concise progress line per session update, printed as it arrives.
    # Unknown update kinds print nothing (protocol additions must never
    # break a run). The `[/word]` prefix names the policy the pass runs
    # under — a batch is a single pass (as /edit when any edit is present),
    # and /build --split runs one /build pass per sub-issue.
    #
    # Message chunks accumulate silently (they are stream fragments, not
    # lines; the final-result log group carries the whole text) — tool
    # calls are the live progress signal.
    #
    # @param word [String] the command's comment word, for the line prefix
    # @param params [Hash] a session/update notification's params
    # @param chunks [Array<String>] accumulator for the final answer text
    # @param tools [Array<String>] accumulator for the tools the turn reached for
    sig do
      params(
        word: String,
        params: T::Hash[String, T.untyped],
        chunks: T::Array[String],
        tools: T::Array[String],
      ).void
    end
    def render_update(word, params, chunks, tools)
      update = T.let(params["update"] || {}, T::Hash[String, T.untyped])
      case update["sessionUpdate"]
      when "agent_message_chunk"
        text = update.dig("content", "text").to_s
        chunks << text unless text.empty?
      when "tool_call"
        tools << update["title"].to_s
        knowledge = knowledge_name(update)
        if knowledge
          @knowledge_applied << knowledge unless @knowledge_applied.include?(knowledge)
          $stdout.puts "[/#{word}] knowledge: #{knowledge}"
        else
          summary = tool_summary(update)
          @tool_titles[update["toolCallId"].to_s] = summary
          $stdout.puts "[/#{word}] → #{summary}"
        end
      when "tool_call_update"
        render_tool_progress(word, update)
        # The observed denial channel (plans#33): a permission wall in a
        # tool's output surfaces even when the agent doesn't declare it.
        update_texts(update).each do |text|
          Denials.observed_in(text).each { |want| record_want(word, want) }
        end
      end
    end

    # The two log lines a tool call earns after its first (ai-flow#109).
    # cursor-agent emits Edit/grep/Find tool_calls before their arguments
    # have streamed — bare title, empty rawInput — and the composed title
    # ("Edit `path`", "grep \"pattern\"") on a later update: that title
    # gets its own arrow line, so the log names the file or query without
    # ai-flow composing anything from rawInput. A completion with a
    # countable rawOutput (search totals, a shell exit code) gets an
    # outcome line; reads and edits, whose output is file text, get none.
    #
    # @param word [String] the command word, for the log line
    # @param update [Hash] a tool_call_update payload
    # @return [void]
    sig { params(word: String, update: T::Hash[String, T.untyped]).void }
    def render_tool_progress(word, update)
      id = update["toolCallId"].to_s
      title = update["title"].to_s
      if !title.empty? && @tool_titles[id] != truncate(title)
        @tool_titles[id] = truncate(title)
        $stdout.puts "[/#{word}] → #{@tool_titles[id]}"
      end
      return unless update["status"] == "completed"

      outcome = tool_outcome(update["rawOutput"])
      $stdout.puts "[/#{word}] ✓ #{@tool_titles.fetch(id, "tool call")} → #{outcome}" if outcome
    end

    # @param raw [Object] a completed tool_call_update's rawOutput
    # @return [String, nil] the countable outcome, nil when the output
    #   carries none (file contents, diffs, unknown shapes)
    sig { params(raw: T.untyped).returns(T.nilable(String)) }
    def tool_outcome(raw)
      return nil unless raw.is_a?(Hash)

      if raw.key?("exitCode") then "exit #{raw["exitCode"]}"
      elsif raw.key?("totalMatches") then "#{raw["totalMatches"]} matches"
      elsif raw.key?("totalFiles") then "#{raw["totalFiles"]} files"
      end
    end

    # One want per subject, whatever the channel mix: a declared want (the
    # agent's own articulate reason) replaces an observed pattern-match on
    # the same subject; anything else first-seen wins.
    #
    # @param word [String] the command word, for the log line
    # @param want [AiFlow::Denials::Want]
    # @return [void]
    sig { params(word: String, want: Denials::Want).void }
    def record_want(word, want)
      existing = @wants.find { |seen| seen.subject == want.subject }
      if existing
        return unless want.channel == :declared && existing.channel == :observed

        @wants.delete(existing)
      end
      @wants << want
      $stdout.puts "[/#{word}] wanted (#{want.channel}): #{want.subject}"
    end

    # The text bodies of a tool_call_update worth scanning for denials: the
    # spec's content-block wrapper (one level deep) and the live CLI's
    # rawOutput stdout/stderr (cursor-agent 2026.08.11 sends denials there
    # — probed 2026-09-12, a manual run the content-block-only reader
    # missed). The stdout of a command that exited 0 is left out: it hit
    # no wall, and what it printed is as likely a grep over source that
    # mentions EPERM as anything else. Its stderr still counts — a denial
    # upstream of a pipe exits with the pipe's last status.
    #
    # @param update [Hash] a tool_call_update payload
    # @return [Array<String>]
    sig { params(update: T::Hash[String, T.untyped]).returns(T::Array[String]) }
    def update_texts(update)
      texts = T.let([], T::Array[String])
      content = update["content"]
      if content.is_a?(Array)
        content.each do |item|
          next unless item.is_a?(Hash)

          inner = item["content"]
          text = inner.is_a?(Hash) ? inner["text"] : item["text"]
          texts << text.to_s unless text.to_s.empty?
        end
      end
      raw = update["rawOutput"]
      if raw.is_a?(Hash)
        keys = raw["exitCode"] == 0 ? %w[stderr output] : %w[stdout stderr output]
        keys.each do |key|
          value = raw[key]
          texts << value if value.is_a?(String) && !value.empty?
        end
      end
      texts
    end

    # The knowledge name when the update is a file read under a skill or
    # rule path: the skill's slug (its directory) or the rule's basename.
    #
    # @param update [Hash] a tool_call update payload
    # @return [String, nil] nil for every other tool call
    sig { params(update: T::Hash[String, T.untyped]).returns(T.nilable(String)) }
    def knowledge_name(update)
      return nil unless update["kind"].to_s == "read"

      path = tool_path(update)
      KNOWLEDGE_PATH_PATTERNS.each do |pattern|
        match = pattern.match(path)
        return match[1] if match
      end
      nil
    end

    # The path a tool call touches: the first location, or the rawInput
    # path when locations are absent.
    #
    # @param update [Hash] a tool_call / tool_call_update payload
    # @return [String] "" when the update carries no path
    sig { params(update: T::Hash[String, T.untyped]).returns(String) }
    def tool_path(update)
      update.dig("locations", 0, "path").to_s.then do |located|
        located.empty? ? update.dig("rawInput", "path").to_s : located
      end
    end

    # The tool call's own title ("Read file …", "$ rake test"), the kind as
    # fallback — ACP titles are already human-composed.
    #
    # @param update [Hash] a tool_call update payload
    # @return [String]
    sig { params(update: T::Hash[String, T.untyped]).returns(String) }
    def tool_summary(update)
      title = update["title"].to_s
      return truncate(title) unless title.empty?

      kind = update["kind"].to_s
      kind.empty? ? "tool call" : kind
    end

    # The permission-request policy (plans#33, decision 2): force passes
    # allow everything — the boundary is the OS user, not the tool gate,
    # exactly like the old --force flag; non-force passes allow only the
    # read-only kinds and reject the rest (unknown kinds fail closed).
    #
    # @param word [String] the command word, for the log line
    # @param params [Hash] the session/request_permission params
    # @param force [Boolean]
    # @param tools [Array<String>] accumulator for the tools the turn reached for
    # @return [Symbol] :allow or :reject
    sig do
      params(
        word: String,
        params: T::Hash[String, T.untyped],
        force: T::Boolean,
        tools: T::Array[String],
      ).returns(Symbol)
    end
    def decide_permission(word, params, force, tools)
      kind = params.dig("toolCall", "kind").to_s
      title = params.dig("toolCall", "title").to_s
      tools << title
      if force || READONLY_TOOL_KINDS.include?(kind)
        $stdout.puts "[/#{word}] permission: allow #{kind.empty? ? "tool" : kind} (#{truncate(title)})"
        :allow
      else
        $stdout.puts "[/#{word}] permission: reject #{kind} (#{truncate(title)}) — non-force pass"
        # Deny-with-context is a natural WANTED carrier (plans#33,
        # decision 2): the request names exactly what was blocked.
        record_want(word, Denials::Want.new(
          subject: title.empty? ? kind : title,
          reason: "permission request rejected (non-force pass)",
          channel: :observed,
        ))
        :reject
      end
    end

    # @param text [String]
    # @return [String] at most ~120 chars, ellipsized
    sig { params(text: String, max: Integer).returns(String) }
    def truncate(text, max = 120)
      text.length > max ? "#{text[0, max - 1]}…" : text
    end

    # How a spawn says the agent binary was not there: the host-user
    # spawn's popen3 ENOENT (on stderr), or docker's OCI runtime failing
    # to start the command inside the container — on stdout, which the
    # protocol error quotes.
    CLI_NOT_FOUND = T.let(["No such file", "executable file not found"].freeze, T::Array[String])

    # @param err [String] the spawn's stderr
    # @param protocol_error [AcpClient::ProtocolError, nil]
    # @return [Boolean] whether the spawn said the agent binary was not there
    sig { params(err: String, protocol_error: T.nilable(AcpClient::ProtocolError)).returns(T::Boolean) }
    def cli_not_found?(err, protocol_error)
      said = [err, protocol_error&.message].compact
      CLI_NOT_FOUND.any? { |phrase| said.any? { |text| text.include?(phrase) } }
    end

    # Where the CLI was looked for and what puts it there, by strategy:
    # the container's PATH is the checkout's lock, which an ai-flow pin
    # fills (ai-flow#221); a host's is the operator's to install.
    #
    # @return [String]
    sig { returns(String) }
    def cli_not_found_message
      case @executor.isolation
      when AgentIsolation::Container
        "agent CLI not found in the project's container: its PATH holds no `#{binary}`. The checkout's lock " \
          "brings the CLI (the cursor-cli cask, which an ai-flow pin exports); `dev up` in the container installs it"
      else
        "agent CLI not found — install the Cursor agent CLI on this runner"
      end
    end

    # The run log's word for who executed the pass: the strategy's
    # identity (names, never values — the prefix itself prints as the
    # spawn runs), or the dispatcher when isolation is off.
    #
    # @param posture [AiFlow::AgentIsolation, nil]
    # @return [String]
    sig { params(posture: T.nilable(AgentIsolation)).returns(String) }
    def spawn_label(posture)
      case posture
      when nil then "user=(dispatcher)"
      when AgentIsolation::HostUser then "user=#{posture.user} (plans#26)"
      when AgentIsolation::Container then "container (plans#61)"
      else T.absurd(posture)
      end
    end

    # @param title [String]
    # @param content [String]
    # @return [void]
    sig { params(title: String, content: String).void }
    def log_group(title, content)
      $stdout.puts "::group::#{title}"
      $stdout.puts content
      $stdout.puts "::endgroup::"
    end

    # The agent CLI to spawn: `cursor-agent`, the one binary the cursor-cli
    # cask installs (a fresh runner slot has nothing else on its PATH —
    # #118), unless AI_FLOW_AGENT_BIN names another. A bare name is
    # resolved through the dispatcher's PATH here when the spawn strategy
    # cannot resolve it itself (AgentIsolation#resolves_bare_binary?): sudo
    # looks the command up through sudoers' secure_path, not the caller's
    # PATH — on a Linux host whose CLI lives under a Linuxbrew prefix that
    # is `sudo: 'cursor-agent': command not found` (#138). Inside the
    # project's container the name stays bare: the container's own PATH
    # holds the CLI, and a host path may not exist there (plans#61). A
    # name no PATH entry holds stays bare so the spawn's own error names it.
    #
    # @return [String]
    sig { returns(String) }
    def binary
      name = ENV.fetch("AI_FLOW_AGENT_BIN", "cursor-agent")
      return name if name.include?(File::SEPARATOR)
      return name if @executor.isolation&.resolves_bare_binary?

      found = @path.split(File::PATH_SEPARATOR).map { |dir| File.join(dir, name) }
        .find { |candidate| File.file?(candidate) && File.executable?(candidate) }
      found || name
    end
  end
end
