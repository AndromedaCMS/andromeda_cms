# frozen_string_literal: true

require "json"

module Andromeda
  # Ruby wrapper around the native MDX-to-JavaScript compiler
  # (`Compiler.native_compile_mdx`/`native_compile_module`, defined in
  # ext/andromeda_cms/src/lib.rs).
  #
  # Astro compiles a whole MDX file into one ES module and runs it; this is
  # the same compilation (Sätteri's `satteri-mdxjs`), for the JS runtimes in
  # front of it. Each module comes back rewritten for a host-side registry:
  # its body reads imports from `__import(specifier)` and ends by returning
  # its exports, so it runs as `AsyncFunction("__import", code)` with the
  # specifiers in `imports` resolved beforehand.
  module Compiler
    # @!attribute code [String] the module body (see above).
    # @!attribute imports [Array<String>] specifiers, in source order, once each.
    # @!attribute exports [Array<String>] exported names, `"default"` included.
    #
    # Compiled MDX also carries what the hast pass marked for the host to
    # fill in before the module runs (ext/andromeda_cms/src/hast_pass.rs);
    # each list's index is the value of its element's marker attribute:
    #
    # @!attribute headings [Array<Hash>, nil] `{depth:, text:, id:}`; `id` is
    #   set only when the heading has its own (the footnotes label), and
    #   only headings without one are marked (`data-andromeda-heading`).
    # @!attribute code_blocks [Array<Hash>, nil] `{lang:, value:}`
    #   (`data-andromeda-code`, on the `<pre>`).
    # @!attribute images [Array<Hash>, nil] `{url:, line:, column:}` of
    #   Markdown images (`data-andromeda-image`).
    # @!attribute components [Array<String>, nil] component tag names the
    #   document uses (capitalized or dotted), imported or not.
    #
    # @!attribute bindings [Array<Hash>] `{local:, imported:, source:}` per
    #   import binding; `imported` is `"default"` or `"*"` for a default or
    #   namespace import.
    Module = Struct.new(:code, :imports, :exports, :bindings, :headings, :code_blocks, :images, :components,
                        keyword_init: true)

    module_function

    # Compiles an MDX body (frontmatter already removed). The code reads
    # `frontmatter` as a free variable and imports its JSX runtime as
    # `andromeda/jsx-runtime`.
    #
    # @param source [String] MDX source text.
    # @param frontmatter [Hash] the file's frontmatter; heading text uses its
    #   string values for `{frontmatter.x}`, as Astro's heading ids do.
    # @param path [String, nil] file path to attribute errors to; never read.
    # @return [Module]
    # @raise [Andromeda::SyntaxError] if `source` cannot be compiled.
    # @raise [Andromeda::ParserError] if the native compiler panics.
    def compile_mdx(source, frontmatter: {}, path: nil)
      build(path) { native_compile_mdx(source, JSON.generate(frontmatter)) }
    end

    # Compiles an imported JavaScript or TypeScript module. TypeScript
    # (`.ts`, `.mts`, `.cts`) has its types removed first; as in Astro, MDX
    # itself stays JavaScript.
    #
    # @param source [String] the module's source text.
    # @param path [String] the module's path; its extension picks the language.
    # @return [Module]
    # @raise [Andromeda::SyntaxError] if `source` cannot be compiled.
    # @raise [Andromeda::ParserError] if the native compiler panics.
    def compile_module(source, path:)
      build(path) { native_compile_module(source, path.to_s) }
    end

    def build(path)
      Module.new(**JSON.parse(yield, symbolize_names: true))
    rescue Andromeda::SyntaxError => e
      raise path ? e.at(path.to_s) : e
    rescue Andromeda::ParserError => e
      raise path ? e.class.new("#{path}: #{e.message}") : e
    rescue SystemStackError
      # As in Parser.parse: JavaScript nested deeply enough (thousands of
      # parentheses in one expression) exhausts the stack of a Puma thread.
      message = "content is nested too deeply to compile"
      raise Andromeda::ParserError, path ? "#{path}: #{message}" : message
    end
    private_class_method :build
  end
end
