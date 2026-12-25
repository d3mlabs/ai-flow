# typed: strict
# frozen_string_literal: true

require "json"

module AiFlow
  # A plan's graph as dev derives it — `dev plan graph <ref> --json` — and
  # the build stream that moves it — `dev plan build <ref> --json`. dev owns
  # the derivation (states, glyphs, reasons, the frontier) and the checks;
  # ai-flow keeps one snapshot, applies each stream event to it and renders
  # it (PlanPanel). Every ref here is the full `owner/repo#n` dev writes;
  # nothing shortens one.
  class PlanGraph
    extend T::Sig

    # The snapshot's JSON was not a graph of the schema this class reads.
    class SchemaError < StandardError; end

    GRAPH_SCHEMA = "dev-plan-graph/1"
    BUILD_SCHEMA = "dev-plan-build/1"

    # A node's derived state names that mean the build reached a terminal
    # outcome for it (the headline's "built" count).
    BUILT_STATES = T.let(%w[done built no_changes].freeze, T::Array[String])
    # States the run is still moving.
    ACTIVE_STATES = T.let(%w[running queued ready].freeze, T::Array[String])
    # States a human must act on: their own step, a failure, a held tree.
    HUMAN_STATES = T.let(%w[failed manual busy placeholder].freeze, T::Array[String])

    # The glyph a just-dispatched node shows until the driver's next
    # reconcile emits its `state` (dev#1162): its run is starting.
    RUNNING_STATE = "running"
    RUNNING_GLYPH = "⏳"

    # One row of the graph: a node of the plan, a sub-plan's row, or a
    # blocker outside the plan (`external`, carrying its own `plan`).
    # Mutable where the stream moves it.
    class Node < T::Struct
      extend T::Sig

      const :ref, String
      prop :title, String
      const :plan, String
      prop :state, String
      prop :glyph, String
      prop :reason, T.nilable(String)
      prop :blocked_by, T::Array[String]
      prop :pr, T.nilable(String)
      prop :run, T.nilable(String)
      const :external, T::Boolean
      const :sub_plan, T::Boolean
      const :manual, T::Boolean

      class << self
        extend T::Sig

        # @param row [Hash] a node row as the graph JSON or a `state` event carries it
        # @return [Node]
        sig { params(row: T::Hash[String, T.untyped]).returns(Node) }
        def from_row(row)
          new(
            ref: row.fetch("ref").to_s,
            title: row["title"].to_s,
            plan: row["plan"].to_s,
            state: row["state"].to_s,
            glyph: row["glyph"].to_s,
            reason: row["reason"]&.to_s,
            blocked_by: Array(row["blocked_by"]).map(&:to_s),
            pr: row["pr"]&.to_s,
            run: row["run"]&.to_s,
            external: row["external"] == true,
            sub_plan: row["sub_plan"] == true,
            manual: row["manual"] == true,
          )
        end
      end

      # @return [Boolean] whether the node's state names a terminal outcome
      sig { returns(T::Boolean) }
      def built?
        BUILT_STATES.include?(state)
      end

      # @return [Boolean] whether a human must move it
      sig { returns(T::Boolean) }
      def needs_human?
        HUMAN_STATES.include?(state)
      end

      # @return [Boolean] whether the run is still moving it
      sig { returns(T::Boolean) }
      def active?
        ACTIVE_STATES.include?(state)
      end

      # @return [Boolean]
      sig { returns(T::Boolean) }
      def held?
        state == "held"
      end

      # @return [Boolean]
      sig { returns(T::Boolean) }
      def blocked?
        state == "blocked"
      end
    end

    # One finding of `graph --check`: a failure refuses a build, a notice
    # is rendered and nothing more.
    class Check < T::Struct
      extend T::Sig

      const :level, String
      const :ref, String
      const :message, String

      class << self
        extend T::Sig

        # @param row [Hash] a check as the graph JSON or a `check` event carries it
        # @return [Check]
        sig { params(row: T::Hash[String, T.untyped]).returns(Check) }
        def from_row(row)
          new(level: row["level"].to_s, ref: row["ref"].to_s, message: row["message"].to_s)
        end
      end

      # @return [Boolean]
      sig { returns(T::Boolean) }
      def failure?
        level == "failure"
      end

      # @return [String] the finding as one line, the ref first
      sig { returns(String) }
      def to_line
        "#{ref} #{message}"
      end
    end

    # The tally the driver ends on: the run's outcome by bucket, every
    # entry a full ref.
    class Tally < T::Struct
      extend T::Sig

      const :plan, String
      const :built, T::Array[String]
      const :failed, T::Array[String]
      const :busy, T::Array[String]
      const :held, T::Array[String]
      const :not_planned, T::Array[String]
      const :manual, T::Array[String]

      class << self
        extend T::Sig

        # @param event [Hash] a `tally` event
        # @return [Tally]
        sig { params(event: T::Hash[String, T.untyped]).returns(Tally) }
        def from_event(event)
          new(
            plan: event["plan"].to_s,
            built: Array(event["built"]).map(&:to_s),
            failed: Array(event["failed"]).map(&:to_s),
            busy: Array(event["busy"]).map(&:to_s),
            held: Array(event["held"]).map(&:to_s),
            not_planned: Array(event["not_planned"]).map(&:to_s),
            manual: Array(event["manual"]).map(&:to_s),
          )
        end
      end
    end

    # @return [String] the plan the graph is of, as dev names it
    sig { returns(String) }
    attr_reader :plan

    # @return [Array<Node>] every row, in dev's order
    sig { returns(T::Array[Node]) }
    attr_reader :nodes

    # @return [Array<Check>] every finding, the snapshot's then the stream's
    sig { returns(T::Array[Check]) }
    attr_reader :checks

    # @return [Tally, nil] set when the stream's `tally` event was applied
    sig { returns(T.nilable(Tally)) }
    attr_reader :tally

    class << self
      extend T::Sig

      # @param json [String] `dev plan graph <ref> --json` stdout
      # @return [PlanGraph]
      # @raise [SchemaError] when the text is not a graph of the schema read here
      sig { params(json: String).returns(PlanGraph) }
      def parse(json)
        parsed = JSON.parse(json)
        raise SchemaError, "expected a #{GRAPH_SCHEMA} document" unless parsed.is_a?(Hash) && parsed["schema"] == GRAPH_SCHEMA

        new(
          plan: parsed["plan"].to_s,
          nodes: Array(parsed["nodes"]).map { |row| Node.from_row(row) },
          checks: Array(parsed["checks"]).map { |row| Check.from_row(row) },
        )
      rescue JSON::ParserError => e
        raise SchemaError, "not JSON: #{e.message}"
      end

      # One line of `dev plan build --json`, as an event; nil for a line
      # that is not one of the stream's schema.
      #
      # @param line [String]
      # @return [Hash, nil]
      sig { params(line: String).returns(T.nilable(T::Hash[String, T.untyped])) }
      def parse_event(line)
        parsed = JSON.parse(line)
        parsed.is_a?(Hash) && parsed["schema"] == BUILD_SCHEMA ? parsed : nil
      rescue JSON::ParserError
        nil
      end
    end

    # @param plan [String]
    # @param nodes [Array<Node>]
    # @param checks [Array<Check>]
    sig { params(plan: String, nodes: T::Array[Node], checks: T::Array[Check]).void }
    def initialize(plan:, nodes:, checks:)
      @plan = plan
      @nodes = nodes
      @checks = checks
      @tally = T.let(nil, T.nilable(Tally))
    end

    # @param ref [String] a full ref
    # @return [Node, nil]
    sig { params(ref: String).returns(T.nilable(Node)) }
    def node(ref)
      @nodes.find { |node| node.ref == ref }
    end

    # The plan's own rows: everything but blockers outside it.
    #
    # @return [Array<Node>]
    sig { returns(T::Array[Node]) }
    def members
      @nodes.reject(&:external)
    end

    # @return [Array<Check>] the findings that refuse a build
    sig { returns(T::Array[Check]) }
    def failures
      @checks.select(&:failure?)
    end

    # @return [Array<Check>] the findings that only inform
    sig { returns(T::Array[Check]) }
    def notices
      @checks.reject(&:failure?)
    end

    # Whether the graph is one leaf's: the plan's members are exactly the
    # ref the graph was read for — `dev plan graph <leaf>` lists the leaf
    # and its external blockers.
    #
    # @param ref [String]
    # @return [Boolean]
    sig { params(ref: String).returns(T::Boolean) }
    def leaf?(ref)
      members.map(&:ref) == [ref]
    end

    # Apply one build-stream event. A `state` replaces the row's derived
    # facts (adding a row the snapshot lacked); a `dispatch` marks the
    # node running and records its run until the driver's next `state`
    # says more; a `check` appends a finding; a `tally` ends the run.
    #
    # @param event [Hash] a parsed event of the build schema
    # @return [Boolean] whether the graph changed
    sig { params(event: T::Hash[String, T.untyped]).returns(T::Boolean) }
    def apply(event)
      case event["event"]
      when "state" then apply_state(event)
      when "dispatch" then apply_dispatch(event)
      when "check"
        @checks << Check.from_row(event)
        true
      when "tally"
        @tally = Tally.from_event(event)
        true
      else false
      end
    end

    private

    # @param event [Hash]
    # @return [Boolean]
    sig { params(event: T::Hash[String, T.untyped]).returns(T::Boolean) }
    def apply_state(event)
      incoming = Node.from_row(event)
      existing = node(incoming.ref)
      unless existing
        @nodes << incoming
        return true
      end

      before = [existing.state, existing.glyph, existing.reason, existing.pr, existing.run, existing.title]
      existing.state = incoming.state
      existing.glyph = incoming.glyph
      existing.reason = incoming.reason
      existing.pr = incoming.pr
      existing.run = incoming.run
      existing.title = incoming.title unless incoming.title.empty?
      before != [existing.state, existing.glyph, existing.reason, existing.pr, existing.run, existing.title]
    end

    # @param event [Hash]
    # @return [Boolean]
    sig { params(event: T::Hash[String, T.untyped]).returns(T::Boolean) }
    def apply_dispatch(event)
      existing = node(event["ref"].to_s)
      return false unless existing

      existing.state = RUNNING_STATE
      existing.glyph = RUNNING_GLYPH
      existing.reason = nil
      existing.run = event["run"]&.to_s if event["run"]
      true
    end
  end
end
