# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class AiFlow::Adoption::DependencyPinTest < Minitest::Test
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
    outcome = with_checkout(dev_yml: "name: x\n") { |checkout| AiFlow::Adoption::DependencyPin.new(executor: executor).converge(checkout) }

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
    outcome = with_checkout(dev_yml: "name: x\n") { |checkout| AiFlow::Adoption::DependencyPin.new(executor: executor).converge(checkout) }

    Then
    outcome == AiFlow::Adoption::Outcome::Finding.new(
      step: "dependencies.rb ai-flow pin",
      detail: "dev does not have ai-flow installed here (dev: 'ai-flow' names no locked target (locked: SML) — run dev deps update)",
      remedy: 'add `gh "d3mlabs/ai-flow", "^1", assets: "ai-flow-[0-9]*.zip"` to dependencies.rb, in the group the agent host holds, ' \
        "then dev deps update ai-flow && dev up",
    )

    Cleanup
    nil
  end

  test "the pin is the one line: a dev.yml is neither read nor written, whatever it declares — #{dev_yml.inspect}" do
    When
    outcome, written = with_checkout(dev_yml: dev_yml) do |checkout|
      outcome = AiFlow::Adoption::DependencyPin.new(executor: DevExecutor.new).converge(checkout)
      [outcome, dev_yml && File.read(File.join(checkout, "dev.yml"))]
    end

    Then
    outcome.is_a?(AiFlow::Adoption::Outcome::Settled)
    written == dev_yml

    Where
    dev_yml
    nil
    "name: snappy\n"
    "name: snappy\ncommands:\n  test:\n    run: rake test\n"
    "name: snappy\nrunner_roles:\n  editor: { labels: [ue-editor] }\n"
  end
end
