# frozen_string_literal: true

require "open3"

module Andromeda
  module Script
    # Runs runtime.js in Node: one long-running `node` process
    # (node_host.js) that takes a file per line on stdin and answers on
    # stdout, so a build pays Node's startup once instead of per file.
    # For native Windows, where mini_racer does not build, and any machine
    # that has Node but not the gem.
    class NodeRuntime
      HOST_JS = File.expand_path("node_host.js", __dir__)

      # How long one file may run, in seconds.
      TIMEOUT = 10

      # The only environment Node gets: enough to find executables and temp
      # files and to format dates and text, and nothing that could hold a
      # secret. MDX runs in a `vm` context without `process`, so this is for
      # code that reaches out of it (`vm` is not a sandbox): it must not find
      # RAILS_MASTER_KEY or a cloud credential there.
      ENV_NAMES = %w[PATH HOME TMPDIR TZ LANG LC_ALL LC_CTYPE].freeze

      # Node 18 is the oldest release line that has everything node_host.js
      # and runtime.js use.
      MINIMUM_MAJOR_VERSION = 18

      class << self
        def available?
          !version.nil? && version >= MINIMUM_MAJOR_VERSION
        end

        def unavailable_reason
          node = Andromeda.config.node_path
          return "`#{node}` did not run (set config.node_path to the Node executable)" if version.nil?

          "#{node} is Node #{version}; #{MINIMUM_MAJOR_VERSION} or newer is needed"
        end

        # Major version of `config.node_path`, or nil when it does not run.
        # Checked once per executable.
        def version
          node = Andromeda.config.node_path
          @versions ||= {}
          return @versions[node] if @versions.key?(node)

          @versions[node] = begin
            output, status = Open3.capture2(node, "--version", err: File::NULL)
            status.success? ? output[/\Av(\d+)\./, 1]&.to_i : nil
          rescue SystemCallError
            nil
          end
        end
      end

      # @param timeout [Numeric] seconds one file may run.
      def initialize(timeout: TIMEOUT)
        @node = Andromeda.config.node_path
        @mutex = Mutex.new
        @timeout = timeout
      end

      def name = :node

      # @param input [String] runtime.js's input, as JSON (one line: JSON
      #   escapes every newline inside strings).
      # @return [String] runtime.js's result, as JSON.
      # @raise [Andromeda::JavaScriptError] on a timeout or a Node that stopped.
      def render(input)
        @mutex.synchronize do
          start unless running?
          answered = false
          begin
            @stdin.write(input, "\n")
            @stdin.flush
            line = read_line
            answered = true
            line
          rescue IOError, SystemCallError => e
            raise JavaScriptError, "Node stopped (#{e.class}): #{stderr_tail}"
          ensure
            # Whatever interrupted the exchange -- an error, a timeout, or an
            # exception raised into this thread from outside (Rack::Timeout's
            # Thread#raise) -- Node may still answer this request later, and
            # the next render would read that answer as its own. Starting a
            # fresh process is the only way to be sure it does not.
            stop unless answered
          end
        end
      end

      def shutdown
        @mutex.synchronize { stop }
      end

      private

      # Threads do not survive `fork`, so a forked child (a Puma worker)
      # sees the parent's process as not running and starts its own.
      def running?
        @pid == Process.pid && @wait_thread&.alive?
      end

      def start
        close_inherited_pipes
        @stdin, @stdout, @stderr, @wait_thread = Open3.popen3(environment, @node, HOST_JS, unsetenv_others: true)
        @pid = Process.pid
        @stdin.binmode
        @stdout.binmode
        # Kept short: only the end of what Node printed helps explain a crash.
        @stderr_lines = []
        @stderr_reader = Thread.new do
          @stderr.each_line { |line| (@stderr_lines << line).shift while @stderr_lines.size >= 20 }
        rescue IOError
          nil
        end
      end

      # After a fork, the pipes to the parent's Node are still open here.
      # The process is the parent's to stop, but this copy of its pipes would
      # otherwise leak and keep the parent's Node from seeing its stdin close.
      def close_inherited_pipes
        return if @pid.nil? || @pid == Process.pid

        [@stdin, @stdout, @stderr].each { |io| io.close if io && !io.closed? }
        @wait_thread = nil
      end

      def environment
        ENV_NAMES.each_with_object({}) { |name, env| env[name] = ENV[name] if ENV.key?(name) }
      end

      def read_line
        line = +""
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
        until line.end_with?("\n")
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          raise JavaScriptError, format("the MDX module ran for more than %g seconds", @timeout) if remaining <= 0
          next unless @stdout.wait_readable(remaining)

          chunk = @stdout.read_nonblock(1 << 16, exception: false)
          raise JavaScriptError, "Node stopped: #{stderr_tail}" if chunk.nil?

          line << chunk unless chunk == :wait_readable
        end
        line.force_encoding(Encoding::UTF_8)
      end

      def stop
        # A process started before a fork belongs to the parent.
        return unless @wait_thread && @pid == Process.pid

        [@stdin, @stdout].each { |io| io.close unless io.closed? }
        Process.kill("KILL", @wait_thread.pid) if @wait_thread.alive?
        @wait_thread.join(1)
        @stderr.close unless @stderr.closed?
        @stderr_reader&.join(1)
      rescue SystemCallError
        nil
      ensure
        @wait_thread = nil
      end

      def stderr_tail
        text = @stderr_lines.to_a.join.strip
        text.empty? ? "no output on stderr" : text
      end
    end
  end
end
