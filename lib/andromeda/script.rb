# frozen_string_literal: true

require_relative "script/mini_racer_runtime"
require_relative "script/node_runtime"
require_relative "script/module_graph"
require_relative "script/document"

module Andromeda
  # Runs the JavaScript in MDX, as Astro does: the whole file is compiled to
  # one module (Andromeda::Compiler), run in a JavaScript runtime, and
  # rendered to HTML, with components rendered as Rails partials.
  #
  # Two runtimes are supported. mini_racer (V8 inside the Ruby process) is
  # used when the application bundles the gem; it is not a dependency of
  # this one, being large and unavailable on native Windows. Node is the
  # alternative there and anywhere else it is installed. With neither, MDX
  # goes through the Ruby renderer, which covers literals, `frontmatter.x`
  # and JSON imports, so such content builds the same either way.
  module Script
    RUNTIMES = {
      mini_racer: MiniRacerRuntime,
      node: NodeRuntime
    }.freeze

    # Guards the memoized runtime: threaded servers convert content from
    # several requests at once, and two of them building a Node runtime at
    # the same time would leave one `node` running unowned.
    LOCK = Mutex.new

    class << self
      # The runtime `Andromeda.config.js_runtime` selects, or nil for none.
      # Kept for the process: a Node runtime holds a running `node`.
      #
      # @return [MiniRacerRuntime, NodeRuntime, nil]
      # @raise [Andromeda::ConfigurationError] for a runtime that is pinned
      #   but not available, or an unknown setting.
      def runtime
        setting = Andromeda.config.js_runtime&.to_sym
        key = [setting, Andromeda.config.node_path]
        LOCK.synchronize do
          return @runtime if defined?(@runtime) && @runtime_key == key

          @runtime&.shutdown
          @runtime_key = nil
          @runtime = build(setting)
          @runtime_key = key
          @runtime
        end
      end

      # The name of the runtime in use (`:mini_racer`, `:node` or `:none`),
      # part of what converted content depends on.
      def runtime_name
        runtime&.name || :none
      end

      # Stops a running Node process; the next `runtime` starts afresh.
      def reset!
        LOCK.synchronize do
          @runtime&.shutdown
          remove_instance_variable(:@runtime) if defined?(@runtime)
          @runtime_key = nil
        end
      end

      private

      def build(setting)
        case setting
        when :auto, nil
          RUNTIMES.each_value { |klass| return klass.new if klass.available? }
          nil
        when :none then nil
        when *RUNTIMES.keys
          klass = RUNTIMES.fetch(setting)
          raise ConfigurationError, "config.js_runtime is #{setting.inspect}, but #{klass.unavailable_reason}" unless klass.available?

          klass.new
        else
          raise ConfigurationError,
                "config.js_runtime must be :auto, :mini_racer, :node or :none, not #{setting.inspect}"
        end
      end
    end
  end
end
