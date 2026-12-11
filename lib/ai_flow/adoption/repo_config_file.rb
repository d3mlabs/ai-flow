# typed: strict
# frozen_string_literal: true

require "fileutils"

module AiFlow
  class Adoption
    # The adopting repo's `.github/ai-flow.yml`, from its template. Absent,
    # it is written — with the two keys adopt knows the value of filled
    # in: `knowledge_repo:` when the adopter names one (the one key an
    # adopter cannot leave to the defaults if they want `/learn --promote`
    # to work) and `app:` when the owner's App is known. Present, it is
    # the adopter's policy and is left alone; the one thing checked is
    # that a value adopt holds is the one the file names, so a stale or
    # missing one is reported rather than silently kept.
    class RepoConfigFile
      extend T::Sig

      # The template lines the two values replace. Held here as literals
      # so the substitution is exact; the template test keeps them in
      # step.
      KNOWLEDGE_REPO_LINE = "# knowledge_repo: d3mlabs/knowledge"
      APP_LINE = "# app: ai-flow-<owner>"

      # The template no longer carries a line a value is filled into —
      # ai-flow's own drift, not the adopter's.
      class TemplateWithoutLineError < StandardError; end

      # One key adopt may fill: where it sits in the template, how the
      # file reads it back, what adopt wants it to say.
      class Fill < T::Struct
        const :key, String
        const :template_line, String
        const :value, String
        const :present, T.nilable(String)
      end

      # @param template [String] path to templates/ai-flow.yml
      sig { params(template: String).void }
      def initialize(template:)
        @template = template
      end

      # @param checkout [String] the adopting repo's working tree
      # @param knowledge_repo [String, nil] the org knowledge repo to fill
      #   in; nil keeps the template's commented-out line
      # @param app_slug [String, nil] the owner's App to fill in; nil keeps
      #   the template's commented-out line
      # @return [Outcome] Changed when written, Settled when present and
      #   consistent, Finding when present but unreadable or naming
      #   another value than the one adopt holds
      # @raise [TemplateWithoutLineError] when a value was given and the
      #   template has no line to fill it into
      sig { params(checkout: String, knowledge_repo: T.nilable(String), app_slug: T.nilable(String)).returns(Outcome) }
      def converge(checkout, knowledge_repo:, app_slug: nil)
        path = File.join(checkout, RepoConfig::PATH)
        return write(path, knowledge_repo, app_slug) unless File.exist?(path)

        present = begin
          RepoConfig.load(checkout)
        rescue RepoConfig::Error => e
          return Outcome::Finding.new(step: RepoConfig::PATH, detail: e.message, remedy: "fix the file; see #{REPO_CONFIG_TEMPLATE}")
        end
        fills = []
        fills << Fill.new(key: "knowledge_repo", template_line: KNOWLEDGE_REPO_LINE, value: knowledge_repo, present: present.knowledge_repo) if knowledge_repo
        fills << Fill.new(key: "app", template_line: APP_LINE, value: app_slug, present: present.app_slug) if app_slug
        return Outcome::Settled.new(step: RepoConfig::PATH, detail: "present, left as is") if fills.empty?

        disagreeing = fills.reject { |fill| fill.present == fill.value }
        return Outcome::Settled.new(step: RepoConfig::PATH, detail: "present, names #{fills.map(&:value).join(" and ")}") if disagreeing.empty?

        Outcome::Finding.new(
          step: RepoConfig::PATH,
          detail: disagreeing.map { |fill| fill.present ? "names #{fill.key} #{fill.present}, not #{fill.value}" : "sets no #{fill.key}" }.join("; "),
          remedy: "set #{disagreeing.map { |fill| "`#{fill.key}: #{fill.value}`" }.join(" and ")} in it — adopt never edits an adopter's policy file",
        )
      end

      private

      # @param path [String] where the file goes
      # @param knowledge_repo [String, nil]
      # @param app_slug [String, nil]
      # @return [Outcome::Changed]
      sig { params(path: String, knowledge_repo: T.nilable(String), app_slug: T.nilable(String)).returns(Outcome::Changed) }
      def write(path, knowledge_repo, app_slug)
        content = File.read(@template)
        filled = []
        { "knowledge_repo" => [KNOWLEDGE_REPO_LINE, knowledge_repo], "app" => [APP_LINE, app_slug] }.each do |key, (line, value)|
          next unless value

          raise TemplateWithoutLineError, "#{REPO_CONFIG_TEMPLATE} has no `#{line}` line" unless content.include?(line)

          content = content.sub(line, "#{key}: #{value}")
          filled << "#{key}: #{value}"
        end
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, content)
        detail = filled.empty? ? "written from #{REPO_CONFIG_TEMPLATE}" : "written from #{REPO_CONFIG_TEMPLATE} with #{filled.join(", ")}"
        Outcome::Changed.new(step: RepoConfig::PATH, detail: "#{detail} — commit and push it")
      end
    end
  end
end
