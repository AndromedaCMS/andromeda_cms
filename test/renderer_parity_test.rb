# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"

# MDX goes through the JavaScript path when a runtime is installed and
# through Andromeda::Renderer otherwise, and a site should not change when a
# runtime appears or goes away. Each case runs through both and compares the
# HTML, ignoring only the whitespace between tags and how a void element is
# closed, which differ by serializer.
#
# Footnotes are the known difference: Astro writes `data-footnote-ref=""`
# for Markdown and `data-footnote-ref="true"` for MDX, and each path follows
# its own. Only their ids and links are compared.
module RendererParityTests
  CASES = {
    "heading and emphasis" => "## Hello *world*\n",
    "link with a quote and an ampersand" => "See [the docs](https://example.com/a?b=1&c=\"d\").\n",
    "list with code and strong" => "- `a`\n- **b**\n",
    "table" => "| a | b |\n|---|---|\n| 1 | 2 |\n",
    "image with a quote in its alt" => "![alt \"q\"](https://example.com/x.png)\n",
    "highlighted code block" => "```ruby\nputs 1\n```\n",
    "aria attribute set to true" => "<span aria-hidden={true}>x</span>\n",
    "boolean attribute set to true" => "<div hidden={true}>x</div>\n",
    "boolean attribute set to false" => "<div hidden={false}>x</div>\n",
    "data attribute set to false" => "<div data-open={false}>x</div>\n",
    "number attribute" => "<td colSpan={2}>x</td>\n",
    "string expression is escaped" => "{\"<b>\"}\n",
    "component with children" => "<Callout>Hi</Callout>\n"
  }.freeze

  class RubyComponents
    def render(name, _attributes, children_html, _node) = "<c-#{name}>#{children_html}</c-#{name}>"
  end

  class ScriptComponents
    def render_call(name, _props, content, _slots) = "<c-#{name}>#{content}</c-#{name}>"
  end

  def setup
    @dir = File.realpath(Dir.mktmpdir("andromeda-parity"))
    @previous_root = Andromeda.config.instance_variable_get(:@project_root)
    Andromeda.config.project_root = @dir
  end

  def teardown
    Andromeda.config.project_root = @previous_root
    FileUtils.rm_rf(@dir)
  end

  CASES.each do |name, source|
    define_method("test_#{name.tr(' ', '_')}") do
      assert_equal normalize(ruby_html(source)), normalize(script_html(source))
    end
  end

  def test_footnote_ids_and_links
    source = "Text[^a\"b]\n\n[^a\"b]: Note.\n"
    ids = ->(html) { html.scan(/(?:id|href)="([^"]*)"/).flatten }

    assert_equal ids.call(ruby_html(source)), ids.call(script_html(source))
  end

  private

  def ruby_html(source)
    tree = Andromeda::Parser.parse(source, mdx: true, path: write(source))
    Andromeda::Renderer.new(components: RubyComponents.new, image_resolver: ->(url, _node) { url }).render(tree).html
  end

  def script_html(source)
    Andromeda::Script::Document.new(
      source: source, path: write(source), frontmatter: {}, content_root: @dir,
      image_resolver: ->(url, _node) { url }, components: ->(_imports) { ScriptComponents.new }
    ).render(runtime).html
  end

  def write(source)
    path = File.join(@dir, "page.mdx")
    File.write(path, source)
    path
  end

  def normalize(html)
    html.gsub(/>\s+</, "><").gsub(" />", "/>").strip
  end
end

class RendererParityMiniRacerTest < Minitest::Test
  include RendererParityTests

  def setup
    skip "mini_racer is not installed" unless Andromeda::Script::MiniRacerRuntime.available?
    super
  end

  def runtime = @runtime ||= Andromeda::Script::MiniRacerRuntime.new
end

class RendererParityNodeTest < Minitest::Test
  include RendererParityTests

  def setup
    skip "Node #{Andromeda::Script::NodeRuntime::MINIMUM_MAJOR_VERSION}+ is not installed" unless Andromeda::Script::NodeRuntime.available?
    super
  end

  def runtime = @runtime ||= Andromeda::Script::NodeRuntime.new

  def teardown
    @runtime&.shutdown
    super
  end
end
