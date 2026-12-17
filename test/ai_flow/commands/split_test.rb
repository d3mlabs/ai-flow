# typed: true
# frozen_string_literal: true

require "test_helper"
require "support/fakes"

transform!(RSpock::AST::Transformation)
class AiFlow::Commands::SplitTest < Minitest::Test
  REPO = "d3mlabs/demo"

  def sub_issue(number, title, state: "open", repo: REPO)
    AiFlow::GitHub::Issue.new(
      number: number, title: title, body: "",
      html_url: "https://github.com/#{repo}/issues/#{number}", state: state, repo: repo,
    )
  end

  def run_split(github:, agent:, comment: "/split")
    context = ContextBuilder.issue_comment(number: 7, body: comment)
    segment = AiFlow::CommentParser.new.parse(comment).fetch(0)
    AiFlow::Commands::Split.new(
      context: context, github: github, agent: agent,
      result_writer: AiFlow::ResultWriter.new(github: github), workdir: Dir.pwd,
    ).run(segment)
  end

  test "reconciliation creates missing, closes stale, keeps matching" do
    Given "an existing sub-issue set and a proposal that reshapes it"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: "# Parent plan\n")
    kept = sub_issue(1, "Server API")
    stale = sub_issue(2, "Old approach")
    github.seed_issue(REPO, 1, title: "Server API", body: "")
    github.seed_issue(REPO, 2, title: "Old approach", body: "")
    github.seed_sub_issues(REPO, 7, [kept, stale])
    agent = FakeAgent.new([<<~JSON])
      [
        {"title": "Server API", "depends_on": []},
        {"title": "Client UI", "depends_on": [0]}
      ]
    JSON

    When "splitting"
    run_split(github: github, agent: agent)

    Then "Client UI was created via GraphQL, Old approach closed (never deleted), Server API kept"
    github.calls.any? { |kind, arg| kind == :graphql && arg.is_a?(Hash) && arg[:title] == "Client UI" }
    github.calls.none? { |kind, arg| kind == :graphql && arg.is_a?(Hash) && arg[:title] == "Server API" }
    github.issue(REPO, 2).state == "closed"
    github.calls.any? { |kind, _repo, number| kind == :close_issue && number == 2 }
    github.comment_edits.fetch(55).include?("created 1, adopted 0, referenced 0, kept 1, closed 1")

    Cleanup
    nil
  end

  # ai-flow#200: the dependency is a native `blocked_by` edge, the one
  # record /build --split orders waves from — never body prose.
  test "dependencies become native blocked_by edges on the created sub-issue; its body stays the thin template" do
    Given "a proposal where the second subtask depends on the first (existing) one"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: "# Parent plan\n")
    existing = sub_issue(1, "Server API")
    github.seed_issue(REPO, 1, title: "Server API", body: "")
    github.seed_sub_issues(REPO, 7, [existing])
    agent = FakeAgent.new([<<~JSON])
      [
        {"title": "Server API", "depends_on": []},
        {"title": "Client UI", "depends_on": [0]}
      ]
    JSON

    When "splitting"
    run_split(github: github, agent: agent)

    Then "the created issue is blocked by the existing one, its body carries no Depends on line, and the panel counts the edge"
    created = github.issue(REPO, 101)
    created.title == "Client UI"
    created.body == "Part of #{REPO}#7.\n"
    github.blocked_by(REPO, 101).map(&:ref) == ["#{REPO}#1"]
    github.blocked_by(REPO, 1).empty?
    github.comment_edits.fetch(55).end_with?("\n> edges: 1 recorded, 0 already present, 0 refused")

    Cleanup
    nil
  end

  test "a kept sub-issue gains the edges the spec gives it, without duplicating the ones it already has" do
    Given "a staged spec where the kept entry depends on a new one and on an edge already recorded"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: <<~BODY)
      # Parent plan

      ## Subtasks
      #{AiFlow::SubtasksSection::SPEC_MARKER}

      ```yaml
      - title: "Already recorded"
        repo: d3mlabs/demo

      - title: "New work"
        repo: d3mlabs/demo

      - title: "Kept wiring"
        repo: d3mlabs/demo
        depends_on: [0, 1]
      ```
    BODY
    github.seed_issue(REPO, 1, title: "Already recorded", body: "")
    github.seed_issue(REPO, 3, title: "Kept wiring", body: "")
    github.seed_sub_issues(REPO, 7, [sub_issue(1, "Already recorded"), sub_issue(3, "Kept wiring")])
    github.seed_blocked_by(REPO, 3, [github.issue(REPO, 1)])

    When "applying"
    run_split(github: github, agent: FakeAgent.new([]), comment: "/split --apply")

    Then "only the missing edge was added, the panel tallies both, and the kept issue's body was never rewritten"
    github.calls.select { |kind, *| kind == :add_blocked_by } == [[:add_blocked_by, REPO, 3, "#{REPO}#101"]]
    github.blocked_by(REPO, 3).map(&:ref) == ["#{REPO}#1", "#{REPO}#101"]
    github.comment_edits.fetch(55).end_with?("\n> edges: 1 recorded, 1 already present, 0 refused")
    github.calls.none? { |kind, _repo, number| kind == :update_issue_body && number == 3 }

    Cleanup
    nil
  end

  test "an edge GitHub refuses (a blocker the App cannot reach) is a panel warning, not a failed apply" do
    Given "a staged spec whose dependency points at an issue the fake does not know"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: <<~BODY)
      # Parent plan

      ## Subtasks
      #{AiFlow::SubtasksSection::SPEC_MARKER}

      ```yaml
      - title: "Behind a wall"
        repo: d3mlabs/demo
        existing: d3mlabs/private#9

      - title: "Dependent"
        repo: d3mlabs/demo
        depends_on: [0]
      ```
    BODY

    When "applying"
    run_split(github: github, agent: FakeAgent.new([]), comment: "/split --apply")

    Then "the dependent was created, the edge is missing, and the panel says which one and why it matters"
    github.issue(REPO, 101).title == "Dependent"
    github.blocked_by(REPO, 101).empty?
    panel = github.comment_edits.fetch(55)
    panel.include?("⚠️ could not record #{REPO}#101 as blocked by d3mlabs/private#9")
    panel.include?("/build --split will not wait on it")
    panel.include?("⚠️ edges: 0 recorded, 0 already present, 1 refused")

    Cleanup
    nil
  end

  # ai-flow#234: a spec with dependencies and an apply that put none on the
  # sub-issues used to render the same panel as one that recorded them all
  # — the shape of a dispatcher whose release predates edge recording.
  test "a spec with dependencies and no edge recorded or present ends the panel with a warning, not a count" do
    Given "a staged spec whose only dependent is a referenced issue (another plan's — it gets no edge)"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: <<~BODY)
      # Parent plan

      ## Subtasks
      #{AiFlow::SubtasksSection::SPEC_MARKER}

      ```yaml
      - title: "Groundwork"
        repo: d3mlabs/demo

      - title: "Owned elsewhere"
        repo: d3mlabs/demo
        existing: d3mlabs/other#43
        depends_on: [0]
      ```
    BODY
    github.seed_issue("d3mlabs/other", 43, title: "Owned elsewhere", body: "")
    github.fail_add_sub_issue_for(400_043)

    When "applying"
    run_split(github: github, agent: FakeAgent.new([]), comment: "/split --apply")

    Then "no edge was attempted, and the panel's last line names the consequence instead of a zero count"
    github.calls.none? { |kind, *| kind == :add_blocked_by }
    panel = github.comment_edits.fetch(55)
    panel.include?("\n> ⚠️ edges: 0 recorded, 0 already present, 0 refused — the spec declares dependencies")
    panel.end_with?("one wave; add the *blocked by* edges on the sub-issues by hand before `/build --split`.")
    !panel.include?("> edges:")

    Cleanup
    nil
  end

  # ai-flow#200: after apply the sub-issues are the one record — the body
  # holds nothing about the decomposition, so nothing in it can go stale.
  test "subtasks route to their own repos and the Subtasks section is deleted at apply" do
    Given "a Target repos menu with the App installed on the routed repo, and a section after Subtasks"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: "# Parent plan\n\nTarget repos: d3mlabs/server\n\n## Appendix\n\n- a link\n")
    github.seed_app_installed_repos(["d3mlabs/server"])
    agent = FakeAgent.new([<<~JSON])
      [
        {"title": "Server API", "repo": "d3mlabs/server"},
        {"title": "Docs"}
      ]
    JSON

    When "splitting (bare = dry + apply in one run)"
    run_split(github: github, agent: agent)

    Then "the routed subtask lives in its repo, the default one on the parent's, and the body is back to what it was before staging"
    github.issue("d3mlabs/server", 101).title == "Server API"
    github.issue(REPO, 102).title == "Docs"
    github.issue(REPO, 7).body == "# Parent plan\n\nTarget repos: d3mlabs/server\n\n## Appendix\n\n- a link\n"

    Cleanup
    nil
  end

  test "a repo without the App falls back to the parent's repo with an Intended repo note and a warning" do
    Given "a proposal routed to a repo where the App is not installed"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: "# Parent plan\n\nTarget repos: d3mlabs/private\n")
    agent = FakeAgent.new([<<~JSON])
      [{"title": "Private work", "repo": "d3mlabs/private"}]
    JSON

    When "splitting"
    run_split(github: github, agent: agent)

    Then "the sub-issue was created on the parent's repo, notes its intended home, and the panel warns"
    created = github.issue(REPO, 101)
    created.body.include?("Part of #{REPO}#7.")
    created.body.include?("Intended repo: d3mlabs/private")
    github.comment_edits.fetch(55).include?("d3mlabs/private has no ai-flow App installation")

    Cleanup
    nil
  end

  test "/split --dry stages the yaml spec without creating any issue" do
    Given "a plan with no sub-issues"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: "# Parent plan\n\nTarget repos: #{REPO}\n")
    agent = FakeAgent.new([<<~JSON])
      [{"title": "Server API"}]
    JSON

    When "staging"
    run_split(github: github, agent: agent, comment: "/split --dry")

    Then "the body carries the title-only editable spec, nothing was created, and the panel points at --apply"
    body = github.issue(REPO, 7).body
    body.include?(AiFlow::SubtasksSection::SPEC_MARKER)
    body.include?("```yaml")
    body.include?("- title: \"Server API\"")
    !body.include?("body:")
    github.calls.none? { |kind, _arg| kind == :create_issue }
    github.calls.none? { |kind, arg| kind == :graphql && arg.is_a?(Hash) && arg.key?(:title) }
    github.comment_edits.fetch(55).include?("/split --apply")

    Cleanup
    nil
  end

  test "a second /split --dry restages in place — the staged section is replaced, the rest of the body untouched" do
    Given "a plan already carrying a staged spec, followed by another section"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: <<~BODY)
      # Parent plan

      ## Subtasks
      #{AiFlow::SubtasksSection::SPEC_MARKER}

      ```yaml
      - title: "First idea"
      ```

      ## Appendix

      - a link
    BODY
    agent = FakeAgent.new([<<~JSON])
      [{"title": "Second idea"}]
    JSON

    When "staging again"
    run_split(github: github, agent: agent, comment: "/split --dry")

    Then "one section, the new spec, between the same neighbours"
    body = github.issue(REPO, 7).body
    body.scan("## Subtasks").size == 1
    body.include?("- title: \"Second idea\"")
    !body.include?("First idea")
    body.end_with?("```\n\n## Appendix\n\n- a link\n")

    Cleanup
    nil
  end

  test "/split --dry says what --apply will do to each existing: entry, and shows the dependency edges" do
    Given "a proposal with three existing: refs — parentless, owned by another plan, already ours — and one dependent entry"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: "# Parent plan\n\nTarget repos: #{REPO}, d3mlabs/other\n")
    github.seed_issue("d3mlabs/other", 42, title: "Unowned", body: "")
    github.seed_issue("d3mlabs/other", 43, title: "Owned elsewhere", body: "")
    github.seed_parent("d3mlabs/other", 43, sub_issue(51, "Another plan", repo: "d3mlabs/plans"))
    github.seed_issue("d3mlabs/other", 44, title: "Already ours", body: "")
    github.seed_sub_issues(REPO, 7, [sub_issue(44, "Already ours", repo: "d3mlabs/other")])
    github.fail_parent_issue_for("d3mlabs/private", 9)
    agent = FakeAgent.new([<<~JSON])
      [
        {"title": "Unowned", "repo": "d3mlabs/other", "existing": "d3mlabs/other#42"},
        {"title": "Owned elsewhere", "repo": "d3mlabs/other", "existing": "d3mlabs/other#43"},
        {"title": "Already ours", "repo": "d3mlabs/other", "existing": "d3mlabs/other#44"},
        {"title": "New work", "repo": "#{REPO}", "depends_on": [0, 2]},
        {"title": "Behind a wall", "repo": "d3mlabs/private", "existing": "d3mlabs/private#9"},
        {"title": "Ruleset", "repo": "#{REPO}", "manual": true, "depends_on": [3]}
      ]
    JSON

    When "staging"
    run_split(github: github, agent: agent, comment: "/split --dry")

    Then "each line carries its index, the existing: ones say adopt / link / kept / unreadable, the manual one says manual, the dependent ones their edges, and nothing was mutated"
    panel = github.comment_edits.fetch(55)
    panel.include?("- [0] d3mlabs/other — Unowned — will adopt d3mlabs/other#42 (parentless)")
    panel.include?("- [1] d3mlabs/other — Owned elsewhere — will link d3mlabs/other#43 (owned by d3mlabs/plans#51)")
    panel.include?("- [2] d3mlabs/other — Already ours — kept d3mlabs/other#44 (already a sub-issue of this plan)")
    panel.include?("- [3] #{REPO} — New work → after [0], [2]")
    panel.include?("- [4] d3mlabs/private — Behind a wall — will adopt? d3mlabs/private#9 (parent unreadable)")
    panel.include?("- [5] #{REPO} — Ruleset — manual (a human step; /build --split will not dispatch it) → after [3]")
    github.issue(REPO, 7).body.include?("- title: \"Ruleset\"\n  repo: #{REPO}\n  manual: true\n  depends_on: [3]\n")
    github.calls.none? { |kind, *| kind == :add_sub_issue }
    github.calls.none? { |kind, arg| kind == :graphql && arg.is_a?(Hash) && arg.key?(:title) }

    Cleanup
    nil
  end

  # ai-flow#233: a human act the Rollout wrote as prose — a release gate,
  # an "every host upgraded" check — was staged only when the table also
  # carried it as a row; plans#95's cleanup depended on four such acts and
  # had edges to none. The Rollout-only gate is the fixture.
  def rollout_plan_body
    <<~BODY
      # Parent plan

      Target repos: #{REPO}

      ## Team

      Champion: jpduchesne

      ## Implementation plan

      | # | Step | Repo | Depends on |
      |---|---|---|---|
      | 1 | The feature | #{REPO} | — |
      | 2 | The cleanup: drop the old-shape reader | #{REPO} | 1 |

      ## Tech design

      ### Rollout

      **Order.** The feature ships, then a release moves `v1`. The cleanup lands only once every host runs that release, and after plans#67's grants are done.
    BODY
  end

  ROLLOUT_PROPOSAL = <<~JSON
    {"subtasks": [
      {"title": "The feature"},
      {"title": "Release, moving v1", "manual": true, "depends_on": [0]},
      {"title": "Gate: every host runs the release", "manual": true, "depends_on": [1]},
      {"title": "The cleanup: drop the old-shape reader", "depends_on": [2]}
    ], "unstaged": ["plans#67's grants — another plan's step; the cleanup's wait on it is not recorded"]}
  JSON

  test "/split --dry reads the Rollout: a gate no table row carries is staged manual: true with its Order edge, and an act left out is named in the panel (ai-flow#233)" do
    Given "a plan whose Rollout names a release and a host gate the table lacks, and an agent that stages both and leaves another plan's step out"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: rollout_plan_body)
    agent = FakeAgent.new([ROLLOUT_PROPOSAL])

    When "staging"
    run_split(github: github, agent: agent, comment: "/split --dry")

    Then "the prompt carries the Rollout instruction and the object output shape; the gate is staged manual with its edge; the panel names the act left out and the remedy; nothing was created"
    prompt = agent.prompts.fetch(0)
    prompt.include?("Rollout section")
    prompt.include?("\"unstaged\"")
    body = github.issue(REPO, 7).body
    body.include?("- title: \"Release, moving v1\"\n  repo: #{REPO}\n  manual: true\n  depends_on: [0]\n")
    body.include?("- title: \"Gate: every host runs the release\"\n  repo: #{REPO}\n  manual: true\n  depends_on: [1]\n")
    !T.must(AiFlow::SubtasksSection.section_text(body)).include?("plans#67")
    panel = github.comment_edits.fetch(55)
    panel.include?("staged 4 subtasks")
    panel.include?("- [2] #{REPO} — Gate: every host runs the release — manual (a human step; /build --split will not dispatch it) → after [1]")
    panel.include?("⚠️ Named in Rollout, not staged — add each to the `## Subtasks` section before `/split --apply`, or leave it out knowingly:\n" \
                   "> - plans#67's grants — another plan's step; the cleanup's wait on it is not recorded")
    panel.end_with?("Review and edit the section, then comment `/split --apply`.")
    github.calls.none? { |kind, arg| kind == :graphql && arg.is_a?(Hash) && arg.key?(:title) }

    Cleanup
    nil
  end

  test "bare /split carries the acts named in Rollout, not staged, on the apply panel — the gap is not lost with the section (ai-flow#233)" do
    Given "the same plan and proposal, applied in one run"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: rollout_plan_body)
    agent = FakeAgent.new([ROLLOUT_PROPOSAL])

    When "splitting"
    run_split(github: github, agent: agent)

    Then "the gate is the champion's, the cleanup waits on it, and the apply panel names the act left out with a by-hand remedy"
    github.issue(REPO, 103).title == "Gate: every host runs the release"
    github.issue(REPO, 103).assignees == ["jpduchesne"]
    github.blocked_by(REPO, 104).map(&:ref) == ["#{REPO}#103"]
    panel = github.comment_edits.fetch(55)
    panel.include?("created 4, adopted 0, referenced 0, kept 0, closed 0")
    panel.include?("⚠️ Named in Rollout, not staged — file each by hand as a sub-issue of this plan, or leave it out knowingly:\n" \
                   "> - plans#67's grants — another plan's step; the cleanup's wait on it is not recorded")

    Cleanup
    nil
  end

  test "a proposal whose Rollout leaves nothing out adds no Rollout block to the panel" do
    Given "an object proposal with an empty unstaged list"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: "# Parent plan\n\nTarget repos: #{REPO}\n")
    agent = FakeAgent.new(['{"subtasks": [{"title": "Server API"}], "unstaged": []}'])

    When "staging"
    run_split(github: github, agent: agent, comment: "/split --dry")

    Then "the entry is staged and the panel says nothing about the Rollout"
    github.issue(REPO, 7).body.include?("- title: \"Server API\"\n")
    !github.comment_edits.fetch(55).include?("Named in Rollout")

    Cleanup
    nil
  end

  test "a proposal object whose unstaged acts are not lines is the agent's error, named by the shape" do
    Given "a plan and an agent answering an object with a number where an act's line goes"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: "# Parent plan\n\nTarget repos: #{REPO}\n")
    agent = FakeAgent.new(['{"subtasks": [{"title": "Server API"}], "unstaged": [1]}'])

    When "staging"
    error = assert_raises(AiFlow::Agent::Error) do
      run_split(github: github, agent: agent, comment: "/split --dry")
    end

    Then "the error names the shape and nothing was staged"
    error.message.include?("{\"subtasks\": [...], \"unstaged\": [...]}")
    !github.issue(REPO, 7).body.include?(AiFlow::SubtasksSection::SPEC_MARKER)

    Cleanup
    nil
  end

  test "/split --apply consumes a hand-edited spec without calling the agent" do
    Given "a staged spec whose repo line was hand-edited, with a stray key outside the interface"
    github = FakeGitHub.new
    github.seed_app_installed_repos(["d3mlabs/server"])
    github.seed_issue(REPO, 7, title: "Parent", body: <<~BODY)
      # Parent plan

      ## Subtasks
      #{AiFlow::SubtasksSection::SPEC_MARKER}

      ```yaml
      - title: "Server API"
        repo: d3mlabs/server
        body: |
          Build the API.
      ```
    BODY
    agent = FakeAgent.new([])

    When "applying"
    run_split(github: github, agent: agent, comment: "/split --apply")

    Then "the agent never ran, routing was honored, and the stray body: key was ignored"
    agent.prompts.empty?
    github.issue("d3mlabs/server", 101).title == "Server API"
    github.issue("d3mlabs/server", 101).body.include?("Part of #{REPO}#7.")
    !github.issue("d3mlabs/server", 101).body.include?("Build the API.")
    github.issue(REPO, 7).body == "# Parent plan\n"

    Cleanup
    nil
  end

  test "/split --apply refuses a subtask title longer than a PR title may be — /build uses it verbatim (ai-flow#156)" do
    Given "a staged spec with one over-long title"
    github = FakeGitHub.new
    github.seed_app_installed_repos(["d3mlabs/server"])
    github.seed_issue(REPO, 7, title: "Parent", body: <<~BODY)
      # Parent plan

      ## Subtasks
      #{AiFlow::SubtasksSection::SPEC_MARKER}

      ```yaml
      - title: "#{"Server API " * 30}"
        repo: d3mlabs/server
      ```
    BODY

    When "applying"
    error = assert_raises(AiFlow::SubtasksSection::Error) do
      run_split(github: github, agent: FakeAgent.new([]), comment: "/split --apply")
    end

    Then "the refusal names the limit and the offending title's start; nothing was created"
    error.message.include?(AiFlow::GitHub::Title::LIMIT.to_s)
    error.message.include?("Server API Server API")
    github.calls.none? { |call| call.first == :graphql && call.last.key?(:parentIssueId) }

    Cleanup
    nil
  end

  test "/split --dry gives a refused proposal one repair round carrying the refusal (ai-flow#162)" do
    Given "an agent whose first proposal has an over-long title and whose second fits"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: "# Parent plan\n\nTarget repos: #{REPO}\n")
    long_title = "Server API " * 30
    agent = FakeAgent.new([<<~FIRST, <<~SECOND])
      [{"title": "#{long_title.strip}"}, {"title": "Client"}]
    FIRST
      [{"title": "Server API"}, {"title": "Client"}]
    SECOND

    When "staging"
    run_split(github: github, agent: agent, comment: "/split --dry")

    Then "the second prompt is the first plus the refusal, and the corrected proposal is what got staged"
    agent.prompts.size == 2
    agent.prompts.fetch(1).start_with?(agent.prompts.fetch(0))
    agent.prompts.fetch(1).include?("a subtask title is #{long_title.strip.length} characters")
    agent.prompts.fetch(1).include?("FULL corrected list")
    github.issue(REPO, 7).body.include?("- title: \"Server API\"\n")
    !github.issue(REPO, 7).body.include?(long_title.strip)

    Cleanup
    nil
  end

  test "/split --dry propagates a second refusal — the repair round is bounded, not a loop (ai-flow#162)" do
    Given "an agent that overruns the title cap twice"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: "# Parent plan\n\nTarget repos: #{REPO}\n")
    long = "Server API " * 30
    agent = FakeAgent.new(["[{\"title\": \"#{long}\"}]", "[{\"title\": \"#{long}\"}]", "[{\"title\": \"ok\"}]"])

    When "staging"
    error = assert_raises(AiFlow::SubtasksSection::Error) do
      run_split(github: github, agent: agent, comment: "/split --dry")
    end

    Then "the agent ran exactly twice, the refusal is the second one's, and nothing was staged"
    agent.prompts.size == 2
    error.message.include?(AiFlow::GitHub::Title::LIMIT.to_s)
    !github.issue(REPO, 7).body.include?(AiFlow::SubtasksSection::SPEC_MARKER)

    Cleanup
    nil
  end

  test "/split --apply without a staged spec refuses with guidance" do
    Given "a plan with no Subtasks section"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: "# Parent plan\n")

    When "applying"
    run_split(github: github, agent: FakeAgent.new([]), comment: "/split --apply")

    Then
    raises AiFlow::SubtasksSection::Error

    Cleanup
    nil
  end

  test "/split --dry --apply together is a parse-level refusal" do
    Given "a plan"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: "# Parent plan\n")

    When "running both flags"
    run_split(github: github, agent: FakeAgent.new([]), comment: "/split --dry --apply")

    Then
    raises AiFlow::CommentParser::ParseError

    Cleanup
    nil
  end

  test "existing: adopts a parentless issue and references an already-parented one" do
    Given "a staged spec pointing at two existing issues, one unadoptable"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: <<~BODY)
      # Parent plan

      ## Subtasks
      #{AiFlow::SubtasksSection::SPEC_MARKER}

      ```yaml
      - title: "Adoptable work"
        repo: d3mlabs/demo
        existing: d3mlabs/other#42

      - title: "Owned elsewhere"
        repo: d3mlabs/demo
        existing: d3mlabs/other#43
      ```
    BODY
    github.seed_issue("d3mlabs/other", 42, title: "Adoptable work", body: "")
    github.seed_issue("d3mlabs/other", 43, title: "Owned elsewhere", body: "")
    github.fail_add_sub_issue_for(400_043)

    When "applying"
    run_split(github: github, agent: FakeAgent.new([]), comment: "/split --apply")

    Then "42 was adopted as a native sub-issue, 43 only referenced, and the panel (not the body) says which is which"
    github.calls.any? { |kind, _repo, _parent, rest_id| kind == :add_sub_issue && rest_id == 400_042 }
    github.calls.none? { |kind, _repo, _parent, rest_id| kind == :add_sub_issue && rest_id == 400_043 }
    github.issue(REPO, 7).body == "# Parent plan\n"
    panel = github.comment_edits.fetch(55)
    panel.include?("adopted 1, referenced 1")
    panel.include?("- adopted [d3mlabs/other#42 Adoptable work]")
    panel.include?("- referenced [d3mlabs/other#43 Owned elsewhere]")

    Cleanup
    nil
  end

  # ai-flow#200: a manual step is recorded as the champion's assignment —
  # the one fact the sub-issues panel renders per row (the avatar) and the
  # one /build --split reads as "held for a human". Agent steps stay
  # unassigned.
  test "manual: true assigns the plan's champion to the created and the adopted sub-issue; the code entry stays unassigned" do
    Given "a plan with a Team champion and a staged spec with one manual entry to create and one manual entry adopting a parentless issue"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: <<~BODY)
      # Parent plan

      ## Team

      Champion: @jpduchesne
      Contributors: ai-flow

      ## Subtasks
      #{AiFlow::SubtasksSection::SPEC_MARKER}

      ```yaml
      - title: "Ruleset: require codecov/patch"
        repo: d3mlabs/demo
        manual: true

      - title: "Grant the bot read on the engine repo"
        repo: d3mlabs/demo
        existing: d3mlabs/other#42
        manual: true

      - title: "Code work"
        repo: d3mlabs/demo
        depends_on: [0]
      ```
    BODY
    github.seed_issue("d3mlabs/other", 42, title: "Grant the bot read on the engine repo", body: "")

    When "applying"
    run_split(github: github, agent: FakeAgent.new([]), comment: "/split --apply")

    Then "both manual issues are the champion's, their bodies carry no Manual line, the code issue has no assignee, and the panel names the manual rows"
    github.issue(REPO, 101).assignees == ["jpduchesne"]
    github.issue("d3mlabs/other", 42).assignees == ["jpduchesne"]
    github.issue(REPO, 102).assignees == []
    github.issue(REPO, 101).body == "Part of #{REPO}#7.\n"
    github.blocked_by(REPO, 102).map(&:ref) == ["#{REPO}#101"]
    panel = github.comment_edits.fetch(55)
    panel.include?("- created [#{REPO}#101 Ruleset: require codecov/patch](https://github.com/#{REPO}/issues/101) — manual, assigned to @jpduchesne")
    panel.include?("- adopted [d3mlabs/other#42 Grant the bot read on the engine repo](https://github.com/d3mlabs/other/issues/42) — manual, assigned to @jpduchesne")
    panel.include?("- created [#{REPO}#102 Code work](https://github.com/#{REPO}/issues/102)\n")

    Cleanup
    nil
  end

  test "a manual entry whose issue already has a human assignee is left as is — it is already held" do
    Given "a staged manual entry kept against a sub-issue someone else holds"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: <<~BODY)
      # Parent plan

      ## Team

      Champion: jpduchesne

      ## Subtasks
      #{AiFlow::SubtasksSection::SPEC_MARKER}

      ```yaml
      - title: "Ruleset"
        repo: d3mlabs/demo
        manual: true
      ```
    BODY
    github.seed_issue(REPO, 2, title: "Ruleset", body: "", assignees: ["someone"])
    github.seed_sub_issues(REPO, 7, [AiFlow::GitHub::Issue.new(
      number: 2, title: "Ruleset", body: "", assignees: ["someone"],
      html_url: "https://github.com/#{REPO}/issues/2", state: "open", repo: REPO,
    )])

    When "applying"
    run_split(github: github, agent: FakeAgent.new([]), comment: "/split --apply")

    Then "no assignment was made"
    github.calls.none? { |kind, *| kind == :assign_issue }
    github.issue(REPO, 2).assignees == ["someone"]

    Cleanup
    nil
  end

  test "a manual entry needs a champion to assign — without a Team champion, apply refuses before creating anything" do
    Given "a staged spec with a manual entry and a plan with no Champion line"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: <<~BODY)
      # Parent plan

      ## Subtasks
      #{AiFlow::SubtasksSection::SPEC_MARKER}

      ```yaml
      - title: "Code work"
        repo: d3mlabs/demo

      - title: "Ruleset"
        repo: d3mlabs/demo
        manual: true
      ```
    BODY

    When "applying"
    error = assert_raises(AiFlow::SubtasksSection::Error) do
      run_split(github: github, agent: FakeAgent.new([]), comment: "/split --apply")
    end

    Then "the refusal names the entry and the fix; no issue was created"
    error.message.include?("Ruleset")
    error.message.include?("Champion:")
    github.calls.none? { |kind, arg| kind == :graphql && arg.is_a?(Hash) && arg.key?(:title) }

    Cleanup
    nil
  end

  test "a manual entry the champion cannot be assigned to fails the apply, naming the sub-issue" do
    Given "a champion the fake refuses to assign"
    github = FakeGitHub.new
    github.refuse_assignee("jpduchesne")
    github.seed_issue(REPO, 7, title: "Parent", body: <<~BODY)
      # Parent plan

      ## Team

      Champion: jpduchesne

      ## Subtasks
      #{AiFlow::SubtasksSection::SPEC_MARKER}

      ```yaml
      - title: "Ruleset"
        repo: d3mlabs/demo
        manual: true
      ```
    BODY

    When "applying"
    error = assert_raises(AiFlow::GitHub::Error) do
      run_split(github: github, agent: FakeAgent.new([]), comment: "/split --apply")
    end

    Then "the error names the created sub-issue and the champion, so a re-run after the grant converges"
    error.message.include?("#{REPO}#101")
    error.message.include?("@jpduchesne")
    github.issue(REPO, 101).title == "Ruleset"

    Cleanup
    nil
  end

  test "manual: must be a boolean" do
    Given "a staged spec with a stringly manual key"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: <<~BODY)
      # Parent plan

      ## Subtasks
      #{AiFlow::SubtasksSection::SPEC_MARKER}

      ```yaml
      - title: "Ruleset"
        manual: yes please
      ```
    BODY

    When "applying"
    run_split(github: github, agent: FakeAgent.new([]), comment: "/split --apply")

    Then
    raises AiFlow::SubtasksSection::Error

    Cleanup
    nil
  end

  test "existing: pointing at an issue already in the sub-issue set is kept, not re-adopted" do
    Given "a staged spec whose existing: ref is already a sub-issue of the parent"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Parent", body: <<~BODY)
      # Parent plan

      ## Subtasks
      #{AiFlow::SubtasksSection::SPEC_MARKER}

      ```yaml
      - title: "Tracked work"
        repo: d3mlabs/demo
        existing: d3mlabs/other#42
      ```
    BODY
    github.seed_issue("d3mlabs/other", 42, title: "Tracked work", body: "")
    github.seed_sub_issues(REPO, 7, [sub_issue(42, "Tracked work", repo: "d3mlabs/other")])

    When "applying"
    run_split(github: github, agent: FakeAgent.new([]), comment: "/split --apply")

    Then "no adoption call was made, the entry is reported kept, and a spec without dependencies gets a plain zero edges count"
    github.calls.none? { |kind, *| kind == :add_sub_issue }
    github.issue(REPO, 7).body == "# Parent plan\n"
    github.comment_edits.fetch(55).include?("created 0, adopted 0, referenced 0, kept 1, closed 0")
    github.comment_edits.fetch(55).end_with?("\n> edges: 0 recorded, 0 already present, 0 refused")
    !github.comment_edits.fetch(55).include?("⚠️")

    Cleanup
    nil
  end

  test "discovery annotates the dry section with possible existing matches" do
    Given "an open issue in a menu repo whose title overlaps a proposed subtask"
    github = FakeGitHub.new
    github.seed_issue(REPO, 7, title: "Server API rework plan", body: "# Plan\n\nTarget repos: d3mlabs/server\n")
    github.seed_issue("d3mlabs/server", 31, title: "Server API rework", body: "")
    agent = FakeAgent.new([<<~JSON])
      [{"title": "Server API rework", "repo": "d3mlabs/server"}]
    JSON

    When "staging"
    run_split(github: github, agent: agent, comment: "/split --dry")

    Then "the spec carries the suggestion comment and the panel counts it"
    github.issue(REPO, 7).body.include?("# possible match: d3mlabs/server#31")
    github.comment_edits.fetch(55).include?("possible existing match")

    Cleanup
    nil
  end
end
