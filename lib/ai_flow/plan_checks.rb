# typed: strict
# frozen_string_literal: true

module AiFlow
  # The findings of `dev plan graph <ref> --check --json`, rendered once for
  # two surfaces from the same JSON: the result comment (the human reads it
  # where they typed) and the job summary (`GITHUB_STEP_SUMMARY`, the run
  # page). `/edit` and `/split` end on it — a body edit or a split may have
  # broken a contract — and `/build` on a plan refuses on its failures.
  class PlanChecks
    extend T::Sig

    # The section's heading on both surfaces.
    HEADING = "Plan checks (`dev plan graph --check`)"

    # @param reader [AiFlow::PlanGraphReader]
    # @param summary_path [String, nil] the job summary file; nil outside a job
    sig { params(reader: PlanGraphReader, summary_path: T.nilable(String)).void }
    def initialize(reader:, summary_path:)
      @reader = reader
      @summary_path = summary_path
    end

    # Run the checks and render them for the result comment; the same
    # rendering lands in the job summary.
    #
    # @param ref [String] a full `owner/repo#n`
    # @return [String] the comment section; "" when the checks found nothing
    sig { params(ref: String).returns(String) }
    def report(ref)
      graph = @reader.snapshot(ref, check: true)
      section = self.class.render(graph)
      return "" if section.empty?

      File.write(@summary_path, "### #{HEADING}\n\n#{section}\n", mode: "a") if @summary_path
      section
    end

    class << self
      extend T::Sig

      # @param graph [AiFlow::PlanGraph]
      # @return [String] failures first (each a ❌ line), notices after
      #   (each a ℹ️ line); "" when there are none
      sig { params(graph: PlanGraph).returns(String) }
      def render(graph)
        lines = graph.failures.map { |check| "- ❌ #{check.to_line}" }
        lines.concat(graph.notices.map { |check| "- ℹ️ #{check.to_line}" })
        return "" if lines.empty?

        ["**#{HEADING}**", "", *lines].join("\n")
      end
    end
  end
end
