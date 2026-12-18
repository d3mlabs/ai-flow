# typed: strict
# frozen_string_literal: true

require "yaml"

module AiFlow
  # The `ai-flow-roles` target's builder (dev.yml `builder:`): fills the
  # stage dev hands it with one file per runner role this checkout's
  # dev.yml declares (RunnerRole#render, as `<name>.yml`), and nothing
  # else — the archive packager zips the stage as the release asset a
  # fleet pins. A dev.yml declaring no roles has nothing to publish and
  # is refused rather than staged empty.
  class RolesBuilder
    extend T::Sig

    # dev.yml cannot be read as a project manifest: absent, not YAML, not
    # a mapping, or `runner_roles:` not a mapping of name to role.
    class ManifestError < StandardError; end

    # dev.yml declares no runner roles — the target would ship nothing.
    class NoRolesError < StandardError; end

    DEV_YML = "dev.yml"
    ROLES_KEY = "runner_roles"

    # @param root [String] the checkout whose dev.yml declares the roles
    sig { params(root: String).void }
    def initialize(root:)
      @root = root
    end

    # The roles dev.yml declares, in declaration order, placement dropped.
    #
    # @return [Array<RunnerRole>]
    # @raise [ManifestError]
    # @raise [NoRolesError]
    # @raise [RunnerRole::DeclarationError]
    sig { returns(T::Array[RunnerRole]) }
    def roles
      declarations = manifest.fetch(ROLES_KEY, nil)
      raise NoRolesError, "#{DEV_YML} declares no `#{ROLES_KEY}:` — nothing to publish as a roles target" if declarations.nil? || declarations == {}
      raise ManifestError, "#{DEV_YML} `#{ROLES_KEY}:` must be a mapping of role name to declaration" unless declarations.is_a?(Hash)

      declarations.map { |name, entry| RunnerRole.from_declaration(name.to_s, entry) }
    end

    # Write one file per role into +stage+.
    #
    # @param stage [String] the directory dev handed the builder (`DEV_STAGE`)
    # @return [Array<String>] the files written, in role order
    # @raise [ManifestError]
    # @raise [NoRolesError]
    # @raise [RunnerRole::DeclarationError]
    sig { params(stage: String).returns(T::Array[String]) }
    def fill(stage)
      roles.map do |role|
        path = File.join(stage, role.file_name)
        File.write(path, role.render)
        path
      end
    end

    private

    # @return [Hash] dev.yml's top-level mapping
    # @raise [ManifestError]
    sig { returns(T::Hash[T.untyped, T.untyped]) }
    def manifest
      path = File.join(@root, DEV_YML)
      raise ManifestError, "no #{DEV_YML} at #{@root} — the roles are read from the project's manifest" unless File.exist?(path)

      parsed = YAML.safe_load_file(path)
      raise ManifestError, "#{DEV_YML} must be a YAML mapping" unless parsed.is_a?(Hash)

      parsed
    rescue Psych::SyntaxError => e
      raise ManifestError, "#{DEV_YML} is not valid YAML: #{e.message}"
    end
  end
end
