# typed: strict
# frozen_string_literal: true

module AiFlow
  # The plan's `## Subtasks` section as `dev plan split` writes it
  # (plans#137): a marker naming the decomposition's state — `staged`, a
  # proposal the author reads on the issue and applies by `/split --apply`,
  # or `applied`, the map of each node's slug to its issue — and one entry
  # per node under it. The grammar of an entry is dev's; ai-flow reads the
  # marker and carries the entries into the `/split` reply as dev wrote
  # them, so the reply says what the issue says and never what a checkout
  # the job throws away held.
  class PlanSubtasks
    extend T::Sig

    HEADING = "## Subtasks"
    MARKER = /\A<!-- dev-plan:subtasks (?<state>staged|applied) -->\z/
    # A heading of the section's level or above ends it; `###` subsections
    # are the section's own.
    SECTION_END = /\A##? /
    ENTRY_PREFIX = "- "

    # What the marker says of the section.
    class State < T::Enum
      enums do
        Staged = new("staged")
        Applied = new("applied")
      end
    end

    sig { returns(State) }
    attr_reader :state

    # @return [Array<String>] the section's entries in dev's order, each as
    #   dev wrote it with its bullet dropped
    sig { returns(T::Array[String]) }
    attr_reader :entries

    # @param state [State]
    # @param entries [Array<String>]
    sig { params(state: State, entries: T::Array[String]).void }
    def initialize(state:, entries:)
      @state = state
      @entries = entries
    end

    class << self
      extend T::Sig

      # Read the section off a plan's body.
      #
      # @param body [String, nil] the issue body as GitHub holds it
      # @return [PlanSubtasks, nil] nil when the body has no `## Subtasks`
      #   or the section carries no marker — a plan dev has not split, or
      #   a section a human wrote by hand
      sig { params(body: T.nilable(String)).returns(T.nilable(PlanSubtasks)) }
      def parse(body)
        lines = section_lines(PlanBody.from_issue_body(body))
        marker = lines.filter_map { |line| MARKER.match(line.strip) }.first
        return nil unless marker

        entries = lines.map(&:strip).select { |line| line.start_with?(ENTRY_PREFIX) }
        new(state: State.deserialize(marker[:state]), entries: entries.map { |line| line.delete_prefix(ENTRY_PREFIX) })
      end

      private

      # @param body [String] LF-normalized
      # @return [Array<String>] the section's lines, heading excluded; empty
      #   when the body has no section
      sig { params(body: String).returns(T::Array[String]) }
      def section_lines(body)
        lines = body.split("\n")
        start = lines.index { |line| line.strip == HEADING }
        return [] unless start

        rest = lines.drop(start + 1)
        stop = rest.index { |line| line.match?(SECTION_END) }
        stop ? T.must(rest[0...stop]) : rest
      end
    end
  end
end
