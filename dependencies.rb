# typed: false
# frozen_string_literal: true

# Dependency manifest for dev: the exact Ruby toolchain plus the gem set.
# dev generates Gemfile/Gemfile.lock from these declarations — edit here,
# then run `dev deps update` (re-lock) and `dev up` (install). A released
# ai-flow tree ships this manifest and its lock, so dev installs it
# self-contained where the tree lands. The agent provider is not here:
# every agent pass runs through `dev agent run`, and the provider is the
# deployment's (dev's `agent:` settings), so ai-flow names no vendor.
require "dev/deps"

Dev::Deps.define do
  ruby "4.0.6", tap: "d3mlabs/d3mlabs"

  # Runtime: sorbet-runtime backs the inline sigs and sealed result
  # hierarchies. The one gem the deployed tree's executables need.
  gem "sorbet-runtime"

  group(:development) do
    gem "sorbet"
    gem "tapioca", require: false
    gem "rubocop-d3mlabs", "^1.0", require: false
  end

  group(:test) do
    gem "minitest"
    gem "minitest-reporters"
    gem "rake"
    gem "rspock", "^3.0"
    gem "simplecov", "^1.0"
    # Writes the LCOV report `dev coverage` reads (coverage/lcov.info, one
    # file): the patch-coverage gate the CI test job runs after the suite.
    gem "simplecov-lcov", ">= 0.9, < 1", require: false
    # Skips type-level Sorbet constructs (T.type_alias/sig blocks, T.absurd)
    # so they never read as coverage misses.
    gem "simplecov-sorbet", ">= 0.2, < 1", require: false
  end
end
