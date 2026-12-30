# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"

transform!(RSpock::AST::Transformation)
class AiFlow::PlanSubtasksTest < Minitest::Test
  STAGED = <<~BODY
    # Plan

    ## Problem / Opportunity

    - a bullet that is not an entry

    ## Subtasks
    <!-- dev-plan:subtasks staged -->
    - base: The base — repo d3mlabs/dev
    - dependent: The dependent — repo d3mlabs/dev — manual — consumes base, plans#104

    ### A subsection of the section

    - kept: d3mlabs/dev#10 — A node as it stands

    ## Team

    - Champion: @jp
  BODY

  test "a staged section reads as staged with every entry under it, the rest of the body's bullets left out" do
    When "parsing"
    subtasks = AiFlow::PlanSubtasks.parse(STAGED)

    Then
    subtasks.state == AiFlow::PlanSubtasks::State::Staged
    subtasks.entries == [
      "base: The base — repo d3mlabs/dev",
      "dependent: The dependent — repo d3mlabs/dev — manual — consumes base, plans#104",
      "kept: d3mlabs/dev#10 — A node as it stands",
    ]

    Cleanup
    nil
  end

  test "an applied section reads as applied, CRLF and indentation notwithstanding" do
    When "parsing a body GitHub's web editor saved"
    subtasks = AiFlow::PlanSubtasks.parse("# Plan\r\n\r\n## Subtasks\r\n  <!-- dev-plan:subtasks applied -->\r\n  - base: d3mlabs/dev#10 — The base\r\n")

    Then
    subtasks.state == AiFlow::PlanSubtasks::State::Applied
    subtasks.entries == ["base: d3mlabs/dev#10 — The base"]

    Cleanup
    nil
  end

  test "#{name} is no section" do
    Expect
    AiFlow::PlanSubtasks.parse(body).nil?

    Where
    name                          | body
    "a nil body"                  | nil
    "a body with no section"      | "# Plan\n\n## Problem\n\n- x\n"
    "a section with no marker"    | "# Plan\n\n## Subtasks\n\n- a hand-written list\n"
    "a marker outside the section" | "# Plan\n\n<!-- dev-plan:subtasks staged -->\n\n## Subtasks\n\n- x\n"
  end
end
