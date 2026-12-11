# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class AiFlow::Adoption::DevLinesTest < Minitest::Test
  # `dev deps path ai-flow` as the adopting checkout answers it.
  class DevExecutor < AiFlow::Executor
    attr_reader :chdirs

    def initialize(out: "", err: "", ok: true)
      @result = [out, err, ok]
      @chdirs = []
    end

    def capture(*argv, stdin: nil, chdir: nil, env: {})
      raise "unexpected: #{argv.join(" ")}" unless argv == ["dev", "deps", "path", "ai-flow"]

      @chdirs << chdir
      @result
    end
  end

  def with_checkout(dev_yml: nil)
    Dir.mktmpdir do |checkout|
      File.write(File.join(checkout, "dev.yml"), dev_yml) if dev_yml
      yield checkout
    end
  end

  test "the pin is settled when dev has ai-flow installed in the checkout, asked there" do
    Given
    executor = DevExecutor.new(out: "/Users/Shared/dev/gh/d3mlabs/ai-flow/v1.1.2\n")

    When
    outcome, = with_checkout(dev_yml: "name: x\n") { |checkout| AiFlow::Adoption::DevLines.new(executor: executor).converge(checkout) }

    Then
    outcome == AiFlow::Adoption::Outcome::Settled.new(
      step: "dependencies.rb ai-flow pin", detail: "installed by dev up at /Users/Shared/dev/gh/d3mlabs/ai-flow/v1.1.2",
    )
    executor.chdirs.size == 1

    Cleanup
    nil
  end

  test "a pin dev does not know is a finding with the row to add and the two commands after it" do
    Given
    executor = DevExecutor.new(err: "dev: 'ai-flow' names no locked target (locked: SML) — run dev deps update\n", ok: false)

    When
    outcome, = with_checkout(dev_yml: "name: x\n") { |checkout| AiFlow::Adoption::DevLines.new(executor: executor).converge(checkout) }

    Then
    outcome == AiFlow::Adoption::Outcome::Finding.new(
      step: "dependencies.rb ai-flow pin",
      detail: "dev does not have ai-flow installed here (dev: 'ai-flow' names no locked target (locked: SML) — run dev deps update)",
      remedy: 'add `gh "d3mlabs/ai-flow", "^1", assets: "ai-flow-*.zip"` to dependencies.rb, in the group the agent host holds, ' \
        "then dev deps update ai-flow && dev up",
    )

    Cleanup
    nil
  end

  test "the agent role is settled when dev.yml references it from d3mlabs/ai-flow" do
    Given
    dev_yml = "name: snappy\nrunner_roles:\n  agent: { from: d3mlabs/ai-flow }\n"

    When
    _pin, role = with_checkout(dev_yml: dev_yml) { |checkout| AiFlow::Adoption::DevLines.new(executor: DevExecutor.new).converge(checkout) }

    Then
    role == AiFlow::Adoption::Outcome::Settled.new(step: "dev.yml agent role", detail: "agent role referenced from d3mlabs/ai-flow")

    Cleanup
    nil
  end

  test "a dev.yml without the role, or with another origin, is a finding carrying the lines to add" do
    When
    _pin, role = with_checkout(dev_yml: dev_yml) { |checkout| AiFlow::Adoption::DevLines.new(executor: DevExecutor.new).converge(checkout) }

    Then
    role == AiFlow::Adoption::Outcome::Finding.new(
      step: "dev.yml agent role",
      detail: detail,
      remedy: "add to dev.yml:\nrunner_roles:\n  agent: { from: d3mlabs/ai-flow }\n" \
        "then dev runner register --role agent --slots K from this checkout on the agent host",
    )

    Where
    dev_yml                                                 | detail
    "name: snappy\n"                                        | "no agent runner role"
    "name: snappy\nrunner_roles:\n  agent: { from: x/y }\n" | "agent role referenced from x/y, not d3mlabs/ai-flow"
  end

  test "no dev.yml at all is a finding: the repo is not dev-managed" do
    When
    _pin, role = with_checkout { |checkout| AiFlow::Adoption::DevLines.new(executor: DevExecutor.new).converge(checkout) }

    Then
    role == AiFlow::Adoption::Outcome::Finding.new(
      step: "dev.yml agent role", detail: "no dev.yml", remedy: "the repo is not dev-managed; ai-flow's jobs run dev up",
    )

    Cleanup
    nil
  end

  test "an unparseable dev.yml is a finding, not a crash" do
    When
    _pin, role = with_checkout(dev_yml: "name: [\n") { |checkout| AiFlow::Adoption::DevLines.new(executor: DevExecutor.new).converge(checkout) }

    Then
    role.is_a?(AiFlow::Adoption::Outcome::Finding)
    role.detail.start_with?("dev.yml is not valid YAML")

    Cleanup
    nil
  end
end
