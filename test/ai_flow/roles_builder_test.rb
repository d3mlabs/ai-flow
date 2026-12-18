# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "tmpdir"
require "yaml"

transform!(RSpock::AST::Transformation)
class AiFlow::RolesBuilderTest < Minitest::Test
  # A checkout holding only the dev.yml given, and a fresh stage beside it.
  def checkout(dev_yml)
    dir = Dir.mktmpdir("ai-flow-roles-")
    File.write(File.join(dir, "dev.yml"), dev_yml) unless dev_yml.nil?
    dir
  end

  def stage_in(dir)
    stage = File.join(dir, "stage")
    FileUtils.mkdir_p(stage)
    stage
  end

  test "the stage gets one file per declared role, in declaration order, with placement dropped" do
    Given "a project declaring two roles, one grouped"
    dir = checkout(<<~YAML)
      name: widgets
      runner_roles:
        agent:
          labels: [ai-ask, ai-build]
          group: ai-flow
          workflows: [.github/workflows/ai-commands.yml]
          confined: true
        orchestrator:
          labels: [ai-orchestrator]
          group: { name: ai-orchestrator, visibility: all }
          workflows: [.github/workflows/ai-commands.yml]
    YAML
    stage = stage_in(dir)

    When
    written = AiFlow::RolesBuilder.new(root: dir).fill(stage)

    Then "two files named for the roles, each holding the role's needs and nothing of its placement"
    written == [File.join(stage, "agent.yml"), File.join(stage, "orchestrator.yml")]
    Dir.children(stage).sort == ["agent.yml", "orchestrator.yml"]
    YAML.safe_load_file(File.join(stage, "agent.yml")) ==
      { "labels" => ["ai-ask", "ai-build"], "workflows" => [".github/workflows/ai-commands.yml"], "confined" => true }
    YAML.safe_load_file(File.join(stage, "orchestrator.yml")) ==
      { "labels" => ["ai-orchestrator"], "workflows" => [".github/workflows/ai-commands.yml"], "confined" => false }
    !File.read(File.join(stage, "orchestrator.yml")).include?("visibility")

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a dev.yml declaring no roles has nothing to publish: #{dev_yml.inspect}" do
    Given
    dir = checkout(dev_yml)

    When
    AiFlow::RolesBuilder.new(root: dir).roles

    Then
    e = raises AiFlow::RolesBuilder::NoRolesError
    e.message.include?("declares no `runner_roles:`")

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    dev_yml
    "name: widgets\n"
    "name: widgets\nrunner_roles:\n"
    "name: widgets\nrunner_roles: {}\n"
  end

  test "a dev.yml that is not a project manifest is refused naming why: #{why}" do
    Given
    dir = checkout(dev_yml)

    When
    AiFlow::RolesBuilder.new(root: dir).roles

    Then
    e = raises AiFlow::RolesBuilder::ManifestError
    e.message.include?(why)

    Cleanup
    FileUtils.rm_rf(dir)

    Where
    dev_yml                                  | why
    nil                                      | "no dev.yml at"
    "name: [\n"                              | "dev.yml is not valid YAML"
    "- a list\n"                             | "dev.yml must be a YAML mapping"
    "name: widgets\nrunner_roles: [agent]\n" | "`runner_roles:` must be a mapping of role name to declaration"
  end

  test "a role that cannot be published surfaces as the role's own refusal, and nothing is staged" do
    Given "a dev.yml referencing another project's role"
    dir = checkout("name: widgets\nrunner_roles:\n  agent: { from: d3mlabs/ai-flow }\n")
    stage = stage_in(dir)

    When
    AiFlow::RolesBuilder.new(root: dir).fill(stage)

    Then
    raises AiFlow::RunnerRole::DeclarationError
    Dir.empty?(stage)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "this checkout publishes the agent and orchestrator roles the reusable workflows route on" do
    When
    roles = AiFlow::RolesBuilder.new(root: AI_FLOW_ROOT).roles.to_h { |role| [role.name, role] }

    Then "two roles pinned to the two reusable workflows: the agent with one label per command, confined; the orchestrator with the one capability label, unconfined"
    roles.keys == ["agent", "orchestrator"]
    roles.values.all? { |role| role.workflows == [".github/workflows/ai-commands.yml", ".github/workflows/origin-firing.yml"] }
    roles.fetch("agent").labels == ["ai-ask", "ai-edit", "ai-split", "ai-build", "ai-learn"]
    roles.fetch("agent").confined?
    roles.fetch("orchestrator").labels == ["ai-orchestrator"]
    !roles.fetch("orchestrator").confined?
  end
end
