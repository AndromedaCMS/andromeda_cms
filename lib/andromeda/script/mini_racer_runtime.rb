# frozen_string_literal: true

module Andromeda
  module Script
    # Runs runtime.js in V8 through the mini_racer gem, inside the Ruby
    # process. Used only when the application bundles mini_racer.
    class MiniRacerRuntime
      RUNTIME_JS = File.expand_path("runtime.js", __dir__)

      # How long one file may run, in milliseconds.
      TIMEOUT_MS = 10_000

      # V8 heap one file may use, in bytes. Past it the file fails rather
      # than V8 aborting the whole Ruby process.
      MAX_MEMORY = 512 * 1024 * 1024

      class << self
        def available?
          require "mini_racer"
          true
        rescue LoadError
          false
        end

        def unavailable_reason
          "the mini_racer gem is not in the application's bundle"
        end
      end

      # @param timeout [Integer] milliseconds one file may run.
      def initialize(timeout: TIMEOUT_MS)
        @source = File.read(RUNTIME_JS)
        @timeout = timeout
      end

      def name = :mini_racer

      # @param input [String] runtime.js's input, as JSON.
      # @return [String] runtime.js's result, as JSON.
      # @raise [Andromeda::JavaScriptError] on a timeout or a promise that
      #   never settles.
      def render(input)
        # A context per file, as Node gets a fresh `vm` context, so one file's
        # globals never reach another; creating one takes under a millisecond.
        context = MiniRacer::Context.new(timeout: @timeout, max_memory: MAX_MEMORY)
        context.eval(@source)
        # `call` cannot return a promise's value, but V8 runs the pending
        # microtasks once the call returns, which settles everything that
        # does not wait on a timer (mini_racer has no timers).
        context.eval(<<~JS)
          globalThis.__andromedaStart = (input) => {
            globalThis.__andromedaResult = undefined;
            __andromedaRender(input).then((result) => { globalThis.__andromedaResult = result; });
          };
        JS
        context.call("__andromedaStart", input)
        context.eval("globalThis.__andromedaResult") ||
          raise(JavaScriptError, "the MDX module did not finish (it waits on something that never happens)")
      rescue MiniRacer::ScriptTerminatedError
        raise JavaScriptError, format("the MDX module ran for more than %g seconds", @timeout / 1000.0)
      rescue MiniRacer::V8OutOfMemoryError
        raise JavaScriptError, "the MDX module used more than #{MAX_MEMORY / 1024 / 1024} MB of memory"
      rescue MiniRacer::Error => e
        # Out of memory and the like: V8 itself gave up, not the content's code.
        raise JavaScriptError, "V8 failed: #{e.message}"
      ensure
        context&.dispose
      end

      def shutdown; end
    end
  end
end
