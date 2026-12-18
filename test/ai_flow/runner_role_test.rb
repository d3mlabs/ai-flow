# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "support/value_semantics_assertions"
require "yaml"

transform!(RSpock::AST::Transformation)
class AiFlow::RunnerRoleTest < Minitest::Test
  include ValueSemanticsAssertions

  test "a declaration's labels, workflows and confinement are the role; its group is placement and is dropped" do
    Given "ai-flow's agent role as dev.yml declares it, group included"
    entry = {
      "labels" => ["ai-ask", "ai-build"],
      "group" => { "name" => "ai-flow", "visibility" => "all" },
      "workflows" => [".github/workflows/ai-commands.yml"],
      "confined" => true,
    }

    When
    role = AiFlow::RunnerRole.from_declaration("agent", entry)

    Then
    role == AiFlow::RunnerRole.new(name: "agent", labels: ["ai-ask", "ai-build"], workflows: [".github/workflows/ai-commands.yml"], confined: true)
    role.confined?
  end

  test "workflows and confinement default: a role with labels alone is unconfined and pins nothing" do
    When
    role = AiFlow::RunnerRole.from_declaration("editor", { "labels" => ["ue-editor"] })

    Then
    role.workflows == []
    !role.confined?
  end

  test "the published file is `<name>.yml`, a mapping of exactly labels, workflows and confined, in that order" do
    Given
    role = AiFlow::RunnerRole.new(name: "agent", labels: ["ai-ask"], workflows: [".github/workflows/ai-commands.yml"], confined: true)

    When
    text = role.render

    Then "the file name is the role's; the text is the mapping alone — no document marker, no placement key"
    role.file_name == "agent.yml"
    !text.start_with?("---")
    YAML.safe_load(text) == { "labels" => ["ai-ask"], "workflows" => [".github/workflows/ai-commands.yml"], "confined" => true }
    YAML.safe_load(text).keys == ["labels", "workflows", "confined"]
  end

  test "an unconfined role is written with `confined: false`, so the key is always present" do
    Expect
    YAML.safe_load(AiFlow::RunnerRole.new(name: "orchestrator", labels: ["ai-orchestrator"]).render) ==
      { "labels" => ["ai-orchestrator"], "workflows" => [], "confined" => false }
  end

  test "a declaration this project cannot publish is refused naming why: #{why}" do
    When
    AiFlow::RunnerRole.from_declaration(name, entry)

    Then
    e = raises AiFlow::RunnerRole::DeclarationError
    e.message.include?(why)

    Where
    name      | entry                                                | why
    "agent"   | "labels: [x]"                                        | "needs a mapping"
    "agent"   | { "from" => "d3mlabs/ai-flow" }                      | "references another project's role (`from: d3mlabs/ai-flow`)"
    "agent"   | {}                                                   | "declares no labels"
    "agent"   | { "labels" => [] }                                   | "declares no labels"
    "agent"   | { "labels" => "ai-ask" }                             | "`labels:` that is not a list of strings"
    "agent"   | { "labels" => ["ai-ask"], "workflows" => "a.yml" }   | "`workflows:` that is not a list of strings"
    "agent"   | { "labels" => ["ai-ask"], "confined" => "yes" }      | "`confined:` that is not true or false"
    "../etc"  | { "labels" => ["ai-ask"] }                           | "is not a name"
    "Agent"   | { "labels" => ["ai-ask"] }                           | "is not a name"
    ""        | { "labels" => ["ai-ask"] }                           | "is not a name"
  end

  test "a role name is lower-case segments joined by `-` or `_`: #{name.inspect}" do
    Expect
    AiFlow::RunnerRole.new(name: name, labels: ["x"]).file_name == "#{name}.yml"

    Where
    name
    "agent"
    "build-host"
    "ue_editor"
    "slot2"
  end

  test "a runner role is a value" do
    Expect
    assert_value_semantics(
      AiFlow::RunnerRole.new(name: "agent", labels: ["ai-ask"], workflows: [".github/workflows/a.yml"], confined: true),
      equal_to: AiFlow::RunnerRole.from_declaration(
        "agent",
        { "labels" => ["ai-ask"], "group" => "ai-flow", "workflows" => [".github/workflows/a.yml"], "confined" => true },
      ),
      unequal_to: [
        AiFlow::RunnerRole.new(name: "agent", labels: ["ai-ask"], workflows: [".github/workflows/a.yml"], confined: false),
        AiFlow::RunnerRole.new(name: "agent", labels: ["ai-edit"], workflows: [".github/workflows/a.yml"], confined: true),
        AiFlow::RunnerRole.new(name: "agent", labels: ["ai-ask"], confined: true),
        AiFlow::RunnerRole.new(name: "orchestrator", labels: ["ai-ask"], workflows: [".github/workflows/a.yml"], confined: true),
      ],
    )
  end
end
