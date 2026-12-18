#!/usr/bin/env ruby
# frozen_string_literal: true

# The `ai-flow-roles` target's `builder:` (dev.yml). dev runs it at the
# project root with `DEV_STAGE` naming the fresh directory to stage into;
# it writes one file per runner role dev.yml declares and prints each
# path. A declaration that cannot be published is reported on stderr with
# exit 1, which dev reports as the build's failure.
#
# Usage: ./bin/build_roles.rb   (DEV_STAGE set by dev build)

root = File.expand_path("..", __dir__)
$LOAD_PATH.unshift(File.join(root, "lib"))

require "ai_flow"

stage = ENV.fetch("DEV_STAGE") do
  warn "build_roles: DEV_STAGE is not set — run through `dev build ai-flow-roles`"
  exit 2
end

begin
  AiFlow::RolesBuilder.new(root: root).fill(stage).each { |path| puts path }
rescue AiFlow::RolesBuilder::ManifestError, AiFlow::RolesBuilder::NoRolesError, AiFlow::RunnerRole::DeclarationError => e
  warn "build_roles: #{e.message}"
  exit 1
end
