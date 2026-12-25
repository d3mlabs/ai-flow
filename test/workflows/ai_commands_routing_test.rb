# typed: false — rspock Where tables
# frozen_string_literal: true

require "test_helper"
require "yaml"
require "open3"
require "tmpdir"

transform!(RSpock::AST::Transformation)
# The authorize job's scan step is a shell script inside the workflow yaml;
# the dispatch and build jobs' `if:` and `runs-on` read what it emits.
# Running the script itself (with the engine expressions it embeds
# substituted) is what makes the routing a tested fact rather than a
# comment — plans#53's orchestrator route depends on it.
class AiCommandsRoutingTest < Minitest::Test
  WORKFLOW_PATH = File.join(AI_FLOW_ROOT, ".github", "workflows", "ai-commands.yml")

  test "the scan routes #{body.inspect} (prefix #{prefix.inspect}, #{issue ? "an issue" : "a PR"}) to #{runner} via the #{route} job" do
    Given "the scan step's script, run as an issue_comment with that body"
    outputs = run_scan(body: body, prefix: prefix, issue: issue)

    Expect
    outputs["commanded"] == "true"
    outputs["runner"] == runner
    outputs["route"] == route

    Where
    body                                        | prefix | issue | runner            | route
    "/build"                                    | ""     | true  | "ai-orchestrator" | "plan"
    "/build --split"                            | ""     | true  | "ai-orchestrator" | "plan"
    "/build --model claude-fable-5-1"           | ""     | true  | "ai-orchestrator" | "plan"
    "/d-build"                                  | "d-"   | true  | "ai-orchestrator" | "plan"
    "/build"                                    | ""     | false | "ai-build"        | "dispatch"
    "/build address the review"                 | ""     | false | "ai-build"        | "dispatch"
    "/ask what would /build do here?"           | ""     | true  | "ai-orchestrator" | "plan"
    "/ask what would /build do here?"           | ""     | false | "ai-build"        | "dispatch"
    "/split --dry"                              | ""     | true  | "ai-split"        | "dispatch"
    "/edit tighten"                             | ""     | true  | "ai-edit"         | "dispatch"
  end

  # The coarse job-level filter must admit a comment performed via a GitHub
  # App without an author_association check: the App's bot user is only a
  # CONTRIBUTOR on repos where one of its PRs has merged (dev), and NONE
  # elsewhere (cellbound-3d), so an AND'd association clause silently
  # dropped the App's own cross-repo commands (ai-flow#125). The authorize
  # step then admits only THIS App (id against the secret).
  APP_EXCEPTION = Regexp.new(
    [
      Regexp.escape("(github.event.comment.performed_via_github_app != null ||"),
      Regexp.escape("(github.event.comment.user.type != 'Bot' &&"),
      Regexp.escape(%q{contains(fromJSON('["OWNER", "MEMBER", "COLLABORATOR", "CONTRIBUTOR"]'), github.event.comment.author_association)))}),
    ].join('\s*'),
  )

  test "the #{job} job's coarse filter admits an App-performed comment regardless of author_association, and checks the association only for humans" do
    Given "the job's if: expression"
    condition = YAML.safe_load(File.read(WORKFLOW_PATH)).fetch("jobs").fetch(job).fetch("if")

    Expect
    condition.match?(APP_EXCEPTION)
    # No association clause survives outside the human branch.
    condition.scan("github.event.comment.author_association").length == 1

    Where
    job
    "ack"
    "authorize"
  end

  test "the dispatch job takes the scan's runner label, runs only on the dispatch route, and is bounded at two hours" do
    Given "the dispatch job"
    job = YAML.safe_load(File.read(WORKFLOW_PATH)).fetch("jobs").fetch("dispatch")

    Expect
    job.fetch("runs-on").include?("needs.authorize.outputs.runner")
    job.fetch("if").include?("needs.authorize.outputs.route == 'dispatch'")
    job.fetch("timeout-minutes") == 120
    job.fetch("concurrency").fetch("group") ==
      "ai-flow-${{ github.repository }}-${{ github.event.issue.number || github.event.pull_request.number }}"
  end

  # The scan step's env tells the script whether the comment sits on an
  # issue (not a PR): the one engine fact the route needs that the bodies
  # cannot carry.
  test "the scan reads the surface from the engine: an issue_comment whose issue is not a pull request" do
    Given "the scan step"
    step = YAML.safe_load(File.read(WORKFLOW_PATH)).fetch("jobs").fetch("authorize").fetch("steps")
      .find { |candidate| candidate["id"] == "scan" }

    Expect
    step.fetch("env").fetch("ISSUE_SURFACE") ==
      "${{ github.event_name == 'issue_comment' && github.event.issue.pull_request == null }}"
  end

  private

  # Run the scan step's `run:` script as bash would on the runner, for an
  # issue_comment event on an issue or a PR, returning the GITHUB_OUTPUT
  # key/value pairs.
  def run_scan(body:, prefix:, issue: true)
    workflow = YAML.safe_load(File.read(WORKFLOW_PATH))
    step = workflow.fetch("jobs").fetch("authorize").fetch("steps").find { |candidate| candidate["id"] == "scan" }
    script = step.fetch("run").gsub("${{ github.event_name }}", "issue_comment")
    Dir.mktmpdir do |dir|
      output_path = File.join(dir, "output")
      File.write(output_path, "")
      env = {
        "COMMENT_BODY" => body, "REVIEW_BODY" => "", "PREFIX" => prefix, "GITHUB_OUTPUT" => output_path,
        "ISSUE_SURFACE" => issue.to_s,
      }
      _stdout, stderr, status = Open3.capture3(env, "bash", "-e", "-c", script)
      raise "scan script failed: #{stderr}" unless status.success?

      File.readlines(output_path, chomp: true).to_h { |line| line.split("=", 2) }
    end
  end
end
