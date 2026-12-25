# typed: strict
# frozen_string_literal: true

require "json"
require "fileutils"

module AiFlow
  # The one seam through which every command runs an agent (see the ai-flow
  # plan, Decision 4, and plans#104's `Dev::Agent` decision): a launch is
  # `dev agent run <prompt-file> --cwd <checkout> --json`, and this class
  # is a view over the NDJSON stream that verb passes through — the
  # `session/update` notifications rendered as the run log's progress
  # lines, knowledge reads and boundary wants collected from them, the
  # resolved model and the transport resumes read off dev's own events.
  # Nothing of the launch itself is here: the ACP client, the provider and
  # its install line, the permission policy and the transport-error resume
  # are dev's (`Dev::Agent`), configured by the deployment and the
  # checkout's `dev.yml`, so ai-flow names no vendor and reads no vendor
  # config.
  #
  # What stays ai-flow's is what the surface knows: which command the pass
  # runs under and the model its repo policy names for it (`models.<command>`
  # in .github/ai-flow.yml, passed as `--model`; see RepoConfig), whether
  # the pass may change the checkout (`--force`), the isolation posture the
  # spawn runs under (Executor), and the rendering. Runaway runs are
  # bounded by the workflow job's timeout-minutes, not here.
  class Agent
    extend T::Sig

    class Error < StandardError; end

    # The dev on this runner has no `dev agent run`: ai-flow delegates
    # every launch to it and runs nothing without it.
    class DevVerbMissingError < Error; end

    # What each command actually ran on — every launch's selection, in
    # order, grouped by command. Keying a single selection per command let
    # a later launch erase an earlier one (#49: the promote pass overwrote
    # the drafting pass's name in the footer). Feeds the ResultWriter
    # footer's model note, which dedupes for display. The selection is
    # what dev resolved (its `start` event), so a host override dev
    # applied is what the footer reports.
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
    # declared WANTED lines extracted from final texts, and observed
    # denials in tool output or rejected permission requests. Feeds the
    # dispatcher's step summary and the result panel.
    #
    # @return [Array<AiFlow::Denials::Want>] deduped, first-seen order
    sig { returns(T::Array[Denials::Want]) }
    attr_reader :wants

    # The CLI error lines dev resumed this agent's launches from, in order
    # — one per `resume` event. Feeds the ResultWriter footer's count, so a
    # flaky host is seen per run.
    #
    # @return [Array<String>]
    sig { returns(T::Array[String]) }
    attr_reader :transport_resumes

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

    # The stream `dev agent run --json` writes, one object per line, each
    # carrying this schema. A line of another schema is not read.
    STREAM_SCHEMA = "dev.agent.stream/1"

    # dev's own model override, the highest rung of its resolution — read
    # here too so the dispatcher's pre-launch prediction (the ⏳ line)
    # agrees with what dev will run.
    DEV_MODEL_ENV = "DEV_AGENT_MODEL"

    # The override this env variable replaces (plans#104): honoured for one
    # release, with a notice naming the new name.
    LEGACY_MODEL_ENV = "AI_FLOW_MODEL"

    # The prompt's file for one launch, written into the checkout the
    # agent works in — the one path every isolation posture can read (the
    # group-shared tree of the host-user split, the mount of the container
    # strategy) — and removed before the launch returns, so the caller's
    # `git add -A` never stages it.
    PROMPT_FILE = ".ai-flow-prompt.md"

    # @param executor [AiFlow::Executor]
    # @param path [String] the PATH a bare `dev` resolves through (the
    #   dispatcher's own, by default) — see #dev_binary
    sig { params(executor: Executor, path: String).void }
    def initialize(executor: Executor.new, path: ENV.fetch("PATH", ""))
      @executor = executor
      @path = path
      @models_used = T.let({}, T::Hash[Command, T::Array[ModelSelection]])
      @knowledge_applied = T.let([], T::Array[String])
      @wants = T.let([], T::Array[Denials::Want])
      @transport_resumes = T.let([], T::Array[String])
      # The log line last printed per toolCallId — the enriched-title and
      # outcome lines key on it (see render_update).
      @tool_titles = T.let({}, T::Hash[String, String])
      # Whether the legacy model override's notice was printed this run.
      @legacy_model_noticed = T.let(false, T::Boolean)
    end

    # Run the agent to completion through `dev agent run` and return its
    # final answer text.
    #
    # Every event dev streams prints as a concise progress line the moment
    # it arrives — the Actions run page live-streams a running step's
    # stdout, so this is what makes "follow the run" worth following.
    #
    # @param prompt [String]
    # @param workdir [String] repo checkout the agent works in
    # @param command [AiFlow::Command] the policy the pass runs under
    # @param force [Boolean] allow every permission request (used by
    #   /build on a PR and /edit, which work in disposable worktrees); a
    #   non-force pass has dev reject mutating tool kinds
    # @param policy_root [String] the checkout whose .github/ai-flow.yml
    #   governs the pass — the workdir unless the pass executes on behalf of
    #   another repo's request (a /learn promote pass runs in the knowledge
    #   clone under the source repo's policy, #49)
    # @return [String] the agent's result text
    # @raise [Error] when the agent fails
    # @raise [DevVerbMissingError] when this runner's dev has no `agent run`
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
      selections = (@models_used[command] ||= [])
      selections << selection
      # Display names speak the comment vocabulary, so they come from the
      # parser's table.
      word = CommentParser.word_for(command)
      # Ungrouped so the effective model is scannable on the run page next
      # to the config printout from the Log versions step.
      $stdout.puts "ai-flow model (/#{word}): #{log_label(selection)}"
      RepoConfig.load(policy_root).retired_notices.each { |notice| $stdout.puts "::notice::ai-flow: #{notice}" }

      # The denial-surfacing contract (plans#33) rides every isolated
      # launch here — the one seam all commands cross — so no command can
      # forget it and non-split hosts see zero prompt change.
      contract = Denials.prompt_contract(@executor.isolation)
      prompt = "#{prompt}\n\n#{contract}" unless contract.empty?

      log_group("ai-flow agent prompt (/#{word})", prompt)
      $stdout.puts "ai-flow agent token (/#{word}): read-only, installation-wide (plans#25)"
      $stdout.puts "ai-flow agent spawn (/#{word}): #{spawn_label(@executor.isolation)} transport=dev agent run"
      run = Run.new
      err, ok = with_prompt_file(workdir, prompt) do |prompt_path|
        # The env: overlay wins over the executor's default auth injection,
        # so this is what replaces the dispatcher's full-permission token
        # with the read-only one for the agent subprocess.
        T.unsafe(@executor).stream(
          *argv(prompt_path, workdir, selection, force), chdir: workdir, env: @executor.agent_auth_env, isolate: true,
        ) do |line|
          consume(word, line, run, selections)
        end
      end

      final_text = run.text
      log_group("ai-flow agent final result (/#{word})", final_text)
      # Declared wants come out of the text before anything downstream
      # parses it, so segment blocks and FIRED: lines never carry them.
      declared, final_text = Denials.extract_declared(final_text)
      declared.each { |want| record_want(word, want) }
      log_group("ai-flow agent stderr (/#{word})", err) unless err.strip.empty?
      raise DevVerbMissingError, dev_verb_missing_message(err) if dev_verb_missing?(err)
      raise Error, "agent run failed: #{failure_detail(err, run)}" unless ok

      # A pass permitted to change the checkout that never reached for a
      # tool changed nothing: the turn was an answer where work was asked —
      # a plan or quota refusal, an auth error told as prose, a question
      # asked back — whatever the text says (dev#860: "Upgrade your plan to
      # continue" was taken as a resolved rebase and committed with its
      # markers). A non-force pass answers in text and may need no tool.
      if force && run.tools.empty?
        detail = final_text.strip
        detail = "see the streamed agent log above" if detail.empty?
        raise Error, "agent run made no tool call on a pass meant to change the checkout — an answer, not work: #{detail}"
      end

      final_text
    end

    # Model precedence, as this surface predicts it: DEV_AGENT_MODEL (dev's
    # own host override, its highest rung) > AI_FLOW_MODEL (the name it
    # replaces, one release) > models.<command> > models.default (both from
    # the repo's .github/ai-flow.yml) > AccountDefault, which passes no
    # `--model` and leaves dev's lower rungs (the checkout's `agent:
    # models:`, the deployment's default, the provider's) to decide.
    # Absence exists inside the chain (config keys are optional) but dies
    # at this return: callers always receive a ModelSelection, never nil.
    # Public and pure: the dispatcher calls it pre-launch to predict the
    # model for the ⏳ status line.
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

    # What a launch accumulates while its stream runs: the tools the turn
    # reached for (the evidence a pass did work), and the `end` event's
    # facts — the final text and the stop reason.
    class Run
      extend T::Sig

      # @return [Array<String>] every tool the turn reached for, by title
      sig { returns(T::Array[String]) }
      attr_reader :tools

      # @return [String] the agent's final text, from the `end` event
      sig { returns(String) }
      attr_accessor :text

      # @return [String, nil] the last turn's stop reason, from the `end` event
      sig { returns(T.nilable(String)) }
      attr_accessor :stop_reason

      sig { void }
      def initialize
        @tools = T.let([], T::Array[String])
        @text = T.let("", String)
        @stop_reason = T.let(nil, T.nilable(String))
      end
    end

    # The verb's argv: the prompt file, the checkout, the stream, the
    # permission stance, and the model when this surface names one.
    #
    # @param prompt_path [String]
    # @param workdir [String]
    # @param selection [AiFlow::ModelSelection]
    # @param force [Boolean]
    # @return [Array<String>]
    sig { params(prompt_path: String, workdir: String, selection: ModelSelection, force: T::Boolean).returns(T::Array[String]) }
    def argv(prompt_path, workdir, selection, force)
      argv = [dev_binary, "agent", "run", prompt_path, "--cwd", workdir, "--json"]
      argv << "--force" if force
      case selection
      when ModelSelection::Named then argv.push("--model", selection.handle)
      when ModelSelection::AccountDefault then nil
      else T.absurd(selection)
      end
      argv
    end

    # Write the prompt where the agent's identity can read it, for the
    # block's duration: inside the checkout, the one path every posture
    # reaches (the host-user split's group-shared tree, the container's
    # mount — a host tmpdir is not in the container). Excluded from git
    # for the checkout's lifetime so an agent's own `git add -A` never
    # stages it; removed before the launch returns.
    #
    # @param workdir [String]
    # @param prompt [String]
    # @yieldparam prompt_path [String]
    # @return [Object] the block's value
    sig do
      type_parameters(:Result)
        .params(workdir: String, prompt: String, blk: T.proc.params(prompt_path: String).returns(T.type_parameter(:Result)))
        .returns(T.type_parameter(:Result))
    end
    def with_prompt_file(workdir, prompt, &blk)
      path = File.join(workdir, PROMPT_FILE)
      exclude_from_git(workdir)
      File.write(path, prompt)
      yield path
    ensure
      FileUtils.rm_f(path) if path
    end

    # Append the prompt file's name to the checkout's `info/exclude` (the
    # repository-local ignore list, never committed); nothing when the
    # workdir is not a git checkout.
    #
    # @param workdir [String]
    # @return [void]
    sig { params(workdir: String).void }
    def exclude_from_git(workdir)
      out, _err, ok = @executor.capture("git", "rev-parse", "--git-path", "info/exclude", chdir: workdir)
      return unless ok

      exclude = File.expand_path(out.strip, workdir)
      entry = "/#{PROMPT_FILE}"
      return if File.exist?(exclude) && File.read(exclude).lines.map(&:strip).include?(entry)

      FileUtils.mkdir_p(File.dirname(exclude))
      File.open(exclude, "a") { |file| file.puts(entry) }
    end

    # One stream line: a dev event applied to the run and rendered. A line
    # that is not an event of the stream's schema (nothing dev prints on
    # stdout under --json, but a protocol addition must never break a run)
    # prints as it came.
    #
    # @param word [String] the command word, for the line prefix
    # @param line [String] one stdout line
    # @param run [Run] the launch's accumulator
    # @param selections [Array<AiFlow::ModelSelection>] this command's
    #   selections, whose last entry the `start` event corrects
    # @return [void]
    sig { params(word: String, line: String, run: Run, selections: T::Array[ModelSelection]).void }
    def consume(word, line, run, selections)
      event = parse_event(line)
      unless event
        $stdout.puts line.chomp
        return
      end

      case event["event"]
      when "start"
        model = event["model"]
        selections[-1] = model ? ModelSelection::Named.new(model.to_s) : ModelSelection::AccountDefault.new
        resumed = event["resume"] ? ", resuming session #{event["resume"]}" : ""
        $stdout.puts "[/#{word}] dev agent: provider #{event["provider"]}, model #{model || "(provider default)"} " \
                     "(#{event["model_source"]})#{resumed}"
      when "update"
        render_update(word, T.let(event["update"] || {}, T::Hash[String, T.untyped]), run.tools)
      when "decision"
        render_decision(word, event, run.tools)
      when "resume"
        @transport_resumes << event["error"].to_s
        $stdout.puts "[/#{word}] transport error (#{event["error"]}) — dev resumes the turn in-session " \
                     "(resume #{event["attempt"]}) in #{event["backoff_seconds"]}s"
      when "notice"
        $stdout.puts "[/#{word}] dev agent: #{event["text"]}"
      when "end"
        run.text = event["text"].to_s
        run.stop_reason = event["stop_reason"]&.to_s
      end
    end

    # @param line [String]
    # @return [Hash, nil] the event, nil for a line that is not one
    sig { params(line: String).returns(T.nilable(T::Hash[String, T.untyped])) }
    def parse_event(line)
      parsed = JSON.parse(line)
      parsed.is_a?(Hash) && parsed["schema"] == STREAM_SCHEMA ? parsed : nil
    rescue JSON::ParserError
      nil
    end

    # Why a failed run failed, for the error: dev's stderr (its own typed
    # errors print there — the provider's install line, the stop reason,
    # the CLI's error line), else the final text, else the log.
    #
    # @param err [String] dev's stderr
    # @param run [Run]
    # @return [String]
    sig { params(err: String, run: Run).returns(String) }
    def failure_detail(err, run)
      detail = err.strip.empty? ? run.text.strip : err.strip
      detail = "see the streamed agent log above" if detail.empty?
      stop = run.stop_reason
      stop && stop != "end_turn" ? "(stop: #{stop}) #{detail}" : detail
    end

    # How dev says a verb is not its: `dev: Command 'agent run' not found`
    # (an older dev, before `Dev::Agent`) — or the spawn's own ENOENT when
    # no dev is there at all.
    DEV_VERB_MISSING = T.let(
      [/Command 'agent(?: run)?' not found/, /No such file or directory/].freeze,
      T::Array[Regexp],
    )

    # @param err [String] the spawn's stderr
    # @return [Boolean]
    sig { params(err: String).returns(T::Boolean) }
    def dev_verb_missing?(err)
      DEV_VERB_MISSING.any? { |pattern| pattern.match?(err) }
    end

    # The refusal names what installs the verb: the dev release the
    # orchestrator and agent pools run, from the deployment's tap.
    #
    # @param err [String] the spawn's stderr
    # @return [String]
    sig { params(err: String).returns(String) }
    def dev_verb_missing_message(err)
      "ai-flow runs every agent pass through `dev agent run`, which this runner's dev lacks " \
        "(#{err.strip.lines.first&.strip}) — install a dev release that has it: " \
        "`brew install d3mlabs/d3mlabs/dev` (or `brew upgrade d3mlabs/d3mlabs/dev`)"
    end

    # The model override coerced at its boundary: blank is unset. dev's
    # name first; the legacy name still selects, with a notice naming its
    # replacement, for one release.
    #
    # @return [AiFlow::ModelSelection::Named, nil]
    sig { returns(T.nilable(ModelSelection::Named)) }
    def env_selection
      handle = ENV[DEV_MODEL_ENV].to_s.strip
      return ModelSelection::Named.new(handle) unless handle.empty?

      legacy = ENV[LEGACY_MODEL_ENV].to_s.strip
      return nil if legacy.empty?

      unless @legacy_model_noticed
        @legacy_model_noticed = true
        $stdout.puts "::notice::ai-flow: #{LEGACY_MODEL_ENV} is deprecated — set #{DEV_MODEL_ENV} instead; " \
                     "`dev agent run` reads it as its own override"
      end
      ModelSelection::Named.new(legacy)
    end

    # This boundary's rendering of a selection — the run-log vocabulary.
    #
    # @param selection [AiFlow::ModelSelection]
    # @return [String]
    sig { params(selection: ModelSelection).returns(String) }
    def log_label(selection)
      case selection
      when ModelSelection::Named then selection.handle
      when ModelSelection::AccountDefault then "(dev's resolution: the checkout's, the deployment's, the provider's)"
      else T.absurd(selection)
      end
    end

    # One concise progress line per session update, printed as it arrives.
    # Unknown update kinds print nothing (protocol additions must never
    # break a run). The `[/word]` prefix names the policy the pass runs
    # under — a batch is a single pass (as /edit when any edit is present).
    #
    # Message chunks print nothing (they are stream fragments, not lines;
    # the final-result log group carries the whole text, which dev's `end`
    # event delivers) — tool calls are the live progress signal.
    #
    # @param word [String] the command's comment word, for the line prefix
    # @param params [Hash] a session/update notification's params
    # @param tools [Array<String>] accumulator for the tools the turn reached for
    sig { params(word: String, params: T::Hash[String, T.untyped], tools: T::Array[String]).void }
    def render_update(word, params, tools)
      update = T.let(params["update"] || {}, T::Hash[String, T.untyped])
      case update["sessionUpdate"]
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

    # A permission request dev answered (its `decision` event): the tool
    # counts as reached for either way; a rejection is a natural WANTED
    # carrier (plans#33, decision 2) — the request names exactly what was
    # blocked.
    #
    # @param word [String] the command word, for the log line
    # @param event [Hash] the decision event
    # @param tools [Array<String>] accumulator for the tools the turn reached for
    # @return [void]
    sig { params(word: String, event: T::Hash[String, T.untyped], tools: T::Array[String]).void }
    def render_decision(word, event, tools)
      kind = event["kind"].to_s
      title = event["title"].to_s
      tools << title
      decision = event["decision"].to_s
      $stdout.puts "[/#{word}] permission: #{decision} #{kind.empty? ? "tool" : kind} (#{truncate(title)})"
      return if decision == "allow"

      record_want(word, Denials::Want.new(
        subject: title.empty? ? kind : title,
        reason: "permission request rejected (non-force pass)",
        channel: :observed,
      ))
    end

    # The two log lines a tool call earns after its first (ai-flow#109).
    # Agents emit Edit/grep/Find tool_calls before their arguments have
    # streamed — bare title, empty rawInput — and the composed title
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

    # @param text [String]
    # @return [String] at most ~120 chars, ellipsized
    sig { params(text: String, max: Integer).returns(String) }
    def truncate(text, max = 120)
      text.length > max ? "#{text[0, max - 1]}…" : text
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

    # The dev to spawn. A bare name is resolved through the dispatcher's
    # PATH here when the spawn strategy cannot resolve it itself
    # (AgentIsolation#resolves_bare_binary?): sudo looks the command up
    # through sudoers' secure_path, not the caller's PATH — on a Linux host
    # whose dev lives under a Linuxbrew prefix that is `sudo: 'dev':
    # command not found` (#138). Inside the project's container the name
    # stays bare: the container's own PATH holds dev at the host's version,
    # and a host path may not exist there (plans#61). A name no PATH entry
    # holds stays bare so the spawn's own error names it.
    #
    # @return [String]
    sig { returns(String) }
    def dev_binary
      name = "dev"
      return name if @executor.isolation&.resolves_bare_binary?

      found = @path.split(File::PATH_SEPARATOR).map { |dir| File.join(dir, name) }
        .find { |candidate| File.file?(candidate) && File.executable?(candidate) }
      found || name
    end
  end
end
