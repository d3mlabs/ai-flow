# typed: true
# frozen_string_literal: true

require "test_helper"
require "support/fakes"

transform!(RSpock::AST::Transformation)
class AiFlow::ResultWriterTest < Minitest::Test
  test "results interleave under each segment, appendix at the bottom under ---" do
    Given "a two-segment batch comment"
    body = "> Q1\n\n/edit tighten\n\n> Q2\n\n/ask why?"
    segments = AiFlow::CommentParser.new.parse(body)
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new)

    When "rendering results with a batch appendix"
    updated = writer.render(
      body,
      [[segments.fetch(0), "RESULT-1\n\nline two"], [segments.fetch(1), "RESULT-2"]],
      appendix: "THE-DIFF\n\ndiff body",
    )

    Then "each result sits under its command; the appendix closes the comment"
    T.must(updated.index("> RESULT-1")) > T.must(updated.index("/edit tighten"))
    T.must(updated.index("> RESULT-1")) < T.must(updated.index("> Q2"))
    T.must(updated.index("> RESULT-2")) > T.must(updated.index("/ask why?"))
    updated.include?("> RESULT-1\n>\n> line two")
    T.must(updated.index("> RESULT-2")) < T.must(updated.index("\n\n---\n\n> THE-DIFF\n>\n> diff body"))
    updated.end_with?("> diff body")

    Cleanup
    nil
  end

  test "the run-link footer joins the appendix inside the bottom section" do
    Given "a one-segment comment and an Actions run url"
    body = "/edit tighten"
    segments = AiFlow::CommentParser.new.parse(body)
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new)

    When "rendering with an appendix and a run url"
    updated = writer.render(
      body,
      [[segments.fetch(0), "RESULT"]],
      appendix: "THE-DIFF",
      run_url: "https://github.com/d3mlabs/demo/actions/runs/9",
    )

    Then "one --- section carries the diff, then the footer"
    updated.scan("\n---\n").size == 1
    updated.include?("> THE-DIFF\n>\n> ⚙️ [workflow run](https://github.com/d3mlabs/demo/actions/runs/9)")
    updated.end_with?("(https://github.com/d3mlabs/demo/actions/runs/9)")

    Cleanup
    nil
  end

  # dev#1181: `dev plan apply-workflows` reads the fenced diff off the raw
  # comment body at line start; a `> ` in front would hide it.
  test "a result's workflow-patch block rides outside the blockquote, verbatim from marker to end marker; the blockquote resumes after it" do
    Given "a /build result whose last blocks are the patch note and a trailing line, with a blank context line in the diff"
    body = "/build tweak CI"
    segments = AiFlow::CommentParser.new.parse(body)
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new)
    patch = AiFlow::WorkflowsPatch.new(diff: "diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\n+on: push\n \n")
    result = "✅ **/build** — committed.\n\n⚠️ left out of the commit:\n\n#{patch.section}\n\n⚠️ labelling failed."

    When "rendering with a run url"
    updated = writer.render(body, [[segments.fetch(0), result]], run_url: "https://github.com/d3mlabs/demo/actions/runs/9")

    Then "the lines before the block are quoted, the block is not, the line after and the footer are"
    updated == "/build tweak CI\n\n> ✅ **/build** — committed.\n>\n> ⚠️ left out of the commit:\n>\n" \
               "#{patch.section}\n>\n> ⚠️ labelling failed.\n\n---\n\n" \
               "> ⚙️ [workflow run](https://github.com/d3mlabs/demo/actions/runs/9)"
    updated.include?("\n```diff\ndiff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\n+on: push\n \n```\n")

    Cleanup
    nil
  end

  test "the running line names the run — the dispatcher's first write on a command comment" do
    Expect
    AiFlow::ResultWriter.running_line("https://github.com/d3mlabs/demo/actions/runs/9") ==
      "⏳ ai-flow is running — [follow the run](https://github.com/d3mlabs/demo/actions/runs/9)"
  end

  test "without an appendix the footer gets its own bottom section" do
    Given "a one-segment comment and an Actions run url"
    body = "/edit tighten"
    segments = AiFlow::CommentParser.new.parse(body)
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new)

    When "rendering with a run url only"
    updated = writer.render(
      body,
      [[segments.fetch(0), "RESULT"]],
      run_url: "https://github.com/d3mlabs/demo/actions/runs/9",
    )

    Then
    updated == "/edit tighten\n\n> RESULT\n\n---\n\n" \
               "> ⚙️ [workflow run](https://github.com/d3mlabs/demo/actions/runs/9)"

    Cleanup
    nil
  end

  test "without an appendix there is no horizontal rule" do
    Given "a one-segment comment"
    body = "/edit tighten"
    segments = AiFlow::CommentParser.new.parse(body)
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new)

    When "rendering"
    updated = writer.render(body, [[segments.fetch(0), "RESULT"]])

    Then
    updated == "/edit tighten\n\n> RESULT"

    Cleanup
    nil
  end

  test "boundary wants render as a bottom-section block above the footer (plans#33)" do
    Given "an agent that surfaced a want and a rendered result"
    agent = FakeAgent.new([], wants: [
      AiFlow::Denials::Want.new(subject: "/etc/hosts", reason: "inspect DNS overrides", channel: :observed),
    ])
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new, agent: agent)
    body = "/edit tighten"
    segments = AiFlow::CommentParser.new.parse(body)

    When "rendering with a run url"
    updated = writer.render(body, [[segments.fetch(0), "RESULT"]], run_url: "https://github.com/d3mlabs/demo/actions/runs/9")

    Then "the bottom section carries the wants block, then the footer"
    updated.include?("Boundary wants")
    updated.include?("`/etc/hosts` — inspect DNS overrides _(observed)_")
    T.must(updated.index("Boundary wants")) < T.must(updated.index("⚙️"))

    Cleanup
    nil
  end

  test "a drifted host posture renders as one bottom-section line naming the runner and the remedy (ai-flow#140)" do
    Given "a job whose posture check went red"
    posture = AiFlow::HostPosture.from_env("AI_FLOW_HOST_POSTURE" => "drifted", "RUNNER_NAME" => "box-agent-2")
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new, host_posture: posture)
    body = "/edit tighten"
    segments = AiFlow::CommentParser.new.parse(body)

    When "rendering with a run url"
    updated = writer.render(body, [[segments.fetch(0), "RESULT"]], run_url: "https://github.com/d3mlabs/demo/actions/runs/9")

    Then "the line sits in the bottom section, above the footer"
    updated.include?("host posture drifted on `box-agent-2` — `dev runner up` there; the job log's ledger names each red fact")
    T.must(updated.index("host posture drifted")) < T.must(updated.index("⚙️"))

    Cleanup
    nil
  end

  # dev#860: a pass ran without its org invariants and the panel said ✅.
  test "a pass whose org invariants were not injected renders one bottom-section line naming the runner and the failure" do
    Given "a job whose invariants read failed"
    invariants = AiFlow::OrgInvariants.new(executor: FakeInvariantsExecutor.new(stderr: "lib/dev/deps/accessor.rb:95: syntax error", ok: false))
    capture_io { invariants.read! }
    posture = AiFlow::HostPosture.from_env("RUNNER_NAME" => "box-agent-2")
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new, host_posture: posture, org_invariants: invariants)
    body = "/build fix merge conflicts"
    segments = AiFlow::CommentParser.new.parse(body)

    When "rendering with a run url"
    updated = writer.render(body, [[segments.fetch(0), "RESULT"]], run_url: "https://github.com/d3mlabs/demo/actions/runs/9")

    Then "the line sits in the bottom section, above the footer, and quotes the command's error"
    updated.include?("⚠️ org invariants were not injected into this pass — `dev learnings invariants` failed on `box-agent-2`: lib/dev/deps/accessor.rb:95: syntax error")
    T.must(updated.index("org invariants were not injected")) < T.must(updated.index("⚙️"))

    Cleanup
    nil
  end

  test "a pass whose org invariants were read renders no invariants line" do
    Given "a job whose invariants read succeeded"
    invariants = AiFlow::OrgInvariants.new(executor: FakeInvariantsExecutor.new(stdout: "- [x] rule\n"))
    invariants.read!
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new, org_invariants: invariants)
    body = "/build"
    segments = AiFlow::CommentParser.new.parse(body)

    When "rendering"
    updated = writer.render(body, [[segments.fetch(0), "RESULT"]], run_url: "https://github.com/d3mlabs/demo/actions/runs/9")

    Then
    !updated.include?("org invariants")

    Cleanup
    nil
  end

  test "a converged host posture renders nothing" do
    Given "a job whose posture check passed"
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new, host_posture: AiFlow::HostPosture.from_env({}))
    body = "/edit tighten"
    segments = AiFlow::CommentParser.new.parse(body)

    When "rendering"
    updated = writer.render(body, [[segments.fetch(0), "RESULT"]], run_url: "https://github.com/d3mlabs/demo/actions/runs/9")

    Then "no posture line"
    !updated.include?("host posture")

    Cleanup
    nil
  end

  test "no wants block when the agent surfaced nothing" do
    Given "a wantless agent"
    agent = FakeAgent.new([])
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new, agent: agent)
    body = "/edit tighten"
    segments = AiFlow::CommentParser.new.parse(body)

    When "rendering"
    updated = writer.render(body, [[segments.fetch(0), "RESULT"]], run_url: "https://github.com/d3mlabs/demo/actions/runs/9")

    Then "only the footer renders in the bottom section"
    !updated.include?("Boundary wants")

    Cleanup
    nil
  end

  test "one distinct model collapses to a single footer name, whatever the command mix" do
    Given "an agent whose /ask and /edit both resolved to the same model"
    agent = FakeAgent.new(["out", "out"], model: "claude-fable-5-high")
    agent.launch(prompt: "p", workdir: ".", command: AiFlow::Command::Ask.new)
    agent.launch(prompt: "p", workdir: ".", command: AiFlow::Command::Edit.new)
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new, agent: agent)

    When "rendering the footer"
    footer = writer.footer("https://github.com/d3mlabs/demo/actions/runs/9")

    Then
    footer == "⚙️ [workflow run](https://github.com/d3mlabs/demo/actions/runs/9) · model: `claude-fable-5-high`"

    Cleanup
    nil
  end

  test "distinct model values list out (defensive — a job launches under one policy)" do
    Given "an agent seeded with two distinct models"
    agent = FakeAgent.new([], model: nil)
    agent.models_used[AiFlow::Command::Ask.new] = [AiFlow::ModelSelection::Named.new("claude-fable-5-high")]
    agent.models_used[AiFlow::Command::Edit.new] = [AiFlow::ModelSelection::Named.new("gpt-5.3-codex")]
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new, agent: agent)

    When "rendering the footer"
    footer = writer.footer("https://github.com/d3mlabs/demo/actions/runs/9")

    Then
    footer == "⚙️ [workflow run](https://github.com/d3mlabs/demo/actions/runs/9) · " \
              "model: `claude-fable-5-high`, `gpt-5.3-codex`"

    Cleanup
    nil
  end

  test "a command that launched under two policies lists both selections (#49)" do
    Given "a /learn whose drafting pass resolved a name and whose promote pass fell to the account default"
    agent = FakeAgent.new([], model: nil)
    agent.models_used[AiFlow::Command::Learn.new] = [
      AiFlow::ModelSelection::Named.new("claude-fable-5-high"),
      AiFlow::ModelSelection::AccountDefault.new,
    ]
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new, agent: agent)

    When "rendering the footer"
    footer = writer.footer("https://github.com/d3mlabs/demo/actions/runs/9")

    Then "neither selection hides the other"
    footer == "⚙️ [workflow run](https://github.com/d3mlabs/demo/actions/runs/9) · " \
              "model: `claude-fable-5-high`, `provider default`"

    Cleanup
    nil
  end

  # ai-flow#225: a turn resumed after the CLI's transport error is named
  # where the human reads the outcome, so a flaky host is seen per run.
  test "turns resumed after transport errors are counted in the footer" do
    Given "an agent that resumed twice in one launch"
    agent = FakeAgent.new([], model: "claude-fable-5-high", transport_resumes: [
      "Error: RetriableError: [canceled] http/2 stream closed with error code CANCEL (0x8)",
      "Error: RetriableError: [unavailable] PING timed out",
    ])
    agent.models_used[AiFlow::Command::Build.new] = [AiFlow::ModelSelection::Named.new("claude-fable-5-high")]
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new, agent: agent)

    When "rendering the footer"
    footer = writer.footer("https://github.com/d3mlabs/demo/actions/runs/9")

    Then "the count follows the model note"
    footer == "⚙️ [workflow run](https://github.com/d3mlabs/demo/actions/runs/9) · " \
              "model: `claude-fable-5-high` · resumed after 2 transport errors"

    Cleanup
    nil
  end

  test "one resume reads in the singular" do
    Given "an agent that resumed once"
    agent = FakeAgent.new([], model: nil, transport_resumes: ["Error: RetriableError: [unavailable] PING timed out"])
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new, agent: agent)

    When "rendering the footer"
    footer = writer.footer("https://github.com/d3mlabs/demo/actions/runs/9")

    Then
    footer == "⚙️ [workflow run](https://github.com/d3mlabs/demo/actions/runs/9) · resumed after 1 transport error"

    Cleanup
    nil
  end

  test "no agent pass leaves the footer run-link-only" do
    Given "an agent that never launched (e.g. a refused /split --dry)"
    agent = FakeAgent.new([])
    writer = AiFlow::ResultWriter.new(github: FakeGitHub.new, agent: agent)

    When "rendering the footer"
    footer = writer.footer("https://github.com/d3mlabs/demo/actions/runs/9")

    Then
    footer == "⚙️ [workflow run](https://github.com/d3mlabs/demo/actions/runs/9)"

    Cleanup
    nil
  end

  test "review comments are edited through the pulls namespace" do
    Given "a review-comment context"
    github = FakeGitHub.new
    context = AiFlow::Context.from_event(
      event_name: "pull_request_review_comment",
      payload: {
        "repository" => { "full_name" => "d3mlabs/demo" },
        "pull_request" => { "number" => 3, "head" => { "ref" => "feature" } },
        "comment" => {
          "id" => 9, "body" => "/edit fix this", "author_association" => "OWNER",
          "html_url" => "https://github.com/d3mlabs/demo/pull/3#discussion_r9",
          "diff_hunk" => "@@ -1 +1 @@", "path" => "a.rb",
        },
      },
    )
    segments = AiFlow::CommentParser.new.parse("/edit fix this")

    When "writing results"
    AiFlow::ResultWriter.new(github: github).write(context, [[segments.fetch(0), "DONE"]])

    Then
    github.calls.map(&:first).include?(:update_review_comment)

    Cleanup
    nil
  end

  test "review summaries deliver through one bot-owned panel comment, posted then edited" do
    Given "a review-summary context inside Actions and a writer that announced first"
    github = FakeGitHub.new
    context = ContextBuilder.review_summary(
      body: "Looks close.\n\n/build address my review",
      env: {
        "GITHUB_SERVER_URL" => "https://github.com",
        "GITHUB_REPOSITORY" => "d3mlabs/demo",
        "GITHUB_RUN_ID" => "42",
      },
    )
    segments = AiFlow::CommentParser.new.parse(context.comment_body)
    writer = AiFlow::ResultWriter.new(github: github)

    When "announcing, then writing the results"
    writer.announce(context, "⏳ ai-flow is running")
    writer.write(context, [[segments.fetch(0), "✅ **/build** — committed."]])

    Then "one posted panel (attribution + quoted review + status), then an edit of that same comment"
    github.comments.size == 1
    github.comments.first.start_with?("In reply to jpduchesne's [review](https://github.com/d3mlabs/demo/pull/3#pullrequestreview-77):")
    github.comments.first.include?("> Looks close.")
    github.comments.first.include?("> /build address my review")
    github.comments.first.include?("⏳ ai-flow is running")
    github.calls.last.first == :update_issue_comment
    final = github.comment_edits.fetch(1001)
    final.include?("> /build address my review")
    final.include?("✅ **/build** — committed.")
    !final.include?("> ✅")
    final.include?("⚙️ [workflow run](https://github.com/d3mlabs/demo/actions/runs/42)")
    !final.include?("⏳")

    Cleanup
    nil
  end

  test "the panel's result lands under its segment, plain against the quoted review" do
    Given "a two-segment review summary"
    github = FakeGitHub.new
    context = ContextBuilder.review_summary(body: "/ask why?\n\n/edit tighten it")
    segments = AiFlow::CommentParser.new.parse(context.comment_body)
    writer = AiFlow::ResultWriter.new(github: github)

    When "writing both results"
    writer.write(context, [[segments.fetch(0), "Because."], [segments.fetch(1), "✅ Tightened."]])

    Then "each answer sits directly under its own quoted command"
    panel = github.comments.first
    lines = panel.split("\n")
    lines.index("Because.") == lines.index("> /ask why?") + 2
    lines.index("✅ Tightened.") == lines.index("> /edit tighten it") + 2

    Cleanup
    nil
  end
end
