# typed: strict
# frozen_string_literal: true

require "json"

module AiFlow
  module Commands
    # /split — plan/apply over sub-issues, like Terraform. The agent
    # participates only in the propose phase; the execute phase is a
    # deterministic parse of the frozen artifact.
    #
    # `--dry` runs the agent once and stages the proposal as a fenced-yaml
    # `## Subtasks` section in the plan body (human-editable escrow). The
    # pass reads the plan's Rollout section as well as its implementation
    # table: an act the Rollout names that no row carries is staged too
    # (`manual: true` for a human's), or named on the panel as left out
    # (ai-flow#233).
    # `--apply` never calls the agent: it parses the section as it exists at
    # apply time and reconciles sub-issues against it — create missing
    # (routed per subtask to its repo), adopt or reference `existing:`
    # issues, close stale, keep matching (title is the reconciliation key).
    # Bare /split does both phases in one run. At apply, the spec becomes
    # three GitHub facts — the native sub-issue relationship, a `blocked_by`
    # edge per `depends_on`, the champion assigned to each `manual:` entry —
    # and the section is deleted: the sub-issues panel is the record from
    # here on (ai-flow#200).
    #
    # Sub-issues are thin tracking shards of the plan — the parent plan body
    # is the spec, so the staged entries carry no bodies (titles must be
    # self-explanatory) and created sub-issues get a templated body: a
    # human-facing `Part of owner/repo#n.` line plus, for a fallback, the
    # `Intended repo:` convention. /build reconstructs a sub-issue's scope
    # from the parent plan via the native parent relationship.
    class Split
      extend T::Sig

      # How a staged entry resolved against reality at apply time.
      module Disposition
        extend T::Helpers
        include Kernel # is_a? for srb without the experimental requires_ancestor
        sealed!

        # The entry matched an existing sub-issue (by title or `existing:`).
        class Kept
          include Disposition
        end

        # A parentless `existing:` issue became a native sub-issue.
        class Adopted
          include Disposition
        end

        # An `existing:` issue already owned by another parent — linked in
        # the map without adoption.
        class Referenced
          include Disposition
        end

        # A sub-issue was created this run.
        class Created
          include Disposition
        end
      end

      # Where a staged entry resolved to: an issue plus its disposition.
      # `assigned_to` is the champion, when apply assigned a manual entry
      # this run (the panel says so; nothing else does).
      class IssueRef < T::Struct
        extend T::Sig

        const :repo, String
        const :number, Integer
        const :url, String
        const :disposition, Disposition
        prop :assigned_to, T.nilable(String), default: nil

        # @return [String] "owner/repo#n"
        sig { returns(String) }
        def ref
          "#{repo}##{number}"
        end
      end

      # The reconciliation report /split renders as its panel: rows grouped
      # by disposition, the stale closures, routing warnings, and the tally
      # of `blocked_by` edges.
      class Report
        extend T::Sig

        # One reconciled entry: the staged subtask and where it resolved.
        class Row < T::Struct
          const :entry, SubtasksSection::Entry
          const :ref, IssueRef
        end

        # Every `depends_on` the apply walked, by outcome. The panel ends
        # with this line so an apply that put no edge on any sub-issue —
        # the shape of a dispatcher pinned before edge recording existed
        # (ai-flow#234) — reads differently from one that recorded them all.
        class EdgeTally < T::Struct
          extend T::Sig

          prop :recorded, Integer, default: 0
          prop :present, Integer, default: 0
          prop :refused, Integer, default: 0

          # @return [Boolean] whether no edge ended up on a sub-issue this run
          sig { returns(T::Boolean) }
          def none_held?
            recorded.zero? && present.zero?
          end

          # @return [String] the panel's counts line
          sig { returns(String) }
          def to_s
            "edges: #{recorded} recorded, #{present} already present, #{refused} refused"
          end
        end

        sig { returns(EdgeTally) }
        attr_reader :edges

        sig { returns(T::Array[Row]) }
        attr_reader :created

        sig { returns(T::Array[Row]) }
        attr_reader :adopted

        sig { returns(T::Array[Row]) }
        attr_reader :referenced

        sig { returns(T::Array[Row]) }
        attr_reader :kept

        sig { returns(T::Array[GitHub::Issue]) }
        attr_reader :closed

        sig { returns(T::Array[String]) }
        attr_reader :warnings

        sig { void }
        def initialize
          @created = T.let([], T::Array[Row])
          @adopted = T.let([], T::Array[Row])
          @referenced = T.let([], T::Array[Row])
          @kept = T.let([], T::Array[Row])
          @closed = T.let([], T::Array[GitHub::Issue])
          @warnings = T.let([], T::Array[String])
          @edges = T.let(EdgeTally.new, EdgeTally)
        end

        # @param row [Row]
        # @return [void]
        sig { params(row: Row).void }
        def record(row)
          disposition = row.ref.disposition
          case disposition
          when Disposition::Created then @created << row
          when Disposition::Adopted then @adopted << row
          when Disposition::Referenced then @referenced << row
          when Disposition::Kept then @kept << row
          else T.absurd(disposition)
          end
        end

        # @return [Boolean] whether any reconciled entry carries a `depends_on`
        sig { returns(T::Boolean) }
        def dependencies_declared?
          [@created, @adopted, @referenced, @kept].flatten.any? { |row| !row.entry.depends_on.empty? }
        end
      end

      # What the propose pass yields: the entries to stage, plus the acts
      # the agent found in the plan's Rollout and did not stage — another
      # plan's step, one too vague to title. Those are panel lines, never
      # spec: the author sees the gap before --apply (ai-flow#233).
      class Proposal < T::Struct
        const :entries, T::Array[SubtasksSection::Entry]
        const :unstaged, T::Array[String]
      end

      # Per-entry-index possible-match suggestion lines.
      Matches = T.type_alias { T::Hash[Integer, T::Array[String]] }

      UNSTAGED_HEADER = "⚠️ Named in Rollout, not staged"

      REPOSITORY_ID_QUERY = <<~GRAPHQL
        query($owner: String!, $name: String!) {
          repository(owner: $owner, name: $name) { id }
        }
      GRAPHQL

      ISSUE_ID_QUERY = <<~GRAPHQL
        query($owner: String!, $name: String!, $number: Int!) {
          repository(owner: $owner, name: $name) { issue(number: $number) { id } }
        }
      GRAPHQL

      CREATE_SUB_ISSUE_MUTATION = <<~GRAPHQL
        mutation($repositoryId: ID!, $title: String!, $body: String!, $parentIssueId: ID!) {
          createIssue(input: { repositoryId: $repositoryId, title: $title, body: $body, parentIssueId: $parentIssueId }) {
            issue { number url }
          }
        }
      GRAPHQL

      # The discovery pool stays bounded so the propose prompt cannot balloon
      # on issue-heavy orgs.
      DISCOVERY_POOL_LIMIT = 30

      # @param context [AiFlow::Context]
      # @param github [AiFlow::GitHub]
      # @param agent [AiFlow::Agent]
      # @param result_writer [AiFlow::ResultWriter]
      # @param workdir [String]
      sig do
        params(
          context: Context,
          github: GitHub,
          agent: Agent,
          result_writer: ResultWriter,
          workdir: String,
        ).void
      end
      def initialize(context:, github:, agent:, result_writer:, workdir:)
        @context = context
        @github = github
        @agent = agent
        @result_writer = result_writer
        @workdir = workdir
        # Memoized GraphQL node-id lookups (see repository_node_id /
        # parent_node_id) — read once per created sub-issue.
        @repository_node_ids = T.let({}, T::Hash[String, String])
        @parent_node_id = T.let(nil, T.nilable(String))
      end

      # @param segment [CommentParser::Segment]
      # @return [void]
      sig { params(segment: CommentParser::Segment).void }
      def run(segment)
        dry = segment.flags.include?("--dry")
        apply_flag = segment.flags.include?("--apply")
        raise CommentParser::ParseError, "/split takes --dry or --apply, not both." if dry && apply_flag

        parent = @github.issue(@context.owner_repo, @context.number)
        existing = @github.sub_issues(@context.owner_repo, @context.number)

        result =
          if apply_flag
            apply_summary(apply(parent, SubtasksSection.parse_spec(parent.body), existing))
          elsif dry
            proposal, matches = propose(parent, existing, segment)
            stage_spec(parent, proposal.entries, matches)
            dry_summary(proposal, matches, existing)
          else
            proposal, matches = propose(parent, existing, segment)
            stage_spec(parent, proposal.entries, matches)
            staged = @github.issue(@context.owner_repo, @context.number)
            apply_summary(apply(staged, proposal.entries, existing), unstaged: proposal.unstaged)
          end

        @result_writer.write(@context, [[segment, result]])
      end

      private

      # ---- Propose phase (the only agent call) ----

      # @return [Array(Proposal, Hash)] the proposal (entries normalized)
      #   and per-index possible-match suggestion lines
      sig do
        params(parent: GitHub::Issue, existing: T::Array[GitHub::Issue], segment: CommentParser::Segment)
          .returns([Proposal, Matches])
      end
      def propose(parent, existing, segment)
        menu = repo_menu(parent)
        pool = discovery_pool(menu, parent, existing)
        prompt = propose_prompt(parent, existing, segment, menu, pool)
        proposal = begin
          parse_proposal(launch_proposal(prompt))
        rescue SubtasksSection::Error => refusal
          # The schema's refusals (a title past the PR cap, a malformed
          # key) are constraints the agent satisfies once told which entry
          # failed; one repair round carries the refusal back rather than
          # losing the pass (ai-flow#162). A second refusal propagates —
          # bounded, not a loop.
          parse_proposal(launch_proposal(repair_prompt(prompt, refusal)))
        end
        [proposal, possible_matches(proposal.entries, pool)]
      end

      # @return [String] the agent's raw output for a propose prompt
      sig { params(prompt: String).returns(String) }
      def launch_proposal(prompt)
        @agent.launch(prompt: prompt, workdir: @workdir, command: Command::Split.new)
      end

      # @return [String] the propose prompt with the refusal appended
      sig { params(prompt: String, refusal: SubtasksSection::Error).returns(String) }
      def repair_prompt(prompt, refusal)
        <<~PROMPT
          #{prompt}

          Your previous proposal was refused: #{refusal.message}

          Return the FULL corrected list (every subtask, not just the one that failed), in the same JSON shape.
        PROMPT
      end

      # @return [String] the propose pass's prompt
      sig do
        params(
          parent: GitHub::Issue,
          existing: T::Array[GitHub::Issue],
          segment: CommentParser::Segment,
          menu: T::Array[String],
          pool: T::Array[GitHub::Issue],
        ).returns(String)
      end
      def propose_prompt(parent, existing, segment, menu, pool)
        existing_list = existing.map { |issue| "- #{issue.repo}##{issue.number} #{issue.title} (#{issue.state})" }.join("\n")
        <<~PROMPT
          You are ai-flow, splitting a plan into well-isolated subtasks.

          PARENT ISSUE: #{parent.title}
          <<<BODY>>>
          #{PlanBody.from_issue_body(parent.body)}
          <<<END BODY>>>

          EXISTING SUB-ISSUES:
          #{existing_list.empty? ? "(none)" : existing_list}

          REPOSITORIES (route each subtask to the repo its work lands in):
          #{menu_descriptions(menu)}

          POSSIBLY RELATED OPEN ISSUES (a subtask already tracked by one of these should carry "existing" instead of being re-created):
          #{pool_descriptions(pool)}

          #{segment.instruction.empty? ? "" : "Additional instruction: #{segment.instruction}"}

          Propose the FULL desired set of subtasks (not a delta): well-isolated, independently buildable where possible. Do NOT write subtask bodies — the parent plan is the spec, and sub-issues are thin tracking shards of it, so each title must be self-explanatory about its scope and at most #{GitHub::Title::LIMIT} characters (it becomes the PR title). Route each subtask to the repository its work lands in ("repo"). When a subtask depends on another, reference it by its 0-based index in your list. Reuse the exact title of any existing sub-issue that should stay — titles are the reconciliation key. If integration work across subtasks is needed, include a final integration subtask depending on the others. A step the plan describes as a human action rather than code — a repository ruleset or setting, a permission grant, an App installation, a secret — is still a subtask (dependents wait on it) but carries "manual": true: it is assigned to the plan's champion, no agent is dispatched at it; the human does it and closes the issue.

          The plan's Rollout section (under Tech design) names acts its implementation table may not carry as rows — a release gate, an "every host upgraded" or "every adopter done" check, a repository setting, an adopter's switch that ships as a release. Read it after the table, its Order paragraph in particular. Every act it names that no table row covers is a subtask too: stage it, "manual": true when a human does it, with "depends_on" inferred from the Order paragraph — what the Order says comes before it — and the entries the Order says wait on it depending on it. An act you cannot stage — another plan's step, one too vague to title — goes in "unstaged" as one line naming it and why, so the author sees the gap before --apply. "unstaged" is [] when the Rollout names nothing the table lacks.

          OUTPUT FORMAT — exactly one JSON object, no other text ("depends_on", "existing" and "manual" are optional):
          {"subtasks": [{"title": "…", "repo": "owner/repo", "depends_on": [0, 2], "existing": "owner/repo#12", "manual": false}, …], "unstaged": ["…"]}
        PROMPT
      end

      # The full menu, never a blindfolded subset: repos without the App are
      # shown with the consequence spelled out, and deterministic Ruby
      # enforces the fallback at apply time.
      #
      # @return [String]
      sig { params(menu: T::Array[String]).returns(String) }
      def menu_descriptions(menu)
        installed = installed_repos
        menu.map do |repo|
          note = installed.include?(repo) ? "" : " (ai-flow App not installed — a subtask routed here is created on the parent's repo with an `Intended repo:` note)"
          "- #{repo}#{note}"
        end.join("\n")
      end

      # @return [String]
      sig { params(pool: T::Array[GitHub::Issue]).returns(String) }
      def pool_descriptions(pool)
        return "(none)" if pool.empty?

        pool.map { |issue| "- #{issue.repo}##{issue.number} #{issue.title}" }.join("\n")
      end

      # A `Target repos:` line narrows the menu (declared scope); otherwise
      # every repo of the parent's owner is on it. The parent's repo is
      # always present — it is the routing fallback.
      #
      # @return [Array<String>]
      sig { params(parent: GitHub::Issue).returns(T::Array[String]) }
      def repo_menu(parent)
        targets = (parent.body[/^Target repos?:\s*(.+)$/, 1] || "")
                  .split(",").map(&:strip).reject(&:empty?)
        return targets | [@context.owner_repo] unless targets.empty?

        owner = T.must(@context.owner_repo.split("/", 2).first)
        @github.owner_repos(owner) | [@context.owner_repo]
      end

      # Repos sub-issues can actually be created in. The parent's repo is
      # always routable (we are acting on it right now), which also keeps
      # local token-mode runs functional when the installation listing is
      # unavailable.
      #
      # @return [Array<String>]
      sig { returns(T::Array[String]) }
      def installed_repos
        @github.app_installed_repos | [@context.owner_repo]
      end

      # Open issues from the menu repos that share a keyword with the plan —
      # the pool the agent (and the post-proposal matcher) checks before
      # minting duplicates.
      #
      # @return [Array<GitHub::Issue>]
      sig do
        params(menu: T::Array[String], parent: GitHub::Issue, existing: T::Array[GitHub::Issue])
          .returns(T::Array[GitHub::Issue])
      end
      def discovery_pool(menu, parent, existing)
        existing_refs = existing.map { |issue| [issue.repo, issue.number] }
        keywords = discovery_keywords(parent)
        menu.flat_map { |repo| readable_open_issues(repo) }
            .reject { |issue| issue.repo == @context.owner_repo && issue.number == @context.number }
            .reject { |issue| existing_refs.include?([issue.repo, issue.number]) }
            .select { |issue| keywords.any? { |keyword| issue.title.downcase.include?(keyword) } }
            .first(DISCOVERY_POOL_LIMIT)
      end

      # The menu shows every owner repo, but the token may not read all of
      # them (App not installed there) — an unreadable pool repo is skipped,
      # not fatal.
      #
      # @return [Array<GitHub::Issue>]
      sig { params(repo: String).returns(T::Array[GitHub::Issue]) }
      def readable_open_issues(repo)
        @github.open_issues(repo)
      rescue GitHub::Error
        []
      end

      # Keywords come from the plan's title and headings — the body prose
      # would match everything.
      #
      # @return [Array<String>]
      sig { params(parent: GitHub::Issue).returns(T::Array[String]) }
      def discovery_keywords(parent)
        headings = parent.body.scan(/^#+\s+(.+)$/).flatten
        # T.cast: a group-free scan always yields strings, but the stdlib RBI
        # types it for the grouped case too.
        T.cast(
          [parent.title, *headings].join(" ").downcase.scan(/[a-z0-9][a-z0-9-]{3,}/),
          T::Array[String],
        ).uniq
      end

      # The output is the `{"subtasks": […], "unstaged": […]}` object; a
      # bare array is read as a proposal that left nothing out, since the
      # entries are the one part the spec is made of.
      #
      # @return [Proposal] entries normalized through the section schema
      #   (same shape a hand-edited spec parses to), repo defaulted to the
      #   parent's, plus the Rollout acts the agent named and did not stage
      sig { params(output: String).returns(Proposal) }
      def parse_proposal(output)
        json = output[/[\[{].*[\]}]/m]
        raise Agent::Error, "the agent returned no subtask JSON:\n#{output}" unless json

        parsed = JSON.parse(json)
        raw_entries, unstaged = parsed.is_a?(Hash) ? [parsed["subtasks"], parsed.fetch("unstaged", [])] : [parsed, []]
        unless raw_entries.is_a?(Array) && unstaged.is_a?(Array) && unstaged.all?(String)
          raise Agent::Error,
            "the agent's proposal is not {\"subtasks\": [...], \"unstaged\": [...]}:\n#{output}"
        end

        entries = raw_entries.map do |raw|
          entry = SubtasksSection.validate_entry(raw)
          entry.repo = @context.owner_repo if entry.repo.empty?
          entry
        end
        Proposal.new(entries: entries, unstaged: unstaged)
      end

      # Deterministic second discovery pass: title-similarity suggestions the
      # human resolves during the body review — annotations, never decisions.
      #
      # @return [Hash{Integer => Array<String>}]
      sig do
        params(entries: T::Array[SubtasksSection::Entry], pool: T::Array[GitHub::Issue]).returns(Matches)
      end
      def possible_matches(entries, pool)
        entries.each_with_index.with_object({}) do |(entry, index), matches|
          next if entry.existing

          similar = pool.select { |issue| similar_title?(entry.title, issue.title) }
          next if similar.empty?

          matches[index] = similar.first(3).map { |issue| "#{issue.repo}##{issue.number} #{issue.title.to_json}" }
        end
      end

      # @return [Boolean] whether two titles overlap enough to flag
      sig { params(title: String, candidate: String).returns(T::Boolean) }
      def similar_title?(title, candidate)
        title_words = PlanBody.normalize(title).split.uniq
        candidate_words = PlanBody.normalize(candidate).split.uniq
        overlap = (title_words & candidate_words).size
        overlap >= 2 && overlap >= ([title_words.size, candidate_words.size].min * 0.6).ceil
      end

      # ---- Staging (the --dry write) ----

      # @return [void]
      sig do
        params(parent: GitHub::Issue, entries: T::Array[SubtasksSection::Entry], matches: Matches).void
      end
      def stage_spec(parent, entries, matches)
        snapshot = PlanBody.from_issue_body(parent.body)
        section = SubtasksSection.render_spec(entries, possible_matches: matches)
        guarded_patch(snapshot, SubtasksSection.replace(snapshot, section))
      end

      # One guarded PATCH, same race window as Batch: refetch and refuse when
      # the body moved since the snapshot.
      #
      # @return [void]
      sig { params(snapshot: String, new_body: String).void }
      def guarded_patch(snapshot, new_body)
        current = @github.issue(@context.owner_repo, @context.number)
        if PlanBody.from_issue_body(current.body) != snapshot
          raise GitHub::Error,
            "the plan body changed while /split was running — nothing was written; retry"
        end

        @github.update_issue_body(@context.owner_repo, @context.number, body: new_body)
      end

      # ---- Apply phase (no agent — pure Ruby over the frozen spec) ----

      # @return [Report] the reconciliation report
      sig do
        params(
          parent: GitHub::Issue,
          entries: T::Array[SubtasksSection::Entry],
          existing: T::Array[GitHub::Issue],
        ).returns(Report)
      end
      def apply(parent, entries, existing)
        snapshot = PlanBody.from_issue_body(parent.body)
        champion = champion_for(parent, entries)
        report = Report.new
        refs = entries.each_with_index.to_h do |entry, index|
          [index, resolve_entry(entry, existing, report)]
        end

        assign_manual_entries(entries, refs, existing, champion)
        record_edges(entries, refs, report)
        close_stale(entries, existing, refs, report)
        delete_section(snapshot)
        report
      end

      # The human a `manual:` entry is assigned to — the plan's champion.
      # Resolved before anything is created: a spec with a manual entry and
      # a plan without a champion is a refusal, not a half-applied split.
      #
      # @return [String, nil] the champion's login; nil when no entry needs one
      sig { params(parent: GitHub::Issue, entries: T::Array[SubtasksSection::Entry]).returns(T.nilable(String)) }
      def champion_for(parent, entries)
        manual = entries.find(&:manual)
        return nil unless manual

        PlanBody.champion(parent.body) or raise SubtasksSection::Error,
          "#{manual.title.inspect} is a manual step, and a manual step is assigned to the plan's champion — " \
          "this plan names none. Add a `Champion:` line under `## Team` and re-run `/split --apply`."
      end

      # @return [IssueRef] where the entry resolved to
      sig do
        params(entry: SubtasksSection::Entry, existing: T::Array[GitHub::Issue], report: Report)
          .returns(IssueRef)
      end
      def resolve_entry(entry, existing, report)
        ref =
          if entry.existing
            adopt_or_reference(entry, existing)
          elsif (match = existing.find { |issue| issue.title == entry.title })
            IssueRef.new(repo: match.repo, number: match.number,
              url: match.html_url, disposition: Disposition::Kept.new)
          else
            create_sub_issue(entry, report)
          end
        report.record(Report::Row.new(entry: entry, ref: ref))
        ref
      end

      # A parentless `existing:` issue is adopted as a native sub-issue; one
      # already owned by another parent (GitHub allows one parent per issue)
      # is referenced: reported on the panel, never reparented, and it gates
      # its dependents only through their blocked_by edges.
      #
      # @return [IssueRef] the ref with its disposition
      sig { params(entry: SubtasksSection::Entry, existing: T::Array[GitHub::Issue]).returns(IssueRef) }
      def adopt_or_reference(entry, existing)
        # T.must: resolve_entry only routes here when `existing:` is present.
        repo, number = parse_issue_ref(T.must(entry.existing))
        disposition =
          if existing.any? { |issue| issue.repo == repo && issue.number == number }
            Disposition::Kept.new
          else
            begin
              rest_id = @github.api("repos/#{repo}/issues/#{number}").fetch("id")
              @github.add_sub_issue(@context.owner_repo, @context.number, rest_id)
              Disposition::Adopted.new
            rescue GitHub::Error
              Disposition::Referenced.new
            end
          end
        IssueRef.new(
          repo: repo, number: number,
          url: "https://github.com/#{repo}/issues/#{number}", disposition: disposition,
        )
      end

      # Reality enforcement, never judgment: a repo without the App cannot
      # receive the issue, so it is created on the parent's repo with an
      # `Intended repo:` note and a panel warning — never a silent reroute.
      # The body is a thin template (the parent plan is the spec): the
      # `Part of` line is human-facing decoration — /build trusts the native
      # parent relationship, not prose. Bespoke context belongs on the
      # created sub-issue, added after apply.
      #
      # @return [IssueRef] the created issue's ref
      sig { params(entry: SubtasksSection::Entry, report: Report).returns(IssueRef) }
      def create_sub_issue(entry, report)
        target = entry.repo
        body = "Part of #{@context.owner_repo}##{@context.number}.\n"
        unless installed_repos.include?(target)
          report.warnings << "#{target} has no ai-flow App installation — created #{entry.title.inspect} " \
                             "on #{@context.owner_repo} instead (`Intended repo: #{target}`); " \
                             "install the App there and re-run /split to move it."
          body = "#{body.rstrip}\n\nIntended repo: #{target}\n"
          target = @context.owner_repo
        end

        data = @github.graphql(CREATE_SUB_ISSUE_MUTATION, {
          repositoryId: repository_node_id(target),
          title: entry.title,
          body: body,
          parentIssueId: parent_node_id,
        })
        issue = data.fetch("createIssue").fetch("issue")
        IssueRef.new(
          repo: target, number: issue.fetch("number"), url: issue.fetch("url"),
          disposition: Disposition::Created.new,
        )
      end

      # A manual entry is the champion's: assigned on every issue that is
      # this plan's (created, adopted, kept) and not already held by someone
      # — a human who took a step keeps it. A referenced issue is another
      # plan's; its assignees are not ours to set. Additive and idempotent,
      # so a re-run after a failed grant converges.
      #
      # @return [void]
      sig do
        params(
          entries: T::Array[SubtasksSection::Entry],
          refs: T::Hash[Integer, IssueRef],
          existing: T::Array[GitHub::Issue],
          champion: T.nilable(String),
        ).void
      end
      def assign_manual_entries(entries, refs, existing, champion)
        return unless champion

        entries.each_with_index do |entry, index|
          ref = refs.fetch(index)
          next unless entry.manual
          next if ref.disposition.is_a?(Disposition::Referenced)
          next if held?(ref, existing)

          begin
            @github.assign_issue(ref.repo, ref.number, assignees: [champion])
          rescue GitHub::Error => e
            raise GitHub::Error,
              "#{ref.ref} (#{entry.title.inspect}) is a manual step and @#{champion} cannot be assigned to it " \
              "(#{e.message}) — grant @#{champion} access to #{ref.repo} and re-run `/split --apply`; " \
              "until then /build --split would treat it as an agent's step"
          end
          ref.assigned_to = champion
        end
      end

      # @return [Boolean] whether the issue already has a human assignee
      sig { params(ref: IssueRef, existing: T::Array[GitHub::Issue]).returns(T::Boolean) }
      def held?(ref, existing)
        return false if ref.disposition.is_a?(Disposition::Created)

        issue = existing.find { |candidate| candidate.repo == ref.repo && candidate.number == ref.number } ||
          @github.issue(ref.repo, ref.number)
        issue.assigned?
      end

      # Second pass, once every index has a number: each `depends_on` becomes
      # a native `blocked_by` edge on the dependent — the record /build
      # --split orders waves from. Edges already present on a kept or
      # adopted issue are not re-added; a referenced issue is another plan's
      # and gets none. An edge GitHub refuses (the blocker is unreadable by
      # the App, or under another owner) is a panel warning: the dependent
      # exists, the orchestrator just will not wait on that blocker.
      #
      # @return [void]
      sig do
        params(entries: T::Array[SubtasksSection::Entry], refs: T::Hash[Integer, IssueRef], report: Report).void
      end
      def record_edges(entries, refs, report)
        entries.each_with_index do |entry, index|
          ref = refs.fetch(index)
          next if ref.disposition.is_a?(Disposition::Referenced)

          dependencies = entry.depends_on.filter_map { |dep_index| refs[dep_index] }
          next if dependencies.empty?

          present = ref.disposition.is_a?(Disposition::Created) ? [] : @github.blocked_by(ref.repo, ref.number).map(&:ref)
          missing, held = dependencies.partition { |dep| !present.include?(dep.ref) }
          report.edges.present += held.size
          missing.each do |dep|
            @github.add_blocked_by(ref.repo, ref.number, blocking_repo: dep.repo, blocking_number: dep.number)
            report.edges.recorded += 1
          rescue GitHub::Error => e
            report.edges.refused += 1
            report.warnings << "could not record #{ref.ref} as blocked by #{dep.ref} (#{e.message}) — " \
                               "/build --split will not wait on it; add the dependency by hand once the App can read it."
          end
        end
      end

      # Close-with-comment, never delete: open sub-issues absent from the
      # spec are stale. Repo-aware — a cross-repo sub-issue closes in its own
      # repo.
      #
      # @return [void]
      sig do
        params(
          entries: T::Array[SubtasksSection::Entry],
          existing: T::Array[GitHub::Issue],
          refs: T::Hash[Integer, IssueRef],
          report: Report,
        ).void
      end
      def close_stale(entries, existing, refs, report)
        specified = refs.values.map { |ref| [ref.repo, ref.number] }
        stale = existing.select do |issue|
          issue.open? && !specified.include?([issue.repo, issue.number])
        end
        stale.each do |issue|
          @github.close_issue(
            issue.repo, issue.number,
            comment: "Closed by /split reconciliation: no longer part of the parent plan's subtask set.",
          )
        end
        report.closed.concat(stale)
      end

      # Canonicity transfer: the spec is spent, the sub-issues (relationship,
      # edges, assignees) are the record from here on, and the body holds
      # nothing about the decomposition that could go stale.
      #
      # @return [void]
      sig { params(snapshot: String).void }
      def delete_section(snapshot)
        guarded_patch(snapshot, SubtasksSection.remove(snapshot))
      end

      # ---- Result panels ----

      # @param unstaged [Array<String>] the Rollout acts the propose pass
      #   left out — bare /split's, since --apply alone has no proposal;
      #   the section is gone by now, so the remedy is by hand
      # @return [String]
      sig { params(report: Report, unstaged: T::Array[String]).returns(String) }
      def apply_summary(report, unstaged: [])
        sections = [
          ["created", report.created], ["adopted", report.adopted],
          ["referenced", report.referenced], ["kept", report.kept]
        ]
        counts = (sections.map { |label, rows| "#{label} #{rows.size}" } +
                  ["closed #{report.closed.size}"]).join(", ")
        lines = ["✅ **/split** — applied the subtask spec (#{counts})"]
        sections.each do |label, rows|
          rows.each do |row|
            lines << "- #{label} [#{row.ref.ref} #{row.entry.title}](#{row.ref.url})#{manual_suffix(row)}"
          end
        end
        report.closed.each { |issue| lines << "- closed #{issue.repo}##{issue.number} #{issue.title} (stale)" }
        report.warnings.each { |warning| lines << "\n⚠️ #{warning}" }
        lines.concat(unstaged_lines(unstaged, "file each by hand as a sub-issue of this plan"))
        lines << "\n#{edges_line(report)}"
        lines.join("\n")
      end

      # The acts the agent found in the Rollout and did not stage, with the
      # phase's remedy (ai-flow#233). Leaving one out stays the author's
      # call — the panel only makes it a call made knowingly.
      #
      # @param unstaged [Array<String>] one line per act, the agent's words
      # @param remedy [String] how this phase's author closes the gap
      # @return [Array<String>] panel lines; none when nothing was left out
      sig { params(unstaged: T::Array[String], remedy: String).returns(T::Array[String]) }
      def unstaged_lines(unstaged, remedy)
        return [] if unstaged.empty?

        ["\n#{UNSTAGED_HEADER} — #{remedy}, or leave it out knowingly:"] + unstaged.map { |act| "- #{act}" }
      end

      # The panel's last line. A spec that declares dependencies and an
      # apply that left none on the sub-issues is not a count of zero but
      # a warning: /build --split orders waves from these edges, so a
      # plan without them dispatches as one wave.
      #
      # @return [String]
      sig { params(report: Report).returns(String) }
      def edges_line(report)
        return report.edges.to_s unless report.dependencies_declared? && report.edges.none_held?

        "⚠️ #{report.edges} — the spec declares dependencies, yet no sub-issue is blocked by another, " \
          "so /build --split would dispatch them all in one wave; add the *blocked by* edges on the sub-issues " \
          "by hand before `/build --split`."
      end

      # What the panel says about a manual entry: who holds it now. The
      # assignee is the record; this is the one place the word "manual"
      # still appears after apply.
      #
      # @return [String] "" for an agent's entry
      sig { params(row: Report::Row).returns(String) }
      def manual_suffix(row)
        return "" unless row.entry.manual
        return " — manual, assigned to @#{row.ref.assigned_to}" if row.ref.assigned_to
        return " — manual (another plan's issue; assign it there)" if row.ref.disposition.is_a?(Disposition::Referenced)

        " — manual, already held"
      end

      # The dry panel is the review surface before the one mutation --apply
      # makes, so it has to show what that mutation will do: each entry's
      # 0-based index (the `depends_on` key in the spec), its dependency
      # edges, and for an `existing:` ref the disposition apply will reach
      # — adopt (a reparent), link, or keep — in apply_summary's own words.
      # The Rollout acts left out close the panel: they are the one thing
      # --apply will not do that the author may have expected.
      #
      # @return [String]
      sig do
        params(proposal: Proposal, matches: Matches, existing: T::Array[GitHub::Issue]).returns(String)
      end
      def dry_summary(proposal, matches, existing)
        entries = proposal.entries
        lines = ["📋 **/split --dry** — staged #{entries.size} subtasks in the `#{SubtasksSection::HEADER}` section"]
        entries.each_with_index do |entry, index|
          line = "- [#{index}] #{entry.repo} — #{entry.title}"
          line += " — #{existing_disposition(T.must(entry.existing), existing)}" if entry.existing
          line += " — manual (a human step; /build --split will not dispatch it)" if entry.manual
          line += " → after #{entry.depends_on.map { |dep| "[#{dep}]" }.join(", ")}" unless entry.depends_on.empty?
          lines << line
        end
        unless matches.empty?
          lines << "\n#{matches.values.sum(&:size)} possible existing match(es) annotated in the section — promote them into `existing:` or delete the comments."
        end
        lines.concat(unstaged_lines(proposal.unstaged, "add each to the `#{SubtasksSection::HEADER}` section before `/split --apply`"))
        lines << "\nReview and edit the section, then comment `/split --apply`."
        lines.join("\n")
      end

      # What --apply will do with an `existing:` ref, predicted from the
      # child's native parent (adopt_or_reference learns it the hard way,
      # from the adoption call failing). An unreadable parent (no App access
      # on that repo) is said so, never promised as a clean adopt.
      #
      # @param ref [String] `owner/repo#n`
      # @param existing [Array<GitHub::Issue>] this plan's current sub-issues
      # @return [String] the suffix for the dry line
      sig { params(ref: String, existing: T::Array[GitHub::Issue]).returns(String) }
      def existing_disposition(ref, existing)
        repo, number = parse_issue_ref(ref)
        return "kept #{ref} (already a sub-issue of this plan)" if existing.any? { |issue| issue.repo == repo && issue.number == number }

        parent = @github.parent_issue(repo, number)
        return "will adopt #{ref} (parentless)" unless parent

        "will link #{ref} (owned by #{parent.repo}##{parent.number})"
      rescue GitHub::Error
        "will adopt? #{ref} (parent unreadable)"
      end

      # @return [Array(String, Integer)]
      sig { params(ref: String).returns([String, Integer]) }
      def parse_issue_ref(ref)
        # T.must: an `existing:` ref passed validate_entry's owner/repo#n
        # shape check, so both parts are present.
        repo, number = ref.split("#", 2)
        [T.must(repo), Integer(T.must(number))]
      end

      # @return [String] GraphQL node id, memoized per repo
      sig { params(owner_repo: String).returns(String) }
      def repository_node_id(owner_repo)
        @repository_node_ids[owner_repo] ||= begin
          owner, name = owner_repo.split("/", 2)
          @github.graphql(REPOSITORY_ID_QUERY, { owner: owner, name: name }).fetch("repository").fetch("id")
        end
      end

      # @return [String] the parent issue's GraphQL node id
      sig { returns(String) }
      def parent_node_id
        @parent_node_id ||= begin
          owner, name = @context.owner_repo.split("/", 2)
          @github.graphql(ISSUE_ID_QUERY, { owner: owner, name: name, number: @context.number })
                 .fetch("repository").fetch("issue").fetch("id")
        end
      end
    end
  end
end
