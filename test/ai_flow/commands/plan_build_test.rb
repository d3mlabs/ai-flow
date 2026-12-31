# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "support/fakes"

transform!(RSpock::AST::Transformation)
class AiFlow::Commands::PlanBuildTest < Minitest::Test
  REPO = "d3mlabs/plans"
  REPLY = "assign @d3mlabs-buildhost to drive this plan"

  def run_build(body:, github: FakeGitHub.new)
    context = ContextBuilder.issue_comment(owner_repo: REPO, number: 104, body: body)
    segment = AiFlow::CommentParser.new.parse(body).fetch(0)
    command = AiFlow::Commands::PlanBuild.new(context: context, result_writer: AiFlow::ResultWriter.new(github: github))
    command.run(segment)
    github
  end

  # plans#139, *`/build` leaves the issue surface*: assigning the build
  # user is the act that hands a plan to the org's relays, and `/build`
  # on an issue answers with that one line — whatever rides on the
  # command — and writes nothing else.
  test "/build on an issue is answered with the assignment to make, in place, and nothing else is written — #{name}" do
    When "running"
    github = run_build(body: body)

    Then "the one write is the command comment edited with the line; no comment posted, no label, no assignee, no body"
    github.calls == [[:update_issue_comment, REPO, 55]]
    github.comment_edit_history == ["#{body}\n\n> ℹ️ **/build** — #{REPLY}"]
    github.comments.empty?

    Where
    name                  | body
    "bare"                | "/build"
    "--split"             | "/build --split"
    "--model"             | "/build --model claude-fable-5-1"
    "an instruction"      | "/build make it faster"
    "a quote"             | "> the carve system\n\n/build"
  end

  test "the login in the line is the build user ai-flow names, dev's `Dev::Plan::DriverIdentity::BUILD_USER_LOGIN`" do
    Expect
    AiFlow::Commands::PlanBuild::BUILD_USER_LOGIN == "d3mlabs-buildhost"
    AiFlow::Commands::PlanBuild::REPLY == REPLY
  end
end
