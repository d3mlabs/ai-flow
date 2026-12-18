# typed: true
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"
require "yaml"

# bin/build_roles.rb's contract with `dev build ai-flow-roles`: run at the
# project root with `DEV_STAGE` set, it stages one file per role the
# project's dev.yml declares and prints each path; a declaration it cannot
# publish is exit 1 on stderr; no stage to write into is exit 2. Run as a
# subprocess on a tree shaped like the checkout — the script beside a
# `lib` and a `dev.yml` — under the test's own Ruby.
transform!(RSpock::AST::Transformation)
class AiFlow::BuildRolesScriptTest < Minitest::Test
  SCRIPT = File.join(AI_FLOW_ROOT, "bin", "build_roles.rb")

  # A checkout shape: the script under bin/, this checkout's lib beside
  # it, and the dev.yml given.
  def project(dev_yml)
    dir = Dir.mktmpdir("ai-flow-build-roles-")
    FileUtils.mkdir_p(File.join(dir, "bin"))
    FileUtils.cp(SCRIPT, File.join(dir, "bin", "build_roles.rb"))
    FileUtils.ln_s(File.join(AI_FLOW_ROOT, "lib"), File.join(dir, "lib"))
    File.write(File.join(dir, "dev.yml"), dev_yml)
    dir
  end

  # @return [Array(String, String, Integer)] stdout, stderr, exit status
  def run_script(dir, stage:)
    env = stage.nil? ? { "DEV_STAGE" => nil } : { "DEV_STAGE" => stage }
    out, err, status = Open3.capture3(env, RbConfig.ruby, File.join(dir, "bin", "build_roles.rb"), chdir: dir)
    [out, err, status.exitstatus]
  end

  test "the roles dev.yml declares land in DEV_STAGE, one file each, and the paths are printed" do
    Given "a project declaring one grouped role, and a stage"
    dir = project("name: widgets\nrunner_roles:\n  agent:\n    labels: [ai-ask]\n    group: ai-flow\n    workflows: [.github/workflows/a.yml]\n    confined: true\n")
    stage = File.join(dir, "stage")
    FileUtils.mkdir_p(stage)

    When
    out, err, status = run_script(dir, stage: stage)

    Then
    status == 0
    err.empty?
    out == "#{File.join(stage, "agent.yml")}\n"
    YAML.safe_load_file(File.join(stage, "agent.yml")) == { "labels" => ["ai-ask"], "workflows" => [".github/workflows/a.yml"], "confined" => true }

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a dev.yml with nothing to publish is the build's failure, named on stderr" do
    Given
    dir = project("name: widgets\n")
    stage = File.join(dir, "stage")
    FileUtils.mkdir_p(stage)

    When
    out, err, status = run_script(dir, stage: stage)

    Then
    status == 1
    out.empty?
    err.include?("build_roles: dev.yml declares no `runner_roles:`")
    Dir.empty?(stage)

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "without DEV_STAGE there is nowhere to stage: a usage failure naming the verb" do
    Given
    dir = project("name: widgets\nrunner_roles:\n  agent: { labels: [ai-ask] }\n")

    When
    _out, err, status = run_script(dir, stage: nil)

    Then
    status == 2
    err.include?("DEV_STAGE is not set — run through `dev build ai-flow-roles`")

    Cleanup
    FileUtils.rm_rf(dir)
  end
end
