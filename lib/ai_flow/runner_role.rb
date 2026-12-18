# typed: strict
# frozen_string_literal: true

require "yaml"

module AiFlow
  # A runner role as this project publishes it: what its jobs need from a
  # runner — the labels the workflows route on, the workflow files a group
  # admitting the role pins, whether the work step runs confined — and
  # nothing about where the runners sit. A `runner_roles:` declaration in
  # dev.yml may still carry `group:` (with its visibility); that is a
  # fleet owner's placement of the role, dropped at this boundary and
  # never published.
  #
  # The published form is one YAML file per role, `<name>.yml`, a mapping
  # of exactly three keys — `labels`, `workflows`, `confined` — in that
  # order. It is the file a fleet's role loader reads out of the
  # `<project>-roles` archive at the release it pins.
  class RunnerRole
    extend T::Sig
    include ValueEquality::Derived

    # A `runner_roles:` entry that is not a role this project can publish:
    # not a mapping, a reference to another project's role, no labels, or
    # a key whose value is not its shape.
    class DeclarationError < StandardError; end

    LABELS_KEY = "labels"
    WORKFLOWS_KEY = "workflows"
    CONFINED_KEY = "confined"
    # An entry carrying this key references another project's role: that
    # project publishes it, this one cannot.
    REFERENCE_KEY = "from"
    FILE_EXTENSION = ".yml"
    # The name is the file's stem, so it is held to what a file name and a
    # label vocabulary both carry unchanged.
    NAME_PATTERN = /\A[a-z0-9]+(?:[-_][a-z0-9]+)*\z/
    # What `YAML.dump` opens a document with; the published file is the
    # mapping alone.
    DOCUMENT_START = "---\n"

    # @return [String] the role's name — its key under `runner_roles:`
    sig { returns(String) }
    attr_reader :name

    # @return [Array<String>] the labels the project's workflows route on
    sig { returns(T::Array[String]) }
    attr_reader :labels

    # @return [Array<String>] the project's workflow files a group
    #   admitting the role is pinned to
    sig { returns(T::Array[String]) }
    attr_reader :workflows

    # @param name [String]
    # @param labels [Array<String>]
    # @param workflows [Array<String>]
    # @param confined [Boolean] whether the role's work step runs as a
    #   separate non-admin identity
    # @raise [DeclarationError] when the name is not a file stem or the
    #   labels are empty
    sig { params(name: String, labels: T::Array[String], workflows: T::Array[String], confined: T::Boolean).void }
    def initialize(name:, labels:, workflows: [], confined: false)
      raise DeclarationError, "runner role #{name.inspect} is not a name: lower-case letters, digits, `-` or `_`" unless NAME_PATTERN.match?(name)
      raise DeclarationError, "runner role '#{name}' declares no labels — a role is what jobs route on" if labels.empty?

      @name = name
      @labels = T.let(labels.dup.freeze, T::Array[String])
      @workflows = T.let(workflows.dup.freeze, T::Array[String])
      @confined = confined
    end

    class << self
      extend T::Sig

      # The role a dev.yml `runner_roles:` entry declares, placement dropped.
      #
      # @param name [String] the entry's key
      # @param entry [Object] the entry's value as YAML delivered it
      # @return [RunnerRole]
      # @raise [DeclarationError]
      sig { params(name: String, entry: T.untyped).returns(RunnerRole) }
      def from_declaration(name, entry)
        raise DeclarationError, "runner role '#{name}' needs a mapping (labels, workflows, confined)" unless entry.is_a?(Hash)
        if entry.key?(REFERENCE_KEY)
          raise DeclarationError,
            "runner role '#{name}' references another project's role (`#{REFERENCE_KEY}: #{entry[REFERENCE_KEY]}`) — " \
              "that project publishes it; only a role declared here can be"
        end

        new(
          name: name,
          labels: string_list(name, LABELS_KEY, entry.fetch(LABELS_KEY, [])),
          workflows: string_list(name, WORKFLOWS_KEY, entry.fetch(WORKFLOWS_KEY, [])),
          confined: boolean(name, CONFINED_KEY, entry.fetch(CONFINED_KEY, false)),
        )
      end

      private

      # @param name [String] the role, for the message
      # @param key [String] the key read
      # @param raw [Object] its value
      # @return [Array<String>]
      # @raise [DeclarationError]
      sig { params(name: String, key: String, raw: T.untyped).returns(T::Array[String]) }
      def string_list(name, key, raw)
        return raw if raw.is_a?(Array) && raw.all?(String)

        raise DeclarationError, "runner role '#{name}' has a `#{key}:` that is not a list of strings"
      end

      # @param name [String] the role, for the message
      # @param key [String] the key read
      # @param raw [Object] its value
      # @return [Boolean]
      # @raise [DeclarationError]
      sig { params(name: String, key: String, raw: T.untyped).returns(T::Boolean) }
      def boolean(name, key, raw)
        return raw if raw == true || raw == false

        raise DeclarationError, "runner role '#{name}' has a `#{key}:` that is not true or false"
      end
    end

    # Whether the role's work step runs as a separate non-admin identity.
    #
    # @return [Boolean]
    sig { returns(T::Boolean) }
    def confined?
      @confined
    end

    # The published file's name: the role's, with the YAML extension.
    #
    # @return [String] `agent.yml`
    sig { returns(String) }
    def file_name
      "#{@name}#{FILE_EXTENSION}"
    end

    # The published file's text: the three keys, in order, as one YAML
    # mapping.
    #
    # @return [String]
    sig { returns(String) }
    def render
      YAML.dump({ LABELS_KEY => @labels, WORKFLOWS_KEY => @workflows, CONFINED_KEY => @confined }).delete_prefix(DOCUMENT_START)
    end

    sig { override.returns(T::Array[Object]) }
    def equality_members
      [@name, @labels, @workflows, @confined]
    end
  end
end
