# typed: strict
# frozen_string_literal: true

require "yaml"

module AiFlow
  # Per-repo ai-flow configuration, read from .github/ai-flow.yml in the
  # target repo checkout — the probot-style home for structured tool config
  # (workflow_call inputs are scalar-only, so nested policy can't ride the
  # caller workflow). Optional: a missing file is an empty config. Invalid
  # YAML fails loudly so a configuration error surfaces as the usual failure
  # panel instead of silently falling back to defaults.
  #
  # What it carries: the model policy (`models.<command>`, `models.default`
  # — passed to `dev agent run --model`), the knowledge repo `/learn
  # --promote` targets, and the App slug. Agent runtime policy (provider,
  # MCP allowlist) is the checkout's `dev.yml`, read by dev.
  class RepoConfig
    extend T::Sig

    class Error < StandardError; end

    PATH = ".github/ai-flow.yml"

    # The models: section's vocabulary — this boundary's own mapping of
    # YAML keys to Command values, deliberately separate from
    # CommentParser's comment-word table (two boundaries, two tables; if
    # they ever diverge the drift is visible in two explicit constants).
    MODEL_KEYS = T.let(
      {
        "ask" => Command::Ask.new,
        "edit" => Command::Edit.new,
        "split" => Command::Split.new,
        "build" => Command::Build.new,
        "learn" => Command::Learn.new,
      }.freeze,
      T::Hash[String, Command],
    )

    class << self
      extend T::Sig

      # @param workdir [String] repo checkout root
      # @return [RepoConfig]
      # @raise [Error] when the file exists but is not a YAML mapping
      sig { params(workdir: String).returns(RepoConfig) }
      def load(workdir)
        path = File.join(workdir, PATH)
        return new({}) unless File.exist?(path)

        parsed = YAML.safe_load(File.read(path))
        raise Error, "#{PATH} must be a YAML mapping" unless parsed.is_a?(Hash)

        new(parsed)
      rescue Psych::Exception => e
        raise Error, "#{PATH} is not valid YAML: #{e.message}"
      end
    end

    # @param config [Hash]
    sig { params(config: T::Hash[T.untyped, T.untyped]).void }
    def initialize(config)
      @config = config
    end

    # Model policy, coerced at this boundary: only recognized command keys
    # with non-blank string values survive (unknown keys are ignored — it's
    # the adopter's file, same posture as the /split spec; blanks are unset
    # per link so `build: ""` falls through to the default). Values leave
    # as ModelSelection::Named — raw YAML strings don't outlive this class.
    #
    # @return [Hash{AiFlow::Command => AiFlow::ModelSelection::Named}]
    sig { returns(T::Hash[Command, ModelSelection::Named]) }
    def models
      models_section.each_with_object({}) do |(key, value), coerced|
        command = MODEL_KEYS[key.to_s]
        next unless command && value.is_a?(String) && !value.strip.empty?

        coerced[command] = ModelSelection::Named.new(value.strip)
      end
    end

    # The optional "default" blanket under models: — a config-schema
    # keyword, not a command, so it gets its own accessor.
    #
    # @return [AiFlow::ModelSelection::Named, nil] nil when unset (the
    #   resolver's chain then ends at AccountDefault)
    sig { returns(T.nilable(ModelSelection::Named)) }
    def default_model
      value = models_section["default"]
      value.is_a?(String) && !value.strip.empty? ? ModelSelection::Named.new(value.strip) : nil
    end

    # The org knowledge repo ("owner/repo") learnings promote into — where
    # /learn --promote opens its add PR. ai-flow stays independent of dev's
    # knowledge_repo config (dev/ai-flow are deliberately separate), so the
    # adopter declares it here. nil when unset (promotion refuses with a
    # pointer rather than guessing).
    #
    # @return [String, nil]
    sig { returns(T.nilable(String)) }
    def knowledge_repo
      value = @config["knowledge_repo"]
      value.is_a?(String) && !value.strip.empty? ? value.strip : nil
    end

    # The slug of the GitHub App this repo's ai-flow jobs act as — the
    # owner's App, written by `ai-flow adopt`. For the humans and for the
    # install link: the job's gate compares App ids from the secrets, not
    # this. nil when unset.
    #
    # @return [String, nil]
    sig { returns(T.nilable(String)) }
    def app_slug
      value = @config["app"]
      value.is_a?(String) && !value.strip.empty? ? value.strip : nil
    end

    # Whether /build on a PR runs an opportunistic learning-capture pass
    # after its iteration (the proposal PR + human merge is the gate; the
    # agent drafts nothing when nothing generalizes). On by default — the
    # loop is the point — with an explicit off switch for repos that want
    # quiet.
    #
    # @return [Boolean]
    sig { returns(T::Boolean) }
    def learn_on_build?
      learn["on_build"] != false
    end

    # Keys this file no longer reads, each with where its setting lives
    # now. Every agent launch and every issue build runs through dev since
    # plans#104: the MCP allowlist is the checkout's `dev.yml` (`agent: mcp:
    # allow:`, plans#120); the session hooks and the workspace mode were
    # the issue build's and went with it to `dev plan build`. Honoured for
    # one release as a notice on the run, so an adopter sees the move;
    # read nowhere.
    RETIRED_KEYS = T.let(
      {
        ["mcp", "allow"] => "the MCP allowlist is `agent: mcp: allow:` in the repo's dev.yml, read by dev",
        ["mcp", "session"] => "session hooks went with the issue build to `dev plan build`; ai-flow runs none",
        ["workspace"] => "the workspace mode went with the issue build to `dev plan build`",
      }.freeze,
      T::Hash[T::Array[String], String],
    )

    # One notice per retired key the file still sets, naming where the
    # setting lives now.
    #
    # @return [Array<String>]
    sig { returns(T::Array[String]) }
    def retired_notices
      RETIRED_KEYS.filter_map do |path, destination|
        next unless set?(path)

        "#{PATH} sets `#{path.join(".")}`, which ai-flow no longer reads — #{destination}"
      end
    end

    private

    # @param path [Array<String>] a key path into the mapping
    # @return [Boolean] whether the file sets a value there
    sig { params(path: T::Array[String]).returns(T::Boolean) }
    def set?(path)
      node = T.let(@config, T.untyped)
      path.each do |key|
        return false unless node.is_a?(Hash) && node.key?(key)

        node = node[key]
      end
      true
    end

    # The raw models: mapping (or empty when absent/non-mapping).
    #
    # @return [Hash]
    sig { returns(T::Hash[T.untyped, T.untyped]) }
    def models_section
      section = @config["models"]
      section.is_a?(Hash) ? section : {}
    end

    # The optional `learn:` section (the PR build's capture switch). A
    # non-mapping value (or absence) means all defaults.
    #
    # @return [Hash]
    sig { returns(T::Hash[T.untyped, T.untyped]) }
    def learn
      section = @config["learn"]
      section.is_a?(Hash) ? section : {}
    end
  end
end
