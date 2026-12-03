# frozen_string_literal: true

require "test_helper"

# The compiled code itself is exercised by running it (see the JS runtime
# tests); these tests pin down what the host relies on before running
# anything: which specifiers to resolve, which names come back, and that
# no `import`/`export` statement survives into the function body.
class CompilerTest < Minitest::Test
  def compile_mdx(source, **options) = Andromeda::Compiler.compile_mdx(source, **options)
  def compile_module(source, path) = Andromeda::Compiler.compile_module(source, path: path)

  def refute_module_syntax(code)
    refute_match(/^\s*(import|export)\b/, code)
  end

  def test_mdx_compiles_to_a_function_body_returning_its_exports
    result = compile_mdx(<<~MDX)
      import Card from "../components/Card.astro"
      import data, { a as b } from "./data.json"
      export const title = "Hi"

      # {title}

      <Card n={1 + 2}>{b}</Card>
    MDX

    assert_equal ["andromeda/jsx-runtime", "../components/Card.astro", "./data.json"], result.imports
    assert_equal %w[title default], result.exports
    assert_includes result.code, %(const { default: Card } = __import("../components/Card.astro");)
    assert_includes result.code, %(const { default: data, "a": b } = __import("./data.json");)
    assert_match(/^return \{ "title": title, "default": \w+ \};$/, result.code)
    refute_module_syntax(result.code)
  end

  def test_mdx_reads_frontmatter_as_a_free_variable
    result = compile_mdx("# {frontmatter.title}\n")

    assert_includes result.code, "frontmatter.title"
    assert_equal ["default"], result.exports
  end

  def test_mdx_keeps_html_attribute_names
    # Astro passes elementAttributeNameCase: "html"; the output is HTML, so
    # `class` must not become React's `className`.
    result = compile_mdx(%(<div class="note">x</div>\n))

    assert_includes result.code, "class:"
    refute_includes result.code, "className"
  end

  def test_mdx_strings_that_look_like_imports_are_left_alone
    result = compile_mdx(%(export const s = "import x from 'y'"\n\n{s}\n))

    assert_equal ["andromeda/jsx-runtime"], result.imports
    assert_includes result.code, %(const s = "import x from 'y'")
  end

  def test_mdx_syntax_error_carries_line_column_and_path
    error = assert_raises(Andromeda::SyntaxError) do
      compile_mdx("a\n\n{1 +}\n", path: "app/content/x.mdx")
    end

    assert_equal "app/content/x.mdx", error.path
    assert_equal 3, error.line
    assert_operator error.column, :>, 0
  end

  def test_mdx_rejects_nesting_past_the_depth_limit
    assert_raises(Andromeda::SyntaxError) { compile_mdx("#{'>' * 300} deep\n") }
  end

  def test_headings_are_collected_with_astros_text_and_marked
    result = compile_mdx(<<~MDX, frontmatter: { "title" => "From FM", "n" => 1 })
      # Hi *there* {frontmatter.title}

      ## {count} and {frontmatter.n}

      Note[^1].

      [^1]: Text.
    MDX

    assert_equal [
      # `frontmatter.title` resolves; `frontmatter.n` is not a string, so its
      # source stays, as does any other expression's (`count`).
      { depth: 1, text: "Hi there From FM", id: nil },
      { depth: 2, text: "count and frontmatter.n", id: nil },
      # The footnotes label keeps its own id instead of a slug.
      { depth: 2, text: "Footnotes", id: "footnote-label" }
    ], result.headings
    assert_includes result.code, %("data-andromeda-heading": "0")
    assert_includes result.code, %("data-andromeda-heading": "1")
    refute_includes result.code, %("data-andromeda-heading": "2")
  end

  def test_heading_frontmatter_paths_follow_astros_pattern
    frontmatter = { "a" => { "b" => "x" }, "list" => %w[zero one], "s p" => "q", "タイトル" => "題" }
    {
      "frontmatter.a.b" => "x",
      "frontmatter.list[1]" => "one",
      %(frontmatter["s p"]) => "q",
      "frontmatter['a'].b" => "x",
      # Like Astro's regex, characters that start no key are skipped.
      "frontmatter.a?.b" => "x",
      %(frontmatter["タイトル"]) => "題",
      # `\w` is ASCII in JavaScript, so this one stays unresolved.
      "frontmatter.タイトル" => "frontmatter.タイトル",
      "frontmatter.missing" => "frontmatter.missing",
      "frontmatter.a" => "frontmatter.a"
    }.each do |expression, text|
      result = compile_mdx("# {#{expression}}\n", frontmatter: frontmatter)

      assert_equal text, result.headings.first[:text], expression
    end
  end

  def test_code_blocks_are_collected_without_the_trailing_newline
    result = compile_mdx("```ruby\nputs 1\n```\n\n```\nplain\n```\n\n$$\nx^2\n$$\n")

    # Math blocks are left alone, as in Astro's default excludeLangs.
    assert_equal [{ lang: "ruby", value: "puts 1" }, { lang: nil, value: "plain" }], result.code_blocks
    assert_includes result.code, %("data-andromeda-code": "1")
    refute_includes result.code, %("data-andromeda-code": "2")
  end

  def test_markdown_images_are_collected_decoded_with_their_position
    result = compile_mdx(<<~MDX)
      Text ![a](<./my image.png>) and ![b][ref].

      <img src="./jsx.png" />

      [ref]: ./%E7%94%BB%E5%83%8F.png
    MDX

    assert_equal [
      { url: "./my image.png", line: 1, column: 6 },
      { url: "./画像.png", line: 1, column: 33 }
    ], result.images
    assert_includes result.code, %("data-andromeda-image": "1")
    assert_includes result.code, %(src: "./jsx.png"), "JSX <img> is not a Markdown image"
  end

  def test_image_urls_are_decoded_like_decode_uri
    {
      "./a%23b.png" => "./a%23b.png", # reserved characters stay escaped
      "./100%.png" => "./100%.png",   # malformed escape: left as is
      "./%FF.png" => "./%FF.png"      # not UTF-8: left as is
    }.each do |url, expected|
      assert_equal expected, compile_mdx("![x](#{url})\n").images.first[:url], url
    end
  end

  def test_typescript_module_has_its_types_removed
    result = compile_module(<<~TS, "lib/format.ts")
      import type { Options } from "./types"
      export const twice = (n: number, _o?: Options): number => n * 2
    TS

    assert_empty result.imports, "type-only imports disappear with the types"
    assert_equal ["twice"], result.exports
    assert_includes result.code, "const twice = (n, _o) => n * 2"
  end

  def test_javascript_module_is_not_transformed
    result = compile_module("export const x = 1 /* : number */\n", "lib/x.js")

    assert_includes result.code, "const x = 1 /* : number */"
  end

  def test_module_export_forms
    result = compile_module(<<~JS, "lib/all.js")
      export * from "./star.js"
      export * as ns from "./ns.js"
      export { a as renamed } from "./from.js"
      export default class {}
      export function f() {}
      export const { p, q: [r] } = { p: 1, q: [2] }
      let z = 1
      export { z as "z z" }
    JS

    assert_equal ["./star.js", "./ns.js", "./from.js"], result.imports
    assert_equal ["ns", "renamed", "default", "f", "p", "r", "z z"], result.exports
    assert_includes result.code, %(...(({ default: _, ...rest }) => rest)(__andromeda_reexport1))
    assert_includes result.code, %("renamed": __andromeda_reexport3["a"])
    assert_includes result.code, "const __andromeda_default = (class {});"
    refute_module_syntax(result.code)
  end

  def test_side_effect_and_namespace_imports
    result = compile_module(%(import "./setup.js"\nimport d, * as all from "./m.js"\n), "lib/a.js")

    assert_equal ["./setup.js", "./m.js"], result.imports
    assert_includes result.code, %(__import("./setup.js");)
    assert_includes result.code, %(const all = __import("./m.js"); const { default: d } = all;)
  end

  def test_imports_are_hoisted_above_the_code_that_uses_them
    # ES imports are bound before the module body runs, wherever they sit.
    result = compile_module(%(export const y = x + 1\nimport { x } from "./m.js"\nexport { z } from "./z.js"\n), "lib/a.js")

    assert_operator result.code.index(%(= __import("./m.js"))), :<, result.code.index("const y = x + 1")
    assert_operator result.code.index(%(= __import("./z.js"))), :<, result.code.index("const y = x + 1")
  end

  def test_deeply_nested_expression_raises_parser_error_on_a_small_stack
    # Puma serves development requests on threads with a small stack.
    deep = "#{'(' * 20_000}1#{')' * 20_000}"
    error = Thread.new do
      compile_mdx("{#{deep}}\n", path: "x.mdx")
    rescue Andromeda::Error => e
      e
    end.value

    assert_kind_of Andromeda::ParserError, error
    assert_match(/\Ax\.mdx: .*nested too deeply/, error.message)
  end

  def test_repeated_specifier_is_listed_once
    result = compile_module(%(import a from "./m.js"\nimport { b } from "./m.js"\n), "lib/a.js")

    assert_equal ["./m.js"], result.imports
  end

  def test_module_syntax_error_carries_line_and_path
    error = assert_raises(Andromeda::SyntaxError) do
      compile_module("const ok = 1\nlet x: number = ;\n", "lib/bad.ts")
    end

    assert_equal "lib/bad.ts", error.path
    assert_equal 2, error.line
  end

  def test_compiled_code_is_strict
    assert compile_module("export const a = 1", "a.js").code.start_with?(%("use strict";))
    assert compile_mdx("# hi\n", path: "a.mdx").code.start_with?(%("use strict";))
  end

  def test_the_marker_attribute_prefix_is_reserved_for_andromeda
    error = assert_raises(Andromeda::SyntaxError) do
      compile_mdx(%(<div data-andromeda-code="0">author text</div>\n), path: "page.mdx")
    end

    assert_match(/reserved/, error.message)
  end
end
