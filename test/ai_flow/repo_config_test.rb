# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class AiFlow::RepoConfigTest < Minitest::Test
  def load_config(content)
    Dir.mktmpdir("ai-flow-config-test-") do |dir|
      unless content.nil?
        FileUtils.mkdir_p(File.join(dir, ".github"))
        File.write(File.join(dir, ".github", "ai-flow.yml"), content)
      end
      return AiFlow::RepoConfig.load(dir)
    end
  end

  test "the defaults: no knowledge repo, build capture on" do
    Given "no ai-flow.yml at all"
    config = load_config(nil)

    Expect "the loop-friendly defaults"
    config.knowledge_repo.nil?
    config.learn_on_build? == true

    Cleanup
    nil
  end

  test "the learn section and knowledge_repo read through" do
    Given "a fully configured file"
    config = load_config("knowledge_repo: d3mlabs/knowledge\nlearn:\n  on_build: false\n")

    Expect
    config.knowledge_repo == "d3mlabs/knowledge"
    config.learn_on_build? == false

    Cleanup
    nil
  end

  test "a blank knowledge_repo counts as unset" do
    Given "an empty-string value"
    config = load_config("knowledge_repo: \"\"\n")

    Expect
    config.knowledge_repo.nil?

    Cleanup
    nil
  end

  test "models coerces to Command keys, dropping unknown, blank, and non-string entries" do
    Given "a models section mixing valid links with every kind of junk"
    config = load_config("models:\n  default: gpt-5\n  build: opus\n  ask: \"\"\n  split: 3\n  potato: nope\n")

    Expect "only the recognized non-blank string links survive, as value objects"
    config.models == { AiFlow::Command::Build.new => AiFlow::ModelSelection::Named.new("opus") }
    config.default_model == AiFlow::ModelSelection::Named.new("gpt-5")

    Cleanup
    nil
  end

  test "a blank default counts as unset" do
    Given "a models section whose only value is a blank default"
    config = load_config("models:\n  default: \"\"\n")

    Expect
    config.default_model.nil?
    config.models == {}

    Cleanup
    nil
  end

  test "no ai-flow.yml, or one without retired keys, raises no notice" do
    Given "a file that sets only what ai-flow still reads"
    config = load_config("models:\n  default: m\n")

    Expect
    load_config(nil).retired_notices == []
    config.retired_notices == []

    Cleanup
    nil
  end

  test "a retired key still set is noticed once, naming where it lives now: #{name}" do
    Given "a config carrying the pre-delegation shape"
    config = load_config(yaml)

    Expect "one notice per retired key, each naming its destination"
    config.retired_notices.size == count
    config.retired_notices.first.start_with?(".github/ai-flow.yml sets `#{key}`, which ai-flow no longer reads")
    config.retired_notices.first.include?(destination)

    Where
    name              | yaml                                                     | count | key           | destination
    "mcp.allow"       | "mcp:\n  allow: [unreal-mcp]\n"                          | 1     | "mcp.allow"   | "`agent: mcp: allow:` in the repo's dev.yml"
    "mcp.session"     | "mcp:\n  session:\n    start: bin/start\n"               | 1     | "mcp.session" | "`dev plan build`"
    "workspace"       | "workspace: persistent\n"                                | 1     | "workspace"   | "`dev plan build`"
    "mcp.allow+space" | "workspace: persistent\nmcp:\n  allow: [unreal-mcp]\n"   | 2     | "mcp.allow"   | "dev.yml"
  end

  test "a scalar where a mapping was is not a retired key" do
    Given "mcp set to a scalar — it has no allow child"
    config = load_config("mcp: yes\n")

    Expect
    config.retired_notices == []

    Cleanup
    nil
  end
end
