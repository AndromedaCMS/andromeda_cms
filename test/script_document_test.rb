# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"

# Andromeda::Script::Document end to end: compile, resolve imports, run in
# a JavaScript runtime, render components. Every test runs once per
# runtime that is installed (see the subclasses at the bottom), since the
# two must render the same.
#
# The expected HTML is what Astro builds from the same MDX; it was checked
# against an Astro 7 build of each case.
module ScriptDocumentTests
  # Records component calls and renders them as a visible stand-in.
  class RecordingComponents
    attr_reader :calls, :imports

    def initialize(imports)
      @imports = imports
      @calls = []
    end

    def render_call(name, props, content, slots)
      @calls << { name: name, props: props, content: content, slots: slots }
      slot_html = slots.map { |slot, html| %(<#{slot}>#{html}</#{slot}>) }.join
      %(<c-#{name.downcase.tr('.', '-')}>#{slot_html}#{content}</c-#{name.downcase.tr('.', '-')}>)
    end
  end

  def setup
    @dir = File.realpath(Dir.mktmpdir("andromeda-script"))
    @previous_root = Andromeda.config.instance_variable_get(:@project_root)
    Andromeda.config.project_root = @dir
    @resolved_images = []
  end

  def teardown
    Andromeda.config.project_root = @previous_root
    FileUtils.rm_rf(@dir)
  end

  def write(relative, content)
    path = File.join(@dir, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  # @return [Andromeda::Renderer::Result]
  def render(source, frontmatter: {}, path: "content/page.mdx")
    file = write(path, source)
    document = Andromeda::Script::Document.new(
      source: source, path: file, frontmatter: frontmatter, content_root: File.dirname(file),
      image_resolver: lambda { |url, node|
        @resolved_images << [url, node[:position][:start]]
        "/resolved/#{File.basename(url)}"
      },
      components: ->(imports) { @components = RecordingComponents.new(imports) }
    )
    document.render(runtime)
  end

  def html(source, **options) = render(source, **options).html.delete("\n")

  # ---- JavaScript ----

  def test_expressions_and_exports_run
    assert_equal "<p>2|yes|a2|6</p>", html(<<~MDX)
      export function double(n) { return n * 2 }

      {1 + 1}|{true ? "yes" : "no"}|{`a${1 + 1}`}|{double(3)}
    MDX
  end

  def test_jsx_values_render_like_astro
    assert_equal "<p>[][][][0][true]ab</p><ul><li>1</li><li>2</li></ul>&lt;b&gt;x&lt;/b&gt;",
                 html(%([{null}][{false}][{undefined}][{0}][{true}]{["a", "b"]}\n\n<ul>{[1, 2].map(n => <li>{n}</li>)}</ul>\n\n{"<b>x</b>"}\n))
  end

  def test_frontmatter_is_the_raw_frontmatter_with_dates
    result = html("{frontmatter.title.toUpperCase()} and {frontmatter.date.getUTCFullYear()}\n",
                  frontmatter: { "title" => "hi", "date" => Date.new(2024, 3, 1) })

    assert_equal "<p>HI and 2024</p>", result
  end

  def test_top_level_await_and_intl
    assert_equal "<p>42 and 2022/2/1</p>", html(<<~MDX)
      export const v = await Promise.resolve(42)

      {v} and {new Intl.DateTimeFormat("ja-JP").format(new Date(2022, 1, 1))}
    MDX
  end

  def test_attributes_follow_astros_rules
    assert_equal %(<div class="a b" style="background-color:red;--x:1" data-x="true" data-y="false" hidden title class="cn">x</div><input checked value="0"/>),
                 html(<<~MDX)
                   <div class:list={["a", { b: true, c: false }]} style={{ backgroundColor: "red", "--x": 1, margin: "" }} data-x={true} data-y={false} hidden={true} disabled={false} title="" className="cn">x</div>

                   <input checked={true} value={0} />
                 MDX
  end

  def test_script_and_style_text_is_output_unescaped_only_when_static
    result = html(<<~MDX)
      export const color = "red"

      <style>{"p > a { color: red }"}</style>

      <script>{"if (a < b) { go('x') }"}</script>

      <style>{`p { color: ${color} }`}</style>
    MDX

    assert_equal "<style>p > a { color: red }</style><script>if (a < b) { go('x') }</script>" \
                 "<style>p { color: red }</style>", result
  end

  def test_each_file_runs_in_its_own_global_scope
    html("{globalThis.leak = 1}\n", path: "content/a.mdx")

    # A line of nothing but an expression is not a paragraph in MDX.
    assert_equal "undefined", html("{typeof globalThis.leak}\n", path: "content/b.mdx")
  end

  # ---- Markdown processed at the hast stage ----

  def test_headings_get_slugs_and_are_returned
    result = render(<<~MDX, frontmatter: { "title" => "Hello World" })
      # {frontmatter.title}

      ## Intro `code`

      ## Intro `code`

      Note[^1].

      [^1]: Text.
    MDX

    assert_includes result.html, %(<h1 id="hello-world">Hello World</h1>)
    assert_includes result.html, %(<h2 id="intro-code-1">Intro <code>code</code></h2>)
    assert_equal [
      { depth: 1, slug: "hello-world", text: "Hello World" },
      { depth: 2, slug: "intro-code", text: "Intro code" },
      { depth: 2, slug: "intro-code-1", text: "Intro code" },
      { depth: 2, slug: "footnote-label", text: "Footnotes" }
    ], result.headings
  end

  def test_footnotes_render_as_astros_mdx_does
    result = html("Text[^a].\n\n[^a]: Note.\n")

    assert_includes result, %(<sup><a href="#user-content-fn-a" id="user-content-fnref-a" data-footnote-ref="true" aria-describedby="footnote-label">1</a></sup>)
    assert_includes result, %(<section data-footnotes="true" class="footnotes"><h2 class="sr-only" id="footnote-label">Footnotes</h2>)
  end

  def test_code_blocks_are_highlighted_by_the_ruby_highlighter
    result = html("```ruby\nputs 1\n```\n\n$$\nx\n$$\n")

    assert_includes result, Andromeda::Renderer::CodeHighlighter.render("puts 1", "ruby").delete("\n")
    refute_includes result, "data-andromeda-code"
    # Astro's MDX leaves math as text.
    assert_includes result, "<p>$$x$$</p>"
  end

  def test_markdown_images_go_through_the_resolver
    result = html("![alt](<./my photo.png>)\n\n<img src=\"./jsx.png\" />\n")

    assert_includes result, %(<img src="/resolved/my photo.png" alt="alt"/>)
    assert_includes result, %(<img src="./jsx.png"/>), "a JSX <img> stays as written, as in Astro"
    assert_equal [["./my photo.png", { line: 1, column: 1 }]], @resolved_images
  end

  # ---- Imports ----

  def test_json_default_and_named_imports
    write("content/data.json", %({"name": "from-json", "list": [1, 2]}))

    assert_equal "<p>from-json, from-json, 2</p>", html(<<~MDX)
      import data, { name } from "./data.json"

      {data.name}, {name}, {data.list.length}
    MDX
  end

  def test_javascript_and_typescript_imports
    write("lib/greet.ts", %(import { suffix } from "./suffix"\nexport const greet = (name: string): string => `hello ${name}${suffix}`\n))
    write("lib/suffix.js", %(export const suffix = "!"\n))
    write("lib/count.js", %(let n = 0\nexport default function next() { return ++n }\n))

    assert_equal "<p>hello ts!, hello js-spec!, 1, 2</p>", html(<<~MDX)
      import { greet } from "../lib/greet.ts"
      import { greet as viaJs } from "../lib/greet.js"
      import next from "../lib/count.js"

      {greet("ts")}, {viaJs("js-spec")}, {next()}, {next()}
    MDX
  end

  def test_raw_and_root_relative_imports
    write("snippets/hello.txt", "Hi <there>\n")

    assert_equal "Hi &lt;there&gt;", html(<<~MDX)
      import text from "/snippets/hello.txt?raw"

      {text.trim()}
    MDX
  end

  def test_a_dynamic_tag_name_is_cut_back_to_a_valid_element_name
    ["p/data-injected=true", "p style=color:red;", " p "].each do |tag|
      assert_equal %(<p id="a">x</p>), html(%(export const Tag = #{JSON.generate(tag)}\n\n<Tag id="a">x</Tag>\n)), tag
    end
  end

  def test_a_dynamic_tag_name_that_cannot_be_an_element_raises
    ["!--", ""].each do |tag|
      error = assert_raises(Andromeda::JavaScriptError, tag) do
        html(%(export const Tag = #{JSON.generate(tag)}\n\n<Tag id="a">x</Tag>\n))
      end
      assert_match(/Invalid element name/, error.message)
    end
  end

  def test_valid_dynamic_tag_names_are_unchanged
    %w[h2 my-card svg:rect linearGradient].each do |tag|
      assert_equal %(<#{tag} id="a">x</#{tag}>), html(%(export const Tag = "#{tag}"\n\n<Tag id="a">x</Tag>\n)), tag
    end
  end

  def test_imports_outside_the_project_are_rejected_before_existence
    error = assert_raises(Andromeda::JavaScriptError) do
      html(%(import secret from "../../../../../../etc/hosts.json"\n\n{secret}\n))
    end

    assert_match(/cannot import .*resolves outside the project/, error.message)
  end

  def test_missing_and_unsupported_imports
    assert_match(/does not exist/, assert_raises(Andromeda::JavaScriptError) { html(%(import x from "./nope.json"\n\n{x}\n)) }.message)
    write("content/style.css", "a{}")
    assert_match(/not a kind of file/, assert_raises(Andromeda::JavaScriptError) { html(%(import s from "./style.css"\n\n{s}\n)) }.message)
    assert_match(/only \?raw/, assert_raises(Andromeda::JavaScriptError) { html(%(import u from "./style.css?url"\n\n{u}\n)) }.message)
  end

  def test_files_that_hold_secrets_cannot_be_imported
    write("config/master.key", "0123456789abcdef")
    write("content/.env", "SECRET=1")

    [%(import k from "/config/master.key?raw"), %(import e from "./.env?raw"), %(import e from "/content/.env?raw")].each do |statement|
      error = assert_raises(Andromeda::JavaScriptError) { html("#{statement}\n\n{k}\n") }

      assert_match(/private file/, error.message)
    end
  end

  def test_modules_run_in_strict_mode
    assert_raises(Andromeda::JavaScriptError) do
      html("export const x = (() => { undeclaredName = 1; return 1 })()\n\n{x}\n")
    end
  end

  def test_package_imports_are_components_only
    error = assert_raises(Andromeda::JavaScriptError) do
      html(%(import { format } from "date-fns"\n\n{format}\n))
    end

    assert_match(/"date-fns".*packages are not installed for Rails.*not format/, error.message)
  end

  # ---- Components ----

  def test_components_are_rendered_by_name_with_props_and_slots
    result = html(<<~MDX)
      import Card from "../components/Card.astro"
      import { Aside as Note, Tabs } from "@astrojs/starlight/components"

      <Card title="T" count={1 + 1} data={{ a: [1, undefined] }} icon={<b>i</b>} onClick={() => 1}>
        Body **text**

        <Fragment slot="header">Head</Fragment>
        <span slot="footer">Foot</span>
      </Card>

      <Note /> <Callout /> <Tabs.Item />
    MDX

    names = @components.calls.map { |call| call[:name] }
    assert_equal %w[Card Note Callout Tabs.Item], names
    card = @components.calls.first
    assert_equal({ "title" => "T", "count" => 2, "data" => { "a" => [1, nil] }, "icon" => "<b>i</b>" }, card[:props])
    assert_predicate card[:props]["icon"], :html_safe?
    assert_equal({ "header" => "Head", "footer" => "<span>Foot</span>" }, card[:slots])
    assert_equal "<p>Body <strong>text</strong></p>", card[:content].strip
    assert_includes result, "<c-card><header>Head</header>"
    assert_equal({ "Card" => "../components/Card.astro", "Note" => "@astrojs/starlight/components",
                   "Tabs" => "@astrojs/starlight/components" }, @components.imports.except("_Fragment", "_jsx", "_jsxs"))
  end

  def test_imported_images_reach_components_as_andromeda_images
    write("content/photo.png", "png")
    html(%(import photo from "./photo.png"\n\n<Figure image={photo} src={photo.src} />\n))

    props = @components.calls.first[:props]
    assert_kind_of Andromeda::Image, props["image"]
    assert_equal "./photo.png", props["image"].relative_path
    assert_equal props["image"].asset, props["src"]
  end

  # ---- Failures ----

  def test_a_thrown_error_names_the_file
    error = assert_raises(Andromeda::JavaScriptError) { html(%({(() => { throw new TypeError("boom") })()}\n)) }

    assert_match(%r{content/page\.mdx: TypeError: boom}, error.message)
  end

  def test_a_runaway_loop_times_out_and_the_runtime_recovers
    @runtime = short_timeout_runtime
    error = assert_raises(Andromeda::JavaScriptError) { html("{(() => { while (true) {} })()}\n") }

    assert_match(/ran for more than/, error.message)
    assert_equal "ok", html(%({"ok"}\n))
  ensure
    @runtime&.shutdown
  end
end

class ScriptDocumentMiniRacerTest < Minitest::Test
  include ScriptDocumentTests

  def setup
    skip "mini_racer is not installed" unless Andromeda::Script::MiniRacerRuntime.available?
    super
  end

  def runtime = @runtime ||= Andromeda::Script::MiniRacerRuntime.new
  def short_timeout_runtime = Andromeda::Script::MiniRacerRuntime.new(timeout: 300)
end

class ScriptDocumentNodeTest < Minitest::Test
  include ScriptDocumentTests

  def setup
    skip "Node #{Andromeda::Script::NodeRuntime::MINIMUM_MAJOR_VERSION}+ is not installed" unless Andromeda::Script::NodeRuntime.available?
    super
  end

  def teardown
    @runtime&.shutdown
    super
  end

  def runtime = @runtime ||= Andromeda::Script::NodeRuntime.new
  def short_timeout_runtime = Andromeda::Script::NodeRuntime.new(timeout: 1)

  # MDX runs in a vm context without `process`, so the environment Node is
  # started with is checked directly.
  def test_only_allowlisted_environment_variables_reach_node
    previous = ENV.to_h.slice("ANDROMEDA_TEST_SECRET")
    ENV["ANDROMEDA_TEST_SECRET"] = "s3cret"

    environment = Andromeda::Script::NodeRuntime.new.send(:environment)
    refute environment.key?("ANDROMEDA_TEST_SECRET")
    assert_equal ENV["PATH"], environment["PATH"]
    assert_empty environment.keys - Andromeda::Script::NodeRuntime::ENV_NAMES
    assert_equal "ok", html("{\"ok\"}\n"), "Node starts with the restricted environment"
  ensure
    ENV.delete("ANDROMEDA_TEST_SECRET")
    previous.each { |name, value| ENV[name] = value }
  end

  def test_a_render_that_was_interrupted_does_not_leak_its_answer_into_the_next
    html("{1}\n")
    first_thread = @runtime.instance_variable_get(:@wait_thread)
    @runtime.define_singleton_method(:read_line) { raise RuntimeError, "interrupted" }

    assert_raises(RuntimeError) { html("{\"old\"}\n") }
    assert_nil @runtime.instance_variable_get(:@wait_thread)

    @runtime.singleton_class.send(:remove_method, :read_line)
    assert_equal "new", html("{\"new\"}\n")
    refute_equal first_thread.pid, @runtime.instance_variable_get(:@wait_thread).pid
  end

  def test_a_forked_child_closes_the_pipes_it_inherited
    html("{1}\n")
    parent_pid = @runtime.instance_variable_get(:@pid)
    parent_thread = @runtime.instance_variable_get(:@wait_thread)
    pipes = %i[@stdin @stdout @stderr].map { |name| @runtime.instance_variable_get(name) }

    @runtime.instance_variable_set(:@pid, parent_pid + 1)
    assert_equal "2", html("{2}\n")

    assert(pipes.all?(&:closed?), "the inherited pipes should have been closed")
  ensure
    @runtime&.shutdown
    begin
      Process.kill("KILL", parent_thread.pid) if parent_thread&.alive?
    rescue Errno::ESRCH
      nil
    end
  end
end
