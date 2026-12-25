# typed: strict
# frozen_string_literal: true

module AiFlow
  # The `/build` panel: one PlanGraph rendered as markdown for the command
  # comment and the job summary. Pure — the renderer keeps nothing across
  # events but what the graph holds; every render is from the graph as it
  # stands.
  #
  # Every ref written is the full `owner/repo#n` dev derived (GitHub
  # autolinks `owner/repo#n`; `repo#n` it does not), and a bare ref is
  # written only where its unfurl is wanted — the node, each blocker — one
  # to a line. Every other link is explicit.
  class PlanPanel
    extend T::Sig

    # @param graph [AiFlow::PlanGraph]
    # @param headline [String] the command as typed (`/build`), for the headline
    sig { params(graph: PlanGraph, headline: String).void }
    def initialize(graph:, headline: "/build")
      @graph = graph
      @headline = headline
    end

    # @return [String] the panel's markdown
    sig { returns(String) }
    def render
      lines = [headline_line, ""]
      notices = @graph.notices
      unless notices.empty?
        lines << "Notices from `dev plan graph --check`:"
        notices.each { |check| lines << "- #{check.to_line}" }
        lines << ""
      end
      top_level.each { |node| lines.concat(rows_for(node, 0)) }
      lines.join("\n")
    end

    private

    # The rows that render at the root: the plan's members whose `plan`
    # is the plan itself. A sub-plan's descendants carry the sub-plan as
    # their `plan` and nest under its row (#rows_for).
    #
    # @return [Array<AiFlow::PlanGraph::Node>]
    sig { returns(T::Array[PlanGraph::Node]) }
    def top_level
      members = @graph.members
      roots = members.select { |node| node.plan == @graph.plan }
      # A leaf's graph lists the leaf under its own plan: nothing is of
      # the leaf, so every member renders at the root.
      roots.empty? ? members : roots
    end

    # @param node [AiFlow::PlanGraph::Node]
    # @param depth [Integer] nesting level, two spaces each
    # @return [Array<String>] the node's row, its nested lines, and under
    #   a sub-plan the rows of its descendants
    sig { params(node: PlanGraph::Node, depth: Integer).returns(T::Array[String]) }
    def rows_for(node, depth)
      indent = "  " * depth
      lines = ["#{indent}- #{node.glyph} – #{node.ref}#{links_for(node)}"]
      reason_lines(node).each { |line| lines << "#{indent}  - #{line}" }
      if node.sub_plan
        @graph.members.select { |child| child.plan == node.ref }.each do |child|
          lines.concat(rows_for(child, depth + 1))
        end
      end
      lines
    end

    # @param node [AiFlow::PlanGraph::Node]
    # @return [String] " – [PR](…)", " – ⚙️ [workflow run](…)", both, or ""
    sig { params(node: PlanGraph::Node).returns(String) }
    def links_for(node)
      links = []
      links << "[PR](#{node.pr})" if node.pr
      links << "⚙️ [workflow run](#{node.run})" if node.run
      links.empty? ? "" : " – #{links.join(", ")}"
    end

    # What the row says under itself: for a blocked node, one line per
    # blocker — `blocked by <ref>` for a node of the plan, `blocked by
    # <ref> (<plan>)` for one outside it (the plan named, so the reader
    # knows where to look), `held by <ref>` when the blocker is held; a
    # held node says it is held; a manual node says whose step it is;
    # anything else with a reason dev derived quotes it.
    #
    # @param node [AiFlow::PlanGraph::Node]
    # @return [Array<String>]
    sig { params(node: PlanGraph::Node).returns(T::Array[String]) }
    def reason_lines(node)
      if node.blocked? && !node.blocked_by.empty?
        node.blocked_by.filter_map { |ref| blocker_line(ref) }
      elsif node.held?
        [node.reason.to_s.empty? ? "held — `/build` lifts it" : "#{node.reason} — `/build` lifts it"]
      elsif node.manual && node.needs_human?
        ["a human's step; close it when done"]
      elsif node.reason && !node.reason.to_s.empty? && !node.built?
        [node.reason.to_s]
      else
        []
      end
    end

    # @param ref [String] a blocker's full ref
    # @return [String, nil] the blocker's line; nil when the blocker is
    #   already built (dev lists every edge; a satisfied one blocks nothing)
    sig { params(ref: String).returns(T.nilable(String)) }
    def blocker_line(ref)
      blocker = @graph.node(ref)
      return "blocked by #{ref}" unless blocker
      return nil if blocker.built?
      return "held by #{ref}" if blocker.held?

      blocker.external ? "blocked by #{ref} (#{blocker.plan})" : "blocked by #{ref}"
    end

    # The headline counts the plan's members by what they ask of the
    # reader: built (a PR to review, or nothing to do), processing (the
    # run's), needs you (a human's: their step, a failure, a held tree —
    # named, since each is an action), blocked or held (downstream of one
    # of those, or of an open issue outside the plan).
    #
    # @return [String]
    sig { returns(String) }
    def headline_line
      members = @graph.members
      built = members.count(&:built?)
      processing = members.count(&:active?)
      needs_you = members.select(&:needs_human?)
      blocked = members.count { |node| node.blocked? || node.held? }

      counts = []
      counts << "built #{built}" if built.positive?
      counts << "processing #{processing}" if processing.positive?
      counts << "needs you #{needs_you.size} (#{needs_you.map(&:ref).join(", ")})" unless needs_you.empty?
      counts << "blocked #{blocked}" if blocked.positive?

      icon =
        if @graph.tally.nil? && processing.positive? then "🔄"
        elsif needs_you.any? || blocked.positive? then "⚠️"
        else "✅"
        end
      noun = members.size == 1 ? "node" : "nodes"
      "#{icon} **#{@headline}** — #{@graph.plan} · #{members.size} #{noun}#{counts.empty? ? "" : " · #{counts.join(" · ")}"}"
    end
  end
end
