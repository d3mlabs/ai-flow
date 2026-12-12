# typed: strict
# frozen_string_literal: true

require "fileutils"
require "tmpdir"

module AiFlow
  module Commands
    # /learn — capture a lesson as a learning (an index line in
    # .cursor/rules/learnings-index.mdc plus a detail skill under
    # .cursor/skills/learnings/<slug>/), landed as a proposal PR the human
    # merges. The GitHub-comment twin of dev's capture-learning skill: same
    # distillation rubric, same output shape, one pipeline behind both.
    #
    # Four forms (plans#13, ai-flow#15):
    # - **dictated** (`/learn <statement>`): the human already distilled the
    #   lesson; the agent only formats it into the two-tier shape, dedups
    #   against the existing corpus, and applies the scope rubric. Works from
    #   any comment surface — its source is the single comment, so it opens a
    #   fresh draft each time.
    # - **bare sweep** (`/learn`): distill the surface's feedback — a PR's
    #   description, review threads, and conversation, or an issue's body and
    #   discussion. Re-running on the same surface refines that surface's open
    #   draft (branch ai/learn-<source>) instead of duplicating.
    # - **survey** (`/learn --scan [context…]`): input is the codebase + docs
    #   instead of review threads — seeds/refreshes the architecture section
    #   and distills practices already visible in code. Steering and targets
    #   are free text the agent judges (flags select mode only). One
    #   repo-scoped branch (ai/learn-scan), so rescans refine.
    # - **promotion** (`/learn --promote <slug>`): curation, not capture —
    #   moves an existing learning to the org tier (`knowledge_repo:` in
    #   .github/ai-flow.yml): a proposal PR adding it there, paired with a
    #   deterministic removal draft in this repo.
    #
    # This class also owns /build's build-time capture (see the capture
    # section below): same rubric, same branches, produced in the build's own
    # hot pass.
    #
    # Distillation and file-writing are the agent's (it holds the rubric and
    # the corpus); the branch, commit, and proposal-PR mechanics are the
    # script's — deterministic, like /build.
    class Learn
      extend T::Sig

      SCAN_FLAG = "--scan"
      PROMOTE_FLAG = "--promote"

      # Under the container strategy the agent can enter one tree: the
      # slot's own repo in its containerized checkout. The org knowledge
      # repo's promote pass runs in a fresh clone of another repo, which no
      # container on this host holds (plans#61: out of scope until a need
      # appears) — refused with the line, never a host-side spawn.
      class UncontainedRepoError < StandardError; end

      SKILLS_DIR = ".cursor/skills/learnings"
      INDEX_PATH = ".cursor/rules/learnings-index.mdc"

      # The declarative org-routing contract (#35): a capture pass drafts an
      # org-worthy lesson as ordinary learning files and declares it on a
      # final output line — `PROMOTE: slug-one, slug-two`. Parsing keys on
      # the contract line, never on prose (same shape as the origin-firing
      # check's FIRED line); the last declaration wins when a pass rambles
      # through several.
      PROMOTE_LINE = T.let(/^PROMOTE:\s*(.+?)\s*$/, Regexp)

      # Learning artifacts live under these trees — the per-repo layout, then
      # the org knowledge repo's root layout (index.md + skills/). The panel
      # names what changed by reading the staged file list, never by trusting
      # agent prose.
      LEARNING_PATHS = T.let(
        [
          %r{\A\.cursor/skills/(?:learnings|architecture)/([^/]+)/},
          %r{\A\.cursor/rules/learnings-index\.mdc\z},
          %r{\Askills/([^/]+)/},
          %r{\Aindex\.md\z},
        ].freeze,
        T::Array[Regexp],
      )

      # Pathspecs the /build capture extraction sweeps out of the code
      # commit (repo layout only — build capture lands in the built repo).
      CAPTURE_PATHSPECS = T.let(
        [
          INDEX_PATH,
          SKILLS_DIR,
          ".cursor/skills/architecture",
        ].freeze,
        T::Array[String],
      )

      # Every learning proposal branch this command opens starts here —
      # issue/PR captures, dictated and sweep drafts, scans, promotions.
      PROPOSAL_BRANCH_PREFIX = "ai/learn-"

      class << self
        extend T::Sig

        # Whether a branch is a learning proposal of this command's — a PR
        # on it carries learning files as its content, so a /build
        # iterating it edits them in place and captures nothing.
        #
        # @param branch [String]
        # @return [Boolean]
        sig { params(branch: String).returns(T::Boolean) }
        def proposal_branch?(branch)
          branch.start_with?(PROPOSAL_BRANCH_PREFIX)
        end
      end

      # Where a learn-form draft comes from (dictated, sweep, or scan): the
      # branch is the refine key, the marker records surface + form in the
      # PR body, the title names the proposal PR, and dictated? switches the
      # evidence framing between the human's statement and a surface sweep.
      class Source
        extend T::Sig

        sig { returns(String) }
        attr_reader :branch

        sig { returns(String) }
        attr_reader :marker

        sig { returns(String) }
        attr_reader :title

        # @param branch [String]
        # @param marker [String]
        # @param title [String]
        # @param dictated [Boolean]
        sig { params(branch: String, marker: String, title: String, dictated: T::Boolean).void }
        def initialize(branch:, marker:, title:, dictated:)
          @branch = branch
          @marker = marker
          @title = title
          @dictated = dictated
        end

        # @return [Boolean] a statement was dictated (vs a bare sweep)
        sig { returns(T::Boolean) }
        def dictated?
          @dictated
        end
      end

      # The built surface /build captures learnings from: the branch is the
      # refine key (issue-keyed, so --split sub-builds never force-push over
      # each other's drafts), ref is "owner/repo#n" for the marker, url the
      # PR-body link.
      class CaptureSource
        extend T::Sig

        sig { returns(String) }
        attr_reader :branch

        sig { returns(String) }
        attr_reader :ref

        sig { returns(String) }
        attr_reader :url

        # @param branch [String]
        # @param ref [String]
        # @param url [String]
        sig { params(branch: String, ref: String, url: String).void }
        def initialize(branch:, ref:, url:)
          @branch = branch
          @ref = ref
          @url = url
        end
      end

      # One draft pass's outcome, rendered exhaustively by learn_result.
      module DraftOutcome
        extend T::Helpers
        sealed!

        # The pass generalized nothing — a valid, common outcome.
        class Empty
          include DraftOutcome
        end

        # Learnings landed on the surface's proposal PR.
        class Drafted
          extend T::Sig
          include DraftOutcome

          sig { returns(T::Array[String]) }
          attr_reader :slugs

          sig { returns(GitHub::PullRequest) }
          attr_reader :pr

          # @param slugs [Array<String>]
          # @param pr [AiFlow::GitHub::PullRequest]
          # @param refined [Boolean]
          sig { params(slugs: T::Array[String], pr: GitHub::PullRequest, refined: T::Boolean).void }
          def initialize(slugs:, pr:, refined:)
            @slugs = slugs
            @pr = pr
            @refined = refined
          end

          # @return [Boolean] the pass refined an existing draft (vs opened one)
          sig { returns(T::Boolean) }
          def refined?
            @refined
          end
        end
      end

      # The org half of a promotion: the org-tier PR, and whether the pass
      # refined an open promotion draft or opened a new one.
      class Promotion
        extend T::Sig

        sig { returns(GitHub::PullRequest) }
        attr_reader :pr

        # @param pr [AiFlow::GitHub::PullRequest]
        # @param refined [Boolean]
        sig { params(pr: GitHub::PullRequest, refined: T::Boolean).void }
        def initialize(pr:, refined:)
          @pr = pr
          @refined = refined
        end

        # @return [Boolean] the pass refined an existing draft (vs opened one)
        sig { returns(T::Boolean) }
        def refined?
          @refined
        end
      end

      # The paired repo-local removal's outcome. Best-effort by contract —
      # a failed removal must not lose the org PR from the panel — so
      # failure is a value the panel renders, not an exception.
      module Removal
        extend T::Helpers
        sealed!

        # The removal proposal PR is open in the source repo.
        class Opened
          extend T::Sig
          include Removal

          sig { returns(GitHub::PullRequest) }
          attr_reader :pr

          # @param pr [AiFlow::GitHub::PullRequest]
          sig { params(pr: GitHub::PullRequest).void }
          def initialize(pr:)
            @pr = pr
          end
        end

        # The removal failed; the message lands on the panel as a warning.
        class Failed
          extend T::Sig
          include Removal

          sig { returns(String) }
          attr_reader :error

          # @param error [String]
          sig { params(error: String).void }
          def initialize(error:)
            @error = error
          end
        end
      end

      # One declared slug's org routing: the panel note, and whether the
      # lesson actually moved org-ward (its repo-local draft pruned). The
      # draft pipeline needs the routed slugs, not just prose: a routed
      # lesson's staged paths are prune residue, not repo-local content.
      class SlugRouting < T::Struct
        const :slug, String
        const :note, String
        const :routed, T::Boolean
      end

      # One build pass's capture in flight: seeded before the agent runs
      # (seed_capture), given its staged learning diff after the commit's
      # `git add -A` (extract_capture), consumed by land_capture. The three
      # fields always travel together — a single nilable Capture replaces
      # three ivars whose independent nils could express states that can't
      # happen.
      class Capture
        extend T::Sig

        # @return [CaptureSource] the built surface
        sig { returns(CaptureSource) }
        attr_reader :source

        # @return [AiFlow::GitHub::PullRequest, nil] the surface's open draft
        #   learning PR — nil when there is none to refine (tier-2: a real
        #   "no draft" answer)
        sig { returns(T.nilable(GitHub::PullRequest)) }
        attr_reader :existing

        # @return [String] the default branch's tip as the build checkout
        #   saw it — the commit the extracted diff is taken against, and so
        #   the only base it is guaranteed to apply to (ai-flow#112)
        sig { returns(String) }
        attr_reader :base_sha

        # @return [String, nil] the staged learning diff — nil until
        #   extract_capture runs, and when the pass wrote no learning files
        sig { returns(T.nilable(String)) }
        attr_accessor :patch

        # @param source [CaptureSource]
        # @param existing [AiFlow::GitHub::PullRequest, nil]
        # @param base_sha [String]
        sig do
          params(
            source: CaptureSource,
            existing: T.nilable(GitHub::PullRequest),
            base_sha: String,
          ).void
        end
        def initialize(source:, existing:, base_sha:)
          @source = source
          @existing = existing
          @base_sha = base_sha
          @patch = T.let(nil, T.nilable(String))
        end
      end

      # @param context [AiFlow::Context]
      # @param github [AiFlow::GitHub]
      # @param agent [AiFlow::Agent]
      # @param result_writer [AiFlow::ResultWriter]
      # @param executor [AiFlow::Executor]
      # @param workdir [String] the job's repo checkout
      # @param prefix [String] configured command prefix
      # @param org_invariants [AiFlow::OrgInvariants] injected into the prompt
      #   — the learning worktree is fresh, so the rendered org-invariants.mdc
      #   is never present (same reasoning as /build, plans#13)
      # @param provisioner [AiFlow::WorkspaceProvisioner] equips the worktree
      #   or clone before the pass
      sig do
        params(
          context: Context,
          github: GitHub,
          agent: Agent,
          result_writer: ResultWriter,
          executor: Executor,
          workdir: String,
          prefix: String,
          org_invariants: OrgInvariants,
          provisioner: WorkspaceProvisioner,
        ).void
      end
      def initialize(context:, github:, agent:, result_writer:, executor:, workdir:, prefix: "",
        org_invariants: OrgInvariants.new(executor: executor),
        provisioner: WorkspaceProvisioner.new(executor: executor))
        @context = context
        @github = github
        @agent = agent
        @result_writer = result_writer
        @executor = executor
        @workdir = workdir
        @prefix = prefix
        @org_invariants = org_invariants
        @provisioner = provisioner
        @provenance = T.let(Provenance.new(github: github, owner_repo: context.owner_repo), Provenance)
        # Build-capture in flight; nil between build passes.
        @capture = T.let(nil, T.nilable(Capture))
      end

      # @param segment [CommentParser::Segment]
      # @return [void]
      sig { params(segment: CommentParser::Segment).void }
      def run(segment)
        return scan(segment) if segment.flags.include?(SCAN_FLAG)
        return promote(segment) if segment.flags.include?(PROMOTE_FLAG)

        capture(segment)
      rescue PersistentWorkspace::BusyError => e
        # Only the container strategy's capture workspace can be held (the
        # slot's persistent tree, plans#61 D3); as for /build, the holder
        # is doing this repo's work and this pass is to be re-run — a
        # panel, not a red job.
        refuse(segment,
          "⏳ **/learn** — the persistent workspace for #{@context.owner_repo} is held by another run, so this " \
          "one did not start (#{e.message}); re-run `/learn` when it is free.")
      end

      # ---- /build build-time capture (plans#13 capture path 2) ----
      # The build pass ingested the context once, so the finished learning
      # artifacts are produced in that same pass: /build's prompt carries the
      # capture rubric (capture_prompt_section), the agent writes learning
      # files straight into the code worktree, and the commit step splits
      # them out (same mechanics as the workflows exclusion) to land on the
      # surface's own learning branch as a separate proposal PR.

      # @return [String] the rubric section /build appends to its prompts
      sig { returns(String) }
      def capture_prompt_section
        <<~SECTION.strip
          LEARNING CAPTURE (side quest — the code work above stays the priority):
          This repo keeps durable learnings: an index line in `#{INDEX_PATH}` plus a detail skill at `#{SKILLS_DIR}/<slug>/SKILL.md`. While your context is hot, distill anything from this pass that generalizes beyond the immediate diff — recurring style/API corrections, architecture constraints the feedback revealed, process rules. Diff-local fixes (typos, renames, one-off bugs) are NOT learnings, and most passes yield nothing — write learning files only when something truly generalizes.
          #{shared_rubric}
          Write the learning files directly in this checkout; the tooling automatically splits them out of the code commit into a separate learning proposal PR. If the checkout already contains learning files from this surface's open draft, they are yours to refine — or delete, if this pass dissolved their generalization.
        SECTION
      end

      # Bring an open draft's files into the build worktree so the hot pass
      # refines (or dissolves) them instead of drafting blind duplicates,
      # and pin the base the landing will start from.
      #
      # @param dir [String] the build worktree
      # @param source [CaptureSource] the built surface
      # @return [void]
      sig { params(dir: String, source: CaptureSource).void }
      def seed_capture(dir, source)
        @capture = Capture.new(
          source: source, existing: seeded_draft(dir, source), base_sha: default_branch_tip(dir),
        )
      end

      # The default branch's tip as the checkout knows it — read, not
      # re-fetched: a fetch here could already see a newer tip than the
      # one the worktree was added from (dev deps install runs in between),
      # and the landing must start exactly where the diff's preimage is. A
      # depth-1 PR checkout has no origin/<default> yet; that one miss
      # fetches it.
      #
      # @param dir [String] the build checkout
      # @return [String] a commit sha
      sig { params(dir: String).returns(String) }
      def default_branch_tip(dir)
        default = @github.default_branch(@context.owner_repo)
        sha, _err, ok = @executor.capture("git", "rev-parse", "--verify", "--quiet", "origin/#{default}", chdir: dir)
        unless ok
          run!(["git", "fetch", "origin", default], chdir: dir)
          sha, _err, ok = @executor.capture("git", "rev-parse", "--verify", "--quiet", "origin/#{default}", chdir: dir)
          raise GitHub::Error, "origin/#{default} is unknown in the build checkout after a fetch" unless ok
        end
        sha.strip
      end

      # Pull the staged learning diff out of the pending code commit — the
      # code PR and the learning PR stay separate by construction.
      #
      # @param dir [String] the build worktree, right after `git add -A`
      # @return [void]
      sig { params(dir: String).void }
      def extract_capture(dir)
        # T.must: extraction without a seeded capture is a caller bug —
        # Build guards seed/extract/land with the same capture flag.
        capture = T.must(@capture)
        capture.patch = nil
        # T.unsafe: splatting the pathspec constant into capture's rest param
        # is beyond Sorbet's static splat support (srb.help/7019).
        patch, = T.unsafe(@executor).capture(
          "git", "diff", "--cached", "--binary", "--", *CAPTURE_PATHSPECS, chdir: dir,
        )
        return if patch.strip.empty?

        capture.patch = patch
        run!(["git", "reset", "-q", "HEAD", "--", *CAPTURE_PATHSPECS], chdir: dir)
        # Working-tree restore is hygiene and best-effort: checkout errors
        # when the agent only *added* learning files, which clean covers.
        T.unsafe(@executor).capture("git", "checkout", "-q", "--", *CAPTURE_PATHSPECS, chdir: dir)
        T.unsafe(@executor).capture("git", "clean", "-fdq", "--", *CAPTURE_PATHSPECS, chdir: dir)
      end

      # Land the extracted diff as the surface's learning proposal PR — create,
      # refine (the branch is regenerated as base + current state, force
      # pushed), or close a dissolved draft (seeded files deleted by the
      # pass). Best-effort by contract: capture never fails the code build.
      #
      # @param result [String, nil] the build pass's agent output — carries
      #   the PROMOTE line when the pass declared an org-tier lesson (#35)
      # @return [String, nil] a panel note, nil when there was nothing to land
      sig { params(result: T.nilable(String)).returns(T.nilable(String)) }
      def land_capture(result: nil)
        # Consume the capture: a Build instance is reused across --split
        # sub-builds, and one build's capture must not haunt the next.
        capture = @capture
        @capture = nil
        return nil if capture.nil?

        patch = capture.patch
        existing = capture.existing
        return close_dissolved_draft(existing) if patch.nil? && existing
        return nil if patch.nil?

        note = land_patch(capture, patch, result)
        $stdout.puts note if note
        note
      rescue GitHub::Error => e
        warning = "⚠️ learning capture failed (the code change itself is unaffected): #{e.message}"
        $stdout.puts warning
        warning
      end

      # The FIX contract's reader, paired with the rubric that states it
      # (capture_prompt_section) — every surface carrying the rubric (/learn
      # and /build's capture, ai-flow#103) relays the lines the same way.
      # A pass that restates a fix yields one note. Unlike PROMOTE nothing
      # is routed: the humans at the gate file the fix.
      #
      # @param agent_output [String] the pass's result
      # @return [Array<String>] panel notes for the pass's declared FIX
      #   lines (the root-cause gate's escape hatch)
      sig { params(agent_output: String).returns(T::Array[String]) }
      def fix_notes(agent_output)
        agent_output.lines
          .filter_map { |line| AgentOutput::FIX_LINE.match(line) }
          # T.must: the group is unconditional in FIX_LINE, so a match
          # always carries it.
          .map { |match| T.must(match[1]) }
          .uniq
          .map { |proposal| "🔧 proposed root-cause fix (for a human to file): #{proposal}" }
      end

      private

      # The open learning proposal PR whose files were brought into the build
      # worktree — the hot pass refines (or dissolves) them instead of
      # drafting blind duplicates.
      #
      # @param dir [String] the build worktree
      # @param source [CaptureSource] the built surface (branch is the
      #   refine key)
      # @return [AiFlow::GitHub::PullRequest, nil] the proposal PR, nil when
      #   there is none — or when its files couldn't be fetched: without
      #   them in the tree, "the agent deleted them" can't be inferred, so
      #   forgetting the draft keeps an empty capture a no-op instead of
      #   closing a PR the agent never saw
      sig { params(dir: String, source: CaptureSource).returns(T.nilable(GitHub::PullRequest)) }
      def seeded_draft(dir, source)
        existing = @github.open_pull_request_for_head(@context.owner_repo, source.branch)
        return nil unless existing

        _out, _err, ok = @executor.capture("git", "fetch", "origin", source.branch, chdir: dir)
        return nil unless ok

        # T.unsafe: splatting the pathspec constant into capture's rest param
        # is beyond Sorbet's static splat support (srb.help/7019).
        T.unsafe(@executor).capture(
          "git", "checkout", "origin/#{source.branch}", "--", *CAPTURE_PATHSPECS, chdir: dir,
        )
        existing
      end

      # ---- Dictated + bare sweep ----

      # @param segment [CommentParser::Segment]
      # @return [void]
      sig { params(segment: CommentParser::Segment).void }
      def capture(segment)
        source = source_descriptor(segment)
        draft(segment, source, learn_prompt(segment, source))
      end

      # The branch + marker naming per form (the branch is the refine key;
      # the marker records the source surface and form in the PR body).
      #
      # @return [Source]
      sig { params(segment: CommentParser::Segment).returns(Source) }
      def source_descriptor(segment)
        repo_ref = "#{@context.owner_repo}##{@context.number}"
        if dictated?(segment)
          # Source is the single comment, so each dictation is its own draft.
          Source.new(branch: "ai/learn-c#{@context.comment_id}", marker: "learned-from: #{repo_ref} (dictated)",
            title: "dictated learning", dictated: true)
        else
          Source.new(branch: surface_branch, marker: "learned-from: #{repo_ref} (learn-sweep)",
            title: "learnings from #{repo_ref}", dictated: false)
        end
      end

      # The sweep-form branch for this surface — shared with /build's
      # build-time capture, so a later /build refines the sweep's draft and
      # vice versa (the linked-update rule keys on the branch).
      #
      # @return [String]
      sig { returns(String) }
      def surface_branch
        @context.pull_request? ? "ai/learn-pr-#{@context.number}" : "ai/learn-issue-#{@context.number}"
      end

      # @return [Boolean] a statement was dictated (vs a bare surface sweep)
      sig { params(segment: CommentParser::Segment).returns(T::Boolean) }
      def dictated?(segment)
        !segment.instruction.empty?
      end

      # ---- --scan (survey) ----

      # @param segment [CommentParser::Segment]
      # @return [void]
      sig { params(segment: CommentParser::Segment).void }
      def scan(segment)
        source = Source.new(
          branch: "ai/learn-scan",
          marker: "learned-from: #{@context.owner_repo}##{@context.number} (scan)",
          title: "learnings from a codebase survey",
          dictated: false,
        )
        draft(segment, source, scan_prompt(segment))
      end

      # @return [String] the survey pass's prompt
      sig { params(segment: CommentParser::Segment).returns(String) }
      def scan_prompt(segment)
        <<~PROMPT
          You are ai-flow, surveying this repository checkout to capture durable learnings.

          #{learning_definition}

          SURVEY MISSION — the input is the codebase and its docs, not review threads: distill what is already true. Architecture knowledge first — module ownership, layering rules, key seams — as digest skills under `.cursor/skills/architecture/<topic>/SKILL.md`, indexed under an `architecture` section (docs stay canonical where they exist; the digest points into them, never forks them — flag in your summary when the canonical doc itself needs a change). Then recurring coding and process practices visible in code and existing docs.

          STEERING (free text from the requesting comment — targets, focus areas, exclusions; judge and apply it):
          #{scan_steering(segment)}

          This pass writes into this checkout only. When the steering names other repositories, read them via `gh` for context and dedup, and note in your summary which deserve their own scan — never draft files for them here.

          #{org_invariants_section}#{shared_rubric}

          Dedup makes rescans cheap: unchanged areas draft nothing; changed areas draft revisions of the existing entries. If nothing new or stale turns up, WRITE NOTHING and say so.

          #{agent_rules}

          OUTPUT: a short summary — one line per learning drafted or revised (or "no learning: <why>").
        PROMPT
      end

      # @return [String]
      sig { params(segment: CommentParser::Segment).returns(String) }
      def scan_steering(segment)
        quote = segment.quote ? "Quoted context:\n#{segment.quote}\n\n" : ""
        steering = "#{quote}#{segment.instruction}".strip
        steering.empty? ? "(none — survey this repository)" : steering
      end

      # ---- --promote (org-tier curation) ----

      # @param segment [CommentParser::Segment]
      # @return [void]
      sig { params(segment: CommentParser::Segment).void }
      def promote(segment)
        knowledge_repo = RepoConfig.load(@workdir).knowledge_repo
        unless knowledge_repo
          return refuse(segment, "ℹ️ **/learn --promote** — no `knowledge_repo:` configured in " \
                                 "`#{RepoConfig::PATH}`. Add `knowledge_repo: <owner>/<repo>` naming the org " \
                                 "knowledge repo, then re-run.")
        end
        slug = promoted_slug(segment)
        return refuse(segment, "ℹ️ **/learn --promote** — name the learning: `/learn --promote <slug>`.") unless slug

        skill_path = File.join(@workdir, SKILLS_DIR, slug, "SKILL.md")
        return refuse(segment, unknown_slug_message(slug)) unless File.exist?(skill_path)

        org = promote_into_org(slug, knowledge_repo, File.read(skill_path), index_line: index_line_for(slug))
        removal = drop_local_entry(slug, org.pr)
        @result_writer.write(@context, [[segment, promote_result(slug, knowledge_repo, org, removal)]])
      rescue UncontainedRepoError => e
        refuse(segment, "ℹ️ **/learn --promote** — #{e.message}.")
      end

      # The slug is the learning's name — its skill folder. A domain prefix
      # (`testing/rspock-bare-assertions`) is accepted and dropped: folders
      # are unprefixed and unique per repo.
      #
      # @return [String, nil]
      sig { params(segment: CommentParser::Segment).returns(T.nilable(String)) }
      def promoted_slug(segment)
        token = segment.instruction.split.first.to_s.split("/").last.to_s
        token.empty? ? nil : token
      end

      # @return [String] the refusal panel, listing near matches so a typo'd
      #   slug is a one-edit fix
      sig { params(slug: String).returns(String) }
      def unknown_slug_message(slug)
        known = local_learning_slugs
        near = known.select { |name| name.include?(slug) || slug.include?(name) }
        candidates = near.empty? ? known : near
        listing =
          if candidates.empty?
            "this repo has no learnings under `#{SKILLS_DIR}/`"
          else
            "known: #{candidates.first(10).map { |name| "`#{name}`" }.join(", ")}"
          end
        "ℹ️ **/learn --promote** — no learning named `#{slug}` in #{@context.owner_repo} (#{listing})."
      end

      # @return [Array<String>]
      sig { returns(T::Array[String]) }
      def local_learning_slugs
        dir = File.join(@workdir, SKILLS_DIR)
        File.directory?(dir) ? Dir.children(dir).sort : []
      end

      # The org-side draft: an agent pass in a fresh knowledge-repo clone
      # (the App installation spans the org, same mechanics as /build's
      # cross-repo path), adapting the learning to org-general wording.
      #
      # @return [Promotion]
      sig do
        params(slug: String, knowledge_repo: String, skill_text: String, index_line: T.nilable(String))
          .returns(Promotion)
      end
      def promote_into_org(slug, knowledge_repo, skill_text, index_line:)
        if @executor.isolation&.containerized_checkout?
          raise UncontainedRepoError,
            "this slot spawns the agent inside #{@context.owner_repo}'s container, which holds no checkout of " \
            "#{knowledge_repo} — promote `#{slug}` from a host whose agent runs on the host, or draft the " \
            "org-tier lesson on #{knowledge_repo} directly"
        end

        branch = "ai/learn-promote-#{@context.owner_repo.split("/").last}-#{slug}"
        existing = @github.open_pull_request_for_head(knowledge_repo, branch)
        in_clone(knowledge_repo, branch, refine: !existing.nil?) do |clone|
          @provisioner.provision(knowledge_repo, clone)
          # policy_root: the promote pass is the tail of the source repo's
          # /learn — its model policy travels with the request, not with the
          # knowledge clone it executes in (#49).
          @agent.launch(
            prompt: promote_prompt(slug, knowledge_repo, skill_text, index_line),
            workdir: clone, command: Command::Learn.new,
            force: true, policy_root: @workdir,
          )
          @executor.refresh_auth!
          slugs = commit_learnings(clone, message: "ai-flow /learn: promote #{slug} to the org tier")
          raise GitHub::Error, "the agent staged no org learning files for `#{slug}`" if slugs.empty?

          push_branch(clone, branch)
          pr = existing || open_promotion_pr(slug, knowledge_repo, branch, origin: promotion_origin(skill_text))
          Promotion.new(pr: pr, refined: !existing.nil?)
        end
      end

      # The origin the promotion PR's learned-from marker names: the thread
      # that produced the lesson, so origin-firing replays the situation the
      # cue must fire on. The promotion-request surface is usually not that
      # thread (#52) — it only serves as the fallback when the skill's own
      # learned-from line carries no issue/PR ref (e.g. prose-only origins).
      #
      # @param skill_text [String] the promoted skill, verbatim
      # @return [String] an "owner/repo#n" ref
      sig { params(skill_text: String).returns(String) }
      def promotion_origin(skill_text)
        skill_origin_ref(skill_text) || "#{@context.owner_repo}##{@context.number}"
      end

      # The first issue/PR ref on the skill's learned-from line. Skill lines
      # are free-form and repo-local ("dev#75, root-causing …"), written in
      # the source repo — bare `repo#n` / `#n` shorthand qualifies with the
      # source repo's owner (and name), known here while the promotion still
      # has the source context at hand.
      #
      # @param skill_text [String]
      # @return [String, nil] "owner/repo#n", nil when no ref parses
      sig { params(skill_text: String).returns(T.nilable(String)) }
      def skill_origin_ref(skill_text)
        line = skill_text[/^learned-from:.*$/]
        return nil unless line

        match = %r{(?:([\w.-]+)/)?([\w.-]+)?#(\d+)}.match(line)
        return nil unless match

        source_owner, source_repo = @context.owner_repo.split("/")
        "#{match[1] || source_owner}/#{match[2] || source_repo}##{match[3]}"
      end

      # @return [String] the promotion pass's prompt
      sig do
        params(slug: String, knowledge_repo: String, skill_text: String, index_line: T.nilable(String))
          .returns(String)
      end
      def promote_prompt(slug, knowledge_repo, skill_text, index_line)
        <<~PROMPT
          You are ai-flow, promoting a learning to the org knowledge tier in this checkout of #{knowledge_repo} (layout: `index.md` at the root, detail skills at `skills/<slug>/SKILL.md`).

          THE LEARNING, verbatim from #{@context.owner_repo}:
          Index line: #{index_line || "(none found — derive one from the skill)"}
          <<<SKILL>>>
          #{skill_text}
          <<<END SKILL>>>

          Adapt it to the org tier: strip repo-specific references so the lesson reads org-general; keep its learned-from origin and note it was promoted from #{@context.owner_repo}. DEDUP first — read `index.md` and the skills under `skills/`; if an equivalent org learning exists, merge into or revise it instead of duplicating. Place the index line under the fitting domain section of `index.md` and the skill at `skills/#{slug}/SKILL.md`.

          #{agent_rules}

          OUTPUT: one line describing the promotion (placed where, merged with what).
        PROMPT
      end

      # @param root [String] where to read the index — the job checkout for
      #   --promote, the capture worktree for PROMOTE-routed lessons
      # @return [String, nil] the learning's index entry in that root's
      #   index, squished to one line
      sig { params(slug: String, root: String).returns(T.nilable(String)) }
      def index_line_for(slug, root: @workdir)
        path = File.join(root, INDEX_PATH)
        return nil unless File.exist?(path)

        entry, = split_index_entry(File.readlines(path), slug)
        entry.empty? ? nil : entry.map(&:strip).join(" ")
      end

      # @param origin [String] the "owner/repo#n" the marker names (see
      #   promotion_origin)
      # @return [AiFlow::GitHub::PullRequest] the created proposal PR
      #   (ordinary, not GitHub draft state — see open_learning_pr)
      sig do
        params(slug: String, knowledge_repo: String, branch: String, origin: String)
          .returns(GitHub::PullRequest)
      end
      def open_promotion_pr(slug, knowledge_repo, branch, origin:)
        requested_by = @context.commenter_login ? "Requested by @#{@context.commenter_login}.\n\n" : ""
        body = <<~BODY
          Promotes the `#{slug}` learning from #{@context.owner_repo} to the org tier (requested on #{source_link}).

          #{requested_by}learned-from: #{origin} (promote)
        BODY
        @github.create_pull_request(
          knowledge_repo,
          title: "ai-flow /learn: promote #{slug} from #{@context.owner_repo}",
          body: body, head: branch, base: @github.default_branch(knowledge_repo),
        )
      end

      # The paired repo-local removal — deterministic (delete the skill
      # folder, drop the index line), no agent pass. Best-effort: a failed
      # removal must not lose the org PR from the panel.
      #
      # @return [Removal]
      sig do
        params(slug: String, org_pr: GitHub::PullRequest)
          .returns(Removal)
      end
      def drop_local_entry(slug, org_pr)
        branch = "ai/learn-promote-#{slug}"
        existing = @github.open_pull_request_for_head(@context.owner_repo, branch)
        pr = in_worktree(branch, refine: false) do |worktree|
          FileUtils.rm_rf(File.join(worktree, SKILLS_DIR, slug))
          drop_index_entry(worktree, slug)
          slugs = commit_learnings(worktree, message: "ai-flow /learn: drop #{slug} (promoted to the org tier)")
          raise GitHub::Error, "nothing to remove for `#{slug}`" if slugs.empty?

          push_branch(worktree, branch)
          existing || open_removal_pr(slug, branch, org_pr)
        end
        Removal::Opened.new(pr: pr)
      rescue GitHub::Error => e
        Removal::Failed.new(error: e.message)
      end

      # @param worktree [String]
      # @param slug [String]
      # @return [void]
      sig { params(worktree: String, slug: String).void }
      def drop_index_entry(worktree, slug)
        path = File.join(worktree, INDEX_PATH)
        return unless File.exist?(path)

        _, kept = split_index_entry(File.readlines(path), slug)
        File.write(path, kept.join)
      end

      # An index entry spans lines: the `- [domain/slug]` bullet, wrapped
      # summary continuations, and the `→ …learnings/<slug>/` pointer,
      # indented under the bullet. Matching pointer-bearing lines alone
      # orphaned the wrapped summary when the entry was dropped (#48) — an
      # entry is its whole block: the bullet plus every indented line under
      # it (stray pointer lines outside a matching bullet still count).
      #
      # @param lines [Array<String>] the index file's lines
      # @param slug [String]
      # @return [Array(Array<String>, Array<String>)] the slug's entry
      #   lines, and every other line in order
      sig { params(lines: T::Array[String], slug: String).returns([T::Array[String], T::Array[String]]) }
      def split_index_entry(lines, slug)
        bullet = /\A- \[[^\]]*\/#{Regexp.escape(slug)}\]/
        in_entry = T.let(false, T::Boolean)
        lines.partition do |line|
          in_entry = line.match?(bullet) || (in_entry && line.match?(/\A[ \t]/))
          in_entry || line.include?("learnings/#{slug}/")
        end
      end

      # @return [AiFlow::GitHub::PullRequest] the created proposal PR
      #   (ordinary, not GitHub draft state — see open_learning_pr)
      sig do
        params(slug: String, branch: String, org_pr: GitHub::PullRequest)
          .returns(GitHub::PullRequest)
      end
      def open_removal_pr(slug, branch, org_pr)
        requested_by = @context.commenter_login ? "Requested by @#{@context.commenter_login}.\n\n" : ""
        body = <<~BODY
          Drops the repo-local `#{slug}` learning — promoted to the org tier by #{org_pr.html_url}. Merge after that PR lands and the knowledge sync has shipped it machine-wide.

          #{requested_by}learned-from: #{@context.owner_repo}##{@context.number} (promote)
        BODY
        @github.create_pull_request(
          @context.owner_repo,
          title: "ai-flow /learn: drop #{slug} (promoted to the org tier)",
          body: body, head: branch, base: @github.default_branch(@context.owner_repo),
        )
      end

      # @return [String]
      sig do
        params(
          slug: String,
          knowledge_repo: String,
          org: Promotion,
          removal: Removal,
        ).returns(String)
      end
      def promote_result(slug, knowledge_repo, org, removal)
        verb = org.refined? ? "refined the open org draft" : "opened an org draft"
        lines = ["✅ **/learn --promote** — `#{slug}` → #{knowledge_repo}: #{verb} #{org.pr.html_url}"]
        lines << removal_note(removal)
        lines.join("\n")
      end

      # @return [String]
      sig { params(removal: Removal).returns(String) }
      def removal_note(removal)
        case removal
        when Removal::Failed
          "⚠️ the paired repo-local removal failed: #{removal.error}"
        when Removal::Opened
          "🧹 paired removal draft in #{@context.owner_repo}: #{removal.pr.html_url} — " \
            "merge after the org PR lands and the knowledge sync ships it."
        else
          T.absurd(removal)
        end
      end

      # ---- Capture-initiated org routing (the PROMOTE contract, #35) ----
      # Capture stays a proposal source, never an admission path: routed
      # lessons are ordinary PRs on the knowledge repo, its caller runs the
      # proposal checks on them, and admission stays human merge with
      # org-tier sign-off. This widens who initiates promotion, not what
      # promotion is.

      # Routes the pass's declared org-tier lessons through the promotion
      # machinery: org proposal first, prune the local files only on
      # success — a failed routing leaves the lesson repo-local instead of
      # losing it, and never fails the capture.
      #
      # @param worktree [String] the capture worktree, after the agent pass
      # @param agent_output [String] the pass's result (carries the
      #   PROMOTE line)
      # @return [Array<SlugRouting>] one routing per declared slug
      sig { params(worktree: String, agent_output: String).returns(T::Array[SlugRouting]) }
      def route_promotions(worktree, agent_output)
        slugs = declared_promotions(agent_output)
        return [] if slugs.empty?

        knowledge_repo = RepoConfig.load(@workdir).knowledge_repo
        unless knowledge_repo
          return slugs.map do |slug|
            note = "ℹ️ `#{slug}` was judged org-tier, but no `knowledge_repo:` is configured in " \
              "`#{RepoConfig::PATH}` — kept repo-local."
            SlugRouting.new(slug: slug, note: note, routed: false)
          end
        end

        slugs.map { |slug| route_promotion(worktree, slug, knowledge_repo) }
      end

      # @return [Array<String>] slugs the pass declared on its PROMOTE line
      sig { params(agent_output: String).returns(T::Array[String]) }
      def declared_promotions(agent_output)
        match = agent_output.lines.reverse_each.filter_map { |line| PROMOTE_LINE.match(line) }.first
        return [] unless match

        # T.must: the group is unconditional in PROMOTE_LINE, so a match
        # always carries it.
        T.must(match[1]).split(",")
          .map { |slug| slug.gsub(/[`\s]/, "") }
          .reject { |slug| slug.empty? || slug == "(none)" }
      end

      # @param worktree [String]
      # @param slug [String]
      # @param knowledge_repo [String]
      # @return [SlugRouting] the slug's routing outcome
      sig { params(worktree: String, slug: String, knowledge_repo: String).returns(SlugRouting) }
      def route_promotion(worktree, slug, knowledge_repo)
        unless File.exist?(File.join(worktree, SKILLS_DIR, slug, "SKILL.md"))
          note = "ℹ️ the pass declared `PROMOTE: #{slug}` but drafted no `#{SKILLS_DIR}/#{slug}/` " \
                 "files — nothing routed."
          return SlugRouting.new(slug: slug, note: note, routed: false)
        end

        org = promote_into_org(
          slug, knowledge_repo,
          File.read(File.join(worktree, SKILLS_DIR, slug, "SKILL.md")),
          index_line: index_line_for(slug, root: worktree),
        )
        prune_local_draft(worktree, slug)
        lines = ["🌐 `#{slug}` → org-tier proposal on #{knowledge_repo}: #{org.pr.html_url}"]
        # The paired removal applies only when the learning is already
        # admitted repo-local (the job checkout has it); a fresh org-worthy
        # lesson or an org-only revision has no repo counterpart to drop.
        lines << removal_note(drop_local_entry(slug, org.pr)) if File.exist?(File.join(@workdir, SKILLS_DIR, slug, "SKILL.md"))
        SlugRouting.new(slug: slug, note: lines.join("\n"), routed: true)
      rescue GitHub::Error, UncontainedRepoError => e
        SlugRouting.new(slug: slug, note: "⚠️ org routing for `#{slug}` failed (kept repo-local): #{e.message}", routed: false)
      end

      # Drops a routed lesson from the capture worktree so the repo-local
      # proposal excludes it.
      #
      # @param worktree [String]
      # @param slug [String]
      # @return [void]
      sig { params(worktree: String, slug: String).void }
      def prune_local_draft(worktree, slug)
        FileUtils.rm_rf(File.join(worktree, SKILLS_DIR, slug))
        drop_index_entry(worktree, slug)
      end

      # ---- The shared draft pipeline (dictated, sweep, scan) ----

      # @return [void]
      sig do
        params(
          segment: CommentParser::Segment,
          source: Source,
          prompt: String,
        ).void
      end
      def draft(segment, source, prompt)
        existing = @github.open_pull_request_for_head(@context.owner_repo, source.branch)

        promotion_notes = T.let([], T::Array[String])
        fixes = T.let([], T::Array[String])
        outcome = in_worktree(source.branch, refine: !existing.nil?) do |worktree|
          scaffold_index(worktree)
          @provisioner.provision(@context.owner_repo, worktree)
          result = @agent.launch(
            prompt: prompt, workdir: worktree, command: Command::Learn.new, force: true,
          )
          # The agent may have run close to the token's lifetime; the write
          # phase (commit, push, PR) starts on a fresh mint.
          @executor.refresh_auth!
          fixes = fix_notes(result)
          routings = route_promotions(worktree, result)
          promotion_notes = routings.map(&:note)
          slugs = commit_learnings(worktree)
          next DraftOutcome::Empty.new if slugs.empty?

          # A routed lesson's staged paths are prune residue (its skill's
          # deletion, its index entry's drop), not repo-local content —
          # report only what actually stays in the repo proposal.
          drafted = slugs - routings.select(&:routed).map(&:slug)
          if routings.any?(&:routed) && named_slugs(drafted).empty?
            # The routing consumed everything the pass staged: there is no
            # repo-local proposal left. Mirror the prune onto an existing
            # draft and close it — never leave (or open) a hollow proposal.
            if existing
              push_branch(worktree, source.branch)
              @github.close_pull_request(@context.owner_repo, existing.number)
              promotion_notes << "🧹 the repo draft #{existing.html_url} emptied by the routing — closed."
            end
            next DraftOutcome::Empty.new
          end

          push_branch(worktree, source.branch)
          pr = existing || open_learning_pr(source, segment)
          DraftOutcome::Drafted.new(slugs: drafted, pr: pr, refined: !existing.nil?)
        end

        @result_writer.write(@context, [[segment, learn_result(outcome, promotion_notes, fixes)]])
      end

      # Unseeded repos get dev's canonical scaffold before the capture pass:
      # an agent-improvised index lacks the `alwaysApply: true` front matter,
      # so its learnings are never loaded in IDE sessions — written, gated,
      # merged, and never read (#33). Scaffolding is materialization, the
      # read path's job: dev owns the template (Dev::Learnings::Layout), and
      # its init is write-once, so a seeded repo is never touched.
      #
      # @param worktree [String] the capture worktree
      # @return [void]
      sig { params(worktree: String).void }
      def scaffold_index(worktree)
        return if File.exist?(File.join(worktree, INDEX_PATH))

        run!(["dev", "learnings", "init"], chdir: worktree)
      end

      # @return [String] the capture pass's prompt
      sig do
        params(segment: CommentParser::Segment, source: Source)
          .returns(String)
      end
      def learn_prompt(segment, source)
        <<~PROMPT
          You are ai-flow, capturing a durable learning in this repository checkout.

          #{learning_definition}

          #{evidence_section(segment, source)}
          #{Provenance::FENCE_RULE}

          #{org_invariants_section}#{shared_rubric}

          If nothing here generalizes into a learning, WRITE NOTHING and say so — an empty capture is a valid, common outcome.

          #{agent_rules}

          OUTPUT: a short summary — one line per learning drafted (or "no learning: <why>").
        PROMPT
      end

      # @return [String]
      sig { returns(String) }
      def learning_definition
        "A learning is one lesson materialized two ways: an index line in `#{INDEX_PATH}` (always-on " \
          "awareness) and a detail skill at `#{SKILLS_DIR}/<slug>/SKILL.md` (loaded on demand). This is " \
          "the GitHub twin of the capture-learning skill — identical rubric and output."
      end

      # The distillation + dedup + scope + format rubric every capture form
      # shares (including /build's build-time capture).
      #
      # @return [String]
      sig { returns(String) }
      def shared_rubric
        <<~RUBRIC.strip
          DISTILLATION RUBRIC — only lessons that generalize beyond the immediate diff or discussion become learnings. Three kinds, one format: coding practices (style/API corrections that recur), architecture knowledge (constraints and shapes of the system — "X must never call Y directly", "this subsystem owns that lifecycle"), and process rules. Diff-local fixes (typos, renames, one-off bugs) are NOT learnings.

          ROOT-CAUSE GATE: before recording how to cope with a failure, sharp edge, or confusing behavior, ask whether a code, test, or tooling change would remove it outright. If one would, the coping procedure is NOT the learning — capture the design rule the fix embodies (or nothing), and declare the fix on a line of your final output: `FIX: <where it lives> — <the one-line change>` (one line per fix). FIX lines are relayed to the humans at the gate, never applied. A workaround-shaped learning is valid only when its body names the root cause and why it stays unfixed.

          ENFORCEMENT GATE: a learning guards what tests cannot. If the change this pass made *enforces* the rule — a refusal path, a type, a test that goes red on violation, a `--help` line — the rule is now the code's to keep, not a learning's: writing it up again is a second copy that drifts. Ask "if this were violated tomorrow, would the suite or the typecheck catch it?" — yes means no learning from this incident alone. What a learning CAN hold is the judgement upstream of the code: the shape of the mistake that led here (a derivation treated as identity, a flag treated as idempotency), named so the next design avoids it — and only when the WIDE ANGLE below shows that shape more than once.

          WIDE ANGLE: this pass is one sample, seen from inside. Before drafting, step back and look for the pattern behind the instance in whatever evidence is at hand — recent commits and PRs, the existing index, open learning drafts. When the same friction recurs, capture the class, not the instance. Then ask where the cause lives: a failure that surfaced here but is owned by another repo's code or tooling is that repo's FIX line, not this repo's coping rule.

          Before writing, DEDUP: read `#{INDEX_PATH}` and skills under `~/.cursor/skills/` (the org tier); if an equivalent learning exists, revise it rather than adding a duplicate; if swept feedback contradicts one, edit or remove it. Revision always beats a contradictory sibling. A contradicted ORG-tier entry is fixable from here too: draft the corrected lesson in this checkout under that entry's slug and declare it on the PROMOTE line (below) — the tooling opens a revision proposal against the knowledge repo.

          SCOPE: ask whether the lesson is about THIS repo's code or about how we build software. Repo-specific lessons land here. A repo-agnostic lesson (SRP-class principles, universal testing/error-handling posture) belongs in the org knowledge tier — draft it in this checkout like any learning, and declare it on a line of your final output: `PROMOTE: <slug>` (comma-separated for several). The tooling routes declared slugs into an org-tier proposal on the knowledge repo instead of this repo's PR (paired with a repo-local removal when the learning already exists in this repo); the human gate is unchanged. Borderline calls default to repo-local: no declaration.

          FORMAT:
          - Index line under a `## <domain>` section: `- [domain/slug] One-sentence trigger. → #{SKILLS_DIR}/<slug>/`
          - Detail skill (hard cap ~40 lines): frontmatter `name` matching its folder and an imperative `description` ("MUST be used when …"); the rule in two sentences; one wrong/right pair; a `learned-from:` origin line; a `date:`.
          - Soft cap ~50 index entries: at the cap, propose a retirement, consolidation, or glob-scoped sub-index split alongside any addition.
        RUBRIC
      end

      # @return [String]
      sig { returns(String) }
      def agent_rules
        <<~RULES.strip
          Rules:
          - Write only learning files (the index and skill files). Do not create commits, branches, or PRs — the surrounding tooling owns git. Work only inside this checkout.
          - In any text destined for GitHub, reference files as GitHub URLs, never as local filesystem paths.
        RULES
      end

      # The evidence the pass distills, per form.
      #
      # @return [String]
      sig do
        params(segment: CommentParser::Segment, source: Source)
          .returns(String)
      end
      def evidence_section(segment, source)
        return "DICTATED LESSON (the human already distilled it — format, dedup, and place it):\n#{dictated_evidence(segment)}\n" if source.dictated?

        <<~EVIDENCE
          SWEEP THIS SURFACE — distill what generalizes from the #{@context.pull_request? ? "pull request" : "issue"} below. The diff and code are in this checkout; read them for what the feedback is about.
          #{surface_evidence}
        EVIDENCE
      end

      # @return [String]
      sig { params(segment: CommentParser::Segment).returns(String) }
      def dictated_evidence(segment)
        quote = segment.quote ? "Quoted context:\n#{segment.quote}\n\n" : ""
        "#{quote}#{segment.instruction}"
      end

      # PR: description + unresolved review threads + conversation. Issue:
      # body + comment discussion. Comments carry the lessons; the checkout
      # carries the code they're about. The subject body is the surface a
      # write-authorized human pointed /learn at — trusted by that act; the
      # threads and comments are auto-ingested, so they filter to
      # write-authorized authors (plans#24).
      #
      # @return [String]
      sig { returns(String) }
      def surface_evidence
        subject = @github.issue(@context.owner_repo, @context.number)
        blocks = ["#{@context.pull_request? ? "PR" : "ISSUE"} #{@context.owner_repo}##{@context.number}: #{subject.title}",
                  "<<<BODY>>>\n#{subject.body}\n<<<END BODY>>>"]
        blocks.concat(thread_blocks) if @context.pull_request?
        blocks.concat(comment_blocks)
        blocks.join("\n\n")
      end

      # @return [Array<String>] one block per thread that retains trusted
      #   comments — a fully third-party thread contributes nothing
      sig { returns(T::Array[String]) }
      def thread_blocks
        @github.unresolved_review_threads(@context.owner_repo, @context.number).filter_map do |thread|
          kept = thread.comments.select { |comment| @provenance.trusted?(comment.author) }
          next nil if kept.empty?

          conversation = kept.map { |comment| "@#{comment.author}: #{comment.body}" }.join("\n")
          "REVIEW THREAD (#{thread.path})\n#{thread.diff_hunk}\n#{conversation}"
        end
      end

      # @return [Array<String>]
      sig { returns(T::Array[String]) }
      def comment_blocks
        @github.issue_comments(@context.owner_repo, @context.number)
               .reject { |comment| comment.id == @context.comment_id }
               .reject { |comment| comment.author == CommitIdentity.bot_login }
               .select { |comment| @provenance.trusted?(comment.author) }
               .map { |comment| "Comment from @#{comment.author}:\n#{comment.body}" }
      end

      # @return [String] org invariants block with trailing blank line, empty
      #   on unconfigured machines
      sig { returns(String) }
      def org_invariants_section
        block = @org_invariants.prompt_block
        block ? "#{block}\n\n" : ""
      end

      # ---- Landing mechanics (shared by every form + build capture) ----

      # Stage the learning files in the given checkout and commit them. The
      # learning branch carries only learnings by construction, so a blanket
      # add is safe.
      #
      # @return [Array<String>] changed learning slugs (skill folders +
      #   "index" for the index edit), empty when nothing was written
      sig { params(dir: String, message: String).returns(T::Array[String]) }
      def commit_learnings(dir, message: "ai-flow /learn: capture learnings")
        run!(["git", "add", "-A"], chdir: dir)
        staged, = @executor.capture("git", "diff", "--cached", "--name-only", chdir: dir)
        slugs = learning_slugs(staged)
        # Key the "did we capture" decision on learning files, not any staged
        # path: an empty capture (nothing generalized) is the common outcome,
        # and stray non-learning writes are discarded with the worktree.
        return [] if slugs.empty?

        full_message = CommitIdentity.message_with_requester(message, @context)
        run!(["git", *CommitIdentity.git_flags(@github), "commit", "-m", full_message], chdir: dir)
        slugs
      end

      # @param staged [String] git diff --cached --name-only output
      # @return [Array<String>] deduped slugs, "index" standing in for the
      #   index-line edit
      sig { params(staged: String).returns(T::Array[String]) }
      def learning_slugs(staged)
        staged.split("\n").each_with_object(T.let([], T::Array[String])) do |path, slugs|
          LEARNING_PATHS.each do |pattern|
            match = pattern.match(path)
            next unless match

            slugs << (match[1] || "index")
          end
        end.uniq
      end

      # Proposals open as ordinary PRs, not GitHub draft state: they are
      # ready for the gate's attention, and draft state would mute
      # CODEOWNERS review requests while reading as not-ready. If
      # unsolicited proposals ever get noisy, `draft: true` on these
      # creations is the ready-made valve.
      #
      # @return [AiFlow::GitHub::PullRequest] the created proposal PR
      sig do
        params(source: Source, segment: CommentParser::Segment)
          .returns(GitHub::PullRequest)
      end
      def open_learning_pr(source, segment)
        requested_by = @context.commenter_login ? "Requested by @#{@context.commenter_login}.\n\n" : ""
        body = <<~BODY
          Draft learning(s) captured from #{source_link}.

          #{requested_by}#{evidence_quote(segment, source)}#{source.marker}
        BODY
        @github.create_pull_request(
          @context.owner_repo,
          title: "ai-flow /learn: #{source.title}",
          body: body,
          head: source.branch,
          base: @github.default_branch(@context.owner_repo),
        )
      end

      # The draft embeds the motivating evidence (a dictation's statement, or
      # a pointer to the swept surface) so it is reviewable without reopening
      # the source.
      #
      # @return [String]
      sig do
        params(segment: CommentParser::Segment, source: Source)
          .returns(String)
      end
      def evidence_quote(segment, source)
        return "" unless source.dictated?

        "> #{segment.instruction.gsub("\n", "\n> ")}\n\n"
      end

      # @return [String]
      sig { returns(String) }
      def source_link
        "#{@context.subject_url} (#{@context.owner_repo}##{@context.number})"
      end

      # @param promotion_notes [Array<String>] org-routing notes appended to
      #   the repo-local outcome (see route_promotions)
      # @param fixes [Array<String>] declared root-cause fixes relayed to
      #   the panel (see fix_notes)
      # @return [String]
      sig do
        params(
          outcome: DraftOutcome,
          promotion_notes: T::Array[String],
          fixes: T::Array[String],
        ).returns(String)
      end
      def learn_result(outcome, promotion_notes = [], fixes = [])
        lines =
          case outcome
          when DraftOutcome::Empty
            if promotion_notes.any?
              ["✅ **/learn** — everything captured routed to the org tier."]
            elsif fixes.any?
              ["ℹ️ **/learn** — no learning drafted: the pass proposed a root-cause fix instead."]
            else
              ["ℹ️ **/learn** — no learning: nothing here generalized beyond the immediate change."]
            end
          when DraftOutcome::Drafted
            verb = outcome.refined? ? "refined" : "drafted"
            drafted = ["✅ **/learn** — #{verb} #{learning_count(outcome.slugs)} in a proposal PR: #{outcome.pr.html_url}"]
            named_slugs(outcome.slugs).each { |slug| drafted << "- `#{slug}`" }
            drafted
          else
            T.absurd(outcome)
          end
        (lines + promotion_notes + fixes).join("\n")
      end

      # @return [String]
      sig { params(slugs: T::Array[String]).returns(String) }
      def learning_count(slugs)
        named = named_slugs(slugs)
        count = named.size
        count.zero? ? "the learnings index" : "#{count} learning#{"s" unless count == 1}"
      end

      # The index edit isn't itself a named learning — drop the "index"
      # sentinel for the human-facing list.
      #
      # @return [Array<String>]
      sig { params(slugs: T::Array[String]).returns(T::Array[String]) }
      def named_slugs(slugs)
        slugs.reject { |slug| slug == "index" }
      end

      # ---- Build-capture landing (private half) ----

      # The landing worktree starts at the capture's pinned base — the
      # commit the diff was extracted against — never at a re-fetched
      # default branch (ai-flow#112): a learning PR merged mid-run appends
      # to the same index section this pass did, and that is a conflict no
      # 3-way merge resolves. If the default branch moved, the proposal PR
      # shows the conflict on GitHub, where a human resolves it; the draft
      # is never lost.
      #
      # @param capture [Capture] the extracted capture (patch present)
      # @param patch [String] the extracted learning diff
      # @param result [String, nil] the build pass's agent output
      # @return [String, nil]
      sig do
        params(
          capture: Capture,
          patch: String,
          result: T.nilable(String),
        ).returns(T.nilable(String))
      end
      def land_patch(capture, patch, result)
        source = capture.source
        existing = capture.existing
        # The landing is dispatcher-side git with no agent pass, so it stays
        # a worktree of the job checkout under every strategy. Under the
        # container strategy the build checkout was a clone of its own
        # (plans#61 D3), so the base it pinned is not in the job checkout's
        # object store until fetched — a reachable commit, origin serves it.
        run!(["git", "fetch", "origin", capture.base_sha], chdir: @workdir) if @executor.isolation&.containerized_checkout?
        worktree_at(source.branch, capture.base_sha) do |worktree|
          apply_patch(worktree, patch)
          promotion_notes = result ? route_promotions(worktree, result).map(&:note) : []
          slugs = commit_learnings(worktree, message: "ai-flow /build: capture learnings from the build pass")
          if slugs.empty?
            next promotion_notes.empty? ? nil : promotion_notes.join("\n")
          end

          push_branch(worktree, source.branch)
          pr = existing || open_capture_pr(source)
          verb = existing ? "refined" : "drafted"
          lines = ["🧠 #{verb} #{learning_count(slugs)} in a learning proposal PR: #{pr.html_url}"]
          named_slugs(slugs).each { |slug| lines << "- `#{slug}`" }
          (lines + promotion_notes).join("\n")
        end
      end

      # @return [void]
      sig { params(worktree: String, patch: String).void }
      def apply_patch(worktree, patch)
        _out, err, ok = @executor.capture("git", "apply", "--index", stdin: patch, chdir: worktree)
        raise GitHub::Error, "applying the learning diff failed: #{err.strip}" unless ok
      end

      # @return [AiFlow::GitHub::PullRequest] the created proposal PR
      #   (ordinary, not GitHub draft state — see open_learning_pr)
      sig { params(source: CaptureSource).returns(GitHub::PullRequest) }
      def open_capture_pr(source)
        requested_by = @context.commenter_login ? "Requested by @#{@context.commenter_login}.\n\n" : ""
        body = <<~BODY
          Draft learning(s) captured by the /build pass on #{source.url} (#{source.ref}).

          #{requested_by}learned-from: #{source.ref} (build-sweep)
        BODY
        @github.create_pull_request(
          @context.owner_repo,
          title: "ai-flow /learn: learnings from #{source.ref}",
          body: body, head: source.branch, base: @github.default_branch(@context.owner_repo),
        )
      end

      # The pass deleted the seeded draft files: its generalization dissolved,
      # so the draft closes instead of lingering half-refined.
      #
      # @return [String]
      sig { params(existing: GitHub::PullRequest).returns(String) }
      def close_dissolved_draft(existing)
        @github.close_pull_request(@context.owner_repo, existing.number)
        note = "🧠 closed the learning proposal PR #{existing.html_url} — this pass dissolved its generalization."
        $stdout.puts note
        note
      rescue GitHub::Error => e
        "⚠️ closing the dissolved learning draft failed: #{e.message}"
      end

      # ---- Workspaces ----

      # An isolated checkout per capture (never disturbs the job's
      # checked-out PR branch, safe under concurrency), on `branch`. Refine
      # bases on the existing draft's branch; a fresh capture bases on the
      # default branch. A disposable worktree by default; under the
      # container strategy the slot's persistent clone (plans#61 D3): the
      # agent pass needs a checkout dev keeps a container for, and the
      # slot has one tree — /build's — so the capture shares it, resynced
      # cold on entry as every run is, the lock serializing the two.
      #
      # @yieldparam worktree [String] the checkout's path
      # @return [Object] the block's value
      # @raise [PersistentWorkspace::BusyError] when the slot's tree is held
      sig do
        type_parameters(:Result)
          .params(
            branch: String,
            refine: T::Boolean,
            blk: T.proc.params(worktree: String).returns(T.type_parameter(:Result)),
          ).returns(T.type_parameter(:Result))
      end
      def in_worktree(branch, refine:, &blk)
        default = @github.default_branch(@context.owner_repo)
        base_ref = refine ? branch : default
        unless @executor.isolation&.containerized_checkout?
          run!(["git", "fetch", "origin", base_ref], chdir: @workdir)
          return worktree_at(branch, "origin/#{base_ref}", &blk)
        end

        workspace = PersistentWorkspace.new(repo: @context.owner_repo, job_checkout: @workdir, executor: @executor)
        workspace.acquire(base_ref: base_ref) do |checkout|
          run!(["git", "checkout", "-B", branch], chdir: checkout)
          yield checkout
        end
      end

      # An isolated worktree for `branch` starting at a commit the job
      # checkout already has — a fetched remote ref, or a capture's pinned
      # base sha (the build worktree shared this object store, so the sha
      # it was added from is here; a build clone's base is fetched first,
      # see land_patch). No agent runs in it, so it is a worktree under
      # every strategy.
      #
      # @param branch [String] the branch to (re)create at the start point
      # @param start_point [String] a commit-ish known to the job checkout
      # @yieldparam worktree [String] the worktree's path
      # @return [Object] the block's value
      sig do
        type_parameters(:Result)
          .params(
            branch: String,
            start_point: String,
            blk: T.proc.params(worktree: String).returns(T.type_parameter(:Result)),
          ).returns(T.type_parameter(:Result))
      end
      def worktree_at(branch, start_point, &blk)
        # Not mktmpdir's block form: the executor's release removes what
        # both identities wrote and never raises (ai-flow#154).
        dir = Dir.mktmpdir("ai-flow-learn-", @executor.workspace_base)
        begin
          # Shared while still empty: everything populated inside inherits
          # the agent-shared group via setgid (plans#26; no-op unisolated).
          # The base comes from the executor too — the agent user must be
          # able to traverse to the leaf (nil = mktmpdir default).
          @executor.share_workspace(dir)
          worktree = File.join(dir, "worktree")
          run!(["git", "worktree", "prune"], chdir: @workdir)
          run!(["git", "worktree", "add", "--detach", worktree, start_point], chdir: @workdir)
          run!(["git", "checkout", "-B", branch], chdir: worktree)
          begin
            yield worktree
          ensure
            @executor.capture("git", "worktree", "remove", "--force", worktree, chdir: @workdir)
          end
        ensure
          @executor.release_workspace(dir)
        end
      end

      # Cross-repo drafts (org promotion) work in a fresh clone via gh — the
      # App installation spans the org, same mechanics as /build's cross-repo
      # path.
      #
      # @yieldparam clone [String] the clone's path
      # @return [Object] the block's value
      sig do
        type_parameters(:Result)
          .params(
            repo: String,
            branch: String,
            refine: T::Boolean,
            blk: T.proc.params(clone: String).returns(T.type_parameter(:Result)),
          ).returns(T.type_parameter(:Result))
      end
      def in_clone(repo, branch, refine:, &blk)
        dir = Dir.mktmpdir("ai-flow-learn-", @executor.workspace_base)
        begin
          # Shared while still empty, same as in_worktree (plans#26).
          @executor.share_workspace(dir)
          clone = File.join(dir, "clone")
          run!(["gh", "repo", "clone", repo, clone], chdir: dir)
          base = refine ? ["origin/#{branch}"] : []
          run!(["git", "checkout", "-B", branch, *base], chdir: clone)
          yield clone
        ensure
          @executor.release_workspace(dir)
        end
      end

      # @param dir [String]
      # @param branch [String]
      # @return [void]
      sig { params(dir: String, branch: String).void }
      def push_branch(dir, branch)
        _out, err, ok = @executor.capture(
          "git", "push", "-u", "origin", branch, "--force-with-lease", chdir: dir,
        )
        return if ok

        raise GitHub::Error,
          "git push failed: #{err.strip} — if this repo enforces signed commits, " \
          "see d3mlabs/ai-flow docs/attribution.md (createCommitOnBranch upgrade path)"
      end

      # @return [void]
      sig { params(segment: CommentParser::Segment, message: String).void }
      def refuse(segment, message)
        @result_writer.write(@context, [[segment, message]])
      end

      # @param argv [Array<String>] command and arguments
      # @param chdir [String] working directory
      # @raise [GitHub::Error] when the command fails
      sig { params(argv: T::Array[String], chdir: String).void }
      def run!(argv, chdir:)
        # T.unsafe: splatting a runtime-built argv into capture's rest param
        # is beyond Sorbet's static splat support (srb.help/7019).
        _out, err, ok = T.unsafe(@executor).capture(*argv, chdir: chdir)
        raise GitHub::Error, "#{argv.take(2).join(" ")} failed: #{err.strip}" unless ok
      end
    end
  end
end
