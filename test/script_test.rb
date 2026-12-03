# frozen_string_literal: true

require "test_helper"

# Andromeda::Script.runtime: which JavaScript runtime config.js_runtime
# selects, and how a pinned but missing one fails.
class ScriptTest < Minitest::Test
  def setup
    @previous = [Andromeda.config.js_runtime, Andromeda.config.node_path]
    Andromeda::Script.reset!
  end

  def teardown
    Andromeda.config.js_runtime, Andromeda.config.node_path = @previous
    Andromeda::Script.reset!
  end

  def test_none_disables_the_javascript_path
    Andromeda.config.js_runtime = :none

    assert_nil Andromeda::Script.runtime
    assert_equal :none, Andromeda::Script.runtime_name
  end

  def test_auto_prefers_mini_racer_then_node
    Andromeda.config.js_runtime = :auto
    expected =
      if Andromeda::Script::MiniRacerRuntime.available? then :mini_racer
      elsif Andromeda::Script::NodeRuntime.available? then :node
      else :none
      end

    assert_equal expected, Andromeda::Script.runtime_name
  end

  def test_auto_without_node_falls_back_to_the_next_runtime_or_none
    Andromeda.config.js_runtime = :auto
    Andromeda.config.node_path = "/nonexistent/node"

    expected = Andromeda::Script::MiniRacerRuntime.available? ? :mini_racer : :none
    assert_equal expected, Andromeda::Script.runtime_name
  end

  def test_a_pinned_runtime_that_is_missing_is_a_configuration_error
    Andromeda.config.js_runtime = :node
    Andromeda.config.node_path = "/nonexistent/node"

    error = assert_raises(Andromeda::ConfigurationError) { Andromeda::Script.runtime }
    assert_match(/config\.js_runtime is :node/, error.message)
  end

  def test_an_unknown_setting_is_a_configuration_error
    Andromeda.config.js_runtime = :deno

    assert_raises(Andromeda::ConfigurationError) { Andromeda::Script.runtime }
  end

  def test_the_runtime_is_kept_until_the_setting_changes
    skip "Node is not installed" unless Andromeda::Script::NodeRuntime.available?

    Andromeda.config.js_runtime = :node
    first = Andromeda::Script.runtime

    assert_same first, Andromeda::Script.runtime
    Andromeda.config.js_runtime = :none
    assert_nil Andromeda::Script.runtime
  end
end
