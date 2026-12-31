# typed: true
# frozen_string_literal: true

# In-memory stand-ins for the machine-side boundaries of `ai-flow adopt`
# on a personal account: dev's credential store, the browser, and the
# loopback round trip. Each subclasses the real class so sorbet-runtime's
# sigs accept it at the injection seams.

# The machine as `ai-flow adopt` shells to it: `dev cred get/set` over an
# in-memory store, `dev deps path ai-flow` answering installed or not, the
# browser opener recording its URL. Anything else is an error — adopt
# runs nothing else on the adopter's machine.
class AdoptionExecutor < AiFlow::Executor
  attr_reader :credentials, :opened

  # @param credentials [Hash{String => String}] the store, keyed "namespace key"
  # @param ai_flow_installed [Boolean] what `dev deps path ai-flow` answers
  def initialize(credentials: {}, ai_flow_installed: true)
    @credentials = credentials.dup
    @ai_flow_installed = ai_flow_installed
    @opened = []
  end

  def capture(*argv, stdin: nil, chdir: nil, env: {})
    case argv
    in ["dev", "cred", "get", namespace, key]
      value = @credentials["#{namespace} #{key}"]
      value ? ["#{value}\n", "", true] : ["", "#{namespace} #{key} required. (Dev::Credentials::MissingCredentialError)\n", false]
    in ["dev", "cred", "set", namespace, key]
      @credentials["#{namespace} #{key}"] = stdin
      ["", "", true]
    in ["dev", "deps", "path", "ai-flow"]
      @ai_flow_installed ? ["/Users/Shared/dev/gh/d3mlabs/ai-flow/v1.1.2\n", "", true] : ["", "dev: 'ai-flow' names no locked target — run dev deps update\n", false]
    in ["open" | "xdg-open", url]
      @opened << url
      ["", "", true]
    else
      raise "adopt ran something unexpected on the machine: #{argv.join(" ")}"
    end
  end
end

# The dev.yml of a dev-managed repo as an adopter writes it: nothing about
# runners, which are the fleet owner's to declare.
DEV_YML = "name: widgets\ncommands:\n  test:\n    run: rake test\n"

# The credential store as a hash: what was fetched and stored is readable.
class FakeCredentialStore < AiFlow::Adoption::CredentialStore
  attr_reader :values, :fetched

  def initialize(values = {})
    @values = values.dup
    @fetched = []
  end

  def fetch(key)
    @fetched << key
    @values[key]
  end

  def store(key, value)
    @values[key] = value
  end
end

# A browser that records the one URL it was asked to open.
class FakeBrowser < AiFlow::Adoption::Browser
  attr_reader :opened

  def initialize(ok: true)
    @ok = ok
    @opened = []
  end

  def open(url)
    @opened << url
    @ok
  end
end

# A loopback handoff with no socket: a fixed port, a scripted callback —
# the code the browser would have brought back, or a timeout.
class FakeLoopbackHandoff < AiFlow::Adoption::LoopbackHandoff
  attr_reader :pages, :opened, :closed

  def initialize(code: nil)
    @code = code
    @pages = []
    @opened = false
    @closed = false
  end

  def open
    @opened = true
  end

  def port
    4000
  end

  def await(page:)
    @pages << page
    raise AiFlow::Adoption::LoopbackHandoff::TimeoutError, "no browser callback within 300s" if @code.nil?

    @code
  end

  def close
    @closed = true
  end
end
