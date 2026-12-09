# typed: strict
# frozen_string_literal: true

module AiFlow
  # ai-flow#200 rollout: converts a plan split before the native record onto
  # it, once, on the first `/build --split` that touches it.
  #
  # Such a plan carries a `## Subtasks` linked map in its body (`- owner/repo#n
  # — title (manual)`), `Depends on: owner/repo#n` prose on its sub-issues,
  # no `blocked_by` edges, and unassigned manual steps. Read by the native
  # reader alone, an unassigned manual step is an agent's and would be
  # dispatched — the one fact GitHub cannot recover — so the conversion runs
  # before anything else: each `(manual)` entry is assigned to the plan's
  # champion, each `Depends on:` becomes a `blocked_by` edge, the map is
  # deleted, and one comment names what changed. After that the plan is
  # indistinguishable from one split on the native release.
  #
  # The only code that reads the old shape. Dropped once no open plan carries
  # a map (`gh search issues "ai-flow:subtasks" is:open`).
  class LegacySubtasks
    extend T::Sig

    # @param github [AiFlow::GitHub]
    sig { params(github: GitHub).void }
    def initialize(github:)
      @github = github
    end

    # @param parent [GitHub::Issue] the plan
    # @param sub_issues [Array<GitHub::Issue>] its open native sub-issues
    # @return [String, nil] the conversion note posted on the plan, nil when
    #   the plan carries no map (nothing to convert)
    # @raise [GitHub::Error] when a `(manual)` entry cannot be assigned —
    #   the plan names no champion, or the champion has no access to the
    #   sub-issue's repo. Nothing is converted then; the assignments come
    #   first for that reason.
    sig { params(parent: GitHub::Issue, sub_issues: T::Array[GitHub::Issue]).returns(T.nilable(String)) }
    def convert!(parent, sub_issues)
      return nil unless map?(parent.body)

      assigned = assign_manual_steps(parent, sub_issues)
      edges, refused = record_edges(sub_issues)
      @github.update_issue_body(parent.repo, parent.number, body: SubtasksSection.remove(parent.body))

      note = conversion_note(assigned, edges, refused)
      @github.post_issue_comment(parent.repo, parent.number, note)
      note
    end

    private

    # @return [Boolean] whether the body holds an applied (non-yaml) map
    sig { params(body: String).returns(T::Boolean) }
    def map?(body)
      !SubtasksSection.section_text(body).nil? && !SubtasksSection.spec?(body)
    end

    # @return [Array<String>] "@champion to owner/repo#n" per assignment made
    sig { params(parent: GitHub::Issue, sub_issues: T::Array[GitHub::Issue]).returns(T::Array[String]) }
    def assign_manual_steps(parent, sub_issues)
      annotations = SubtasksSection.applied_annotations(parent.body)
      manual = sub_issues.select { |issue| annotations.fetch(issue.ref, []).include?("manual") && !issue.assigned? }
      return [] if manual.empty?

      champion = PlanBody.champion(parent.body)
      unless champion
        raise GitHub::Error,
          "cannot convert this plan to the native record: #{manual.first&.ref} is a manual step and the plan " \
          "names no champion to assign it to — add a `Champion:` line under `## Team` and re-run"
      end

      manual.map do |issue|
        begin
          @github.assign_issue(issue.repo, issue.number, assignees: [champion])
        rescue GitHub::Error => e
          raise GitHub::Error,
            "cannot convert this plan to the native record: #{issue.ref} is a manual step and @#{champion} " \
            "cannot be assigned to it (#{e.message}) — grant @#{champion} access to #{issue.repo} and re-run"
        end
        "@#{champion} to #{issue.ref} (manual)"
      end
    end

    # @return [Array(Integer, Array<String>)] edges recorded, and the
    #   "owner/repo#n ← owner/repo#m" edges GitHub refused
    sig { params(sub_issues: T::Array[GitHub::Issue]).returns([Integer, T::Array[String]]) }
    def record_edges(sub_issues)
      recorded = 0
      refused = T.let([], T::Array[String])
      sub_issues.each do |issue|
        dependencies = legacy_dependencies(issue)
        next if dependencies.empty?

        existing = @github.blocked_by(issue.repo, issue.number).map(&:ref)
        (dependencies - existing).each do |dep|
          # T.must: a "owner/repo#n" ref always splits into two parts (refs
          # come from legacy_dependencies, which builds them fully qualified).
          repo, number = dep.split("#", 2)
          begin
            @github.add_blocked_by(issue.repo, issue.number, blocking_repo: T.must(repo), blocking_number: Integer(T.must(number)))
            recorded += 1
          rescue GitHub::Error
            refused << "#{issue.ref} ← #{dep}"
          end
        end
      end
      [recorded, refused]
    end

    # "Depends on:" refs, fully qualified — bare #n resolves against the
    # issue's own repo.
    #
    # @return [Array<String>] "owner/repo#n" refs
    sig { params(issue: GitHub::Issue).returns(T::Array[String]) }
    def legacy_dependencies(issue)
      # T.cast: grouped scans yield capture arrays, but the stdlib RBI
      # types them as a union the block destructuring can't see through.
      depends_lines = T.cast(issue.body.scan(/^Depends on:\s*(.+)$/), T::Array[T::Array[String]])
      depends_lines.flat_map do |captures|
        refs = T.cast(
          captures.fetch(0).scan(%r{([\w.-]+/[\w.-]+)?#(\d+)}),
          T::Array[T::Array[T.nilable(String)]],
        )
        refs.map { |repo, number| "#{repo || issue.repo}##{number}" }
      end.uniq
    end

    # @return [String]
    sig { params(assigned: T::Array[String], edges: Integer, refused: T::Array[String]).returns(String) }
    def conversion_note(assigned, edges, refused)
      lines = ["🔁 **/build --split** converted this plan to the native record (ai-flow#200): " \
               "#{assigned.empty? ? "no manual step to assign" : "assigned #{assigned.join(", ")}"}; " \
               "recorded #{edges} blocked-by #{edges == 1 ? "edge" : "edges"}; deleted the `#{SubtasksSection::HEADER}` map " \
               "— the sub-issues panel is the record now."]
      unless refused.empty?
        lines << "\n⚠️ GitHub refused #{refused.size} #{refused.size == 1 ? "edge" : "edges"} (the blocker is not " \
                 "readable by the App, or lives under another owner): #{refused.join(", ")}. " \
                 "/build --split will not wait on those."
      end
      lines.join("\n")
    end
  end
end
