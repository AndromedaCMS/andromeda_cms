# frozen_string_literal: true

require "date"
require "json"

module Andromeda
  module Script
    # Renders one MDX file by running it: compile (Andromeda::Compiler),
    # resolve its imports (ModuleGraph), fill in what the compiler marked
    # (heading slugs, highlighted code, image URLs), run it in a JavaScript
    # runtime, then render the components it produced as partials.
    #
    # Returns the same Renderer::Result as the Ruby renderer, so the two
    # paths are interchangeable for Pipeline.
    class Document
      # @param source [String] the MDX body, frontmatter removed.
      # @param path [String] the file's path.
      # @param frontmatter [Hash] the file's frontmatter as written (not
      #   schema-coerced): what `frontmatter` is in Astro's MDX.
      # @param content_root [String, nil] the collection's directory.
      # @param image_resolver [#call] `(url, node) -> url` for Markdown
      #   images, as given to Renderer.
      # @param components [#call] `(imports) -> Andromeda::Components`,
      #   given the file's `{local name => specifier}` imports.
      def initialize(source:, path:, frontmatter:, image_resolver:, components:, content_root: nil)
        @source = source
        @path = path
        @frontmatter = self.class.transportable(frontmatter || {})
        @content_root = content_root
        @image_resolver = image_resolver
        @components_factory = components
      end

      # @param runtime [MiniRacerRuntime, NodeRuntime]
      # @return [Andromeda::Renderer::Result]
      # @raise [Andromeda::SyntaxError, Andromeda::JavaScriptError,
      #   Andromeda::Error] for content that cannot be compiled, run or
      #   rendered.
      def render(runtime)
        compiled = Andromeda::Compiler.compile_mdx(@source, frontmatter: @frontmatter, path: @path)
        graph = ModuleGraph.new(path: @path, content_root: @content_root)
        entry = graph.add_entry(compiled)
        headings = headings_for(compiled.headings)

        input = {
          entry: entry,
          modules: graph.modules,
          frontmatter: @frontmatter,
          components: compiled.components,
          headings: headings.map { |heading| heading[:slug] },
          code: compiled.code_blocks.map { |block| Renderer::CodeHighlighter.render(block[:value], block[:lang]) },
          images: compiled.images.map { |image| resolve_image(image) }
        }
        result = JSON.parse(runtime.render(JSON.generate(input)), symbolize_names: false)
        raise JavaScriptError.new(result["error"], path: @path) unless result["ok"]

        @graph_images = graph.images
        @components = @components_factory.call(component_imports(compiled))
        html = render_segments(result["segments"])
        Renderer::Result.new(html: html, headings: headings.map { |heading| heading.slice(:depth, :slug, :text) })
      end

      # Frontmatter as JSON for runtime.js: dates become `{"$$date": iso}`,
      # which runtime.js turns back into `Date`s as Astro's YAML gives them,
      # and numbers JSON cannot hold become null.
      def self.transportable(value)
        case value
        when Hash then value.to_h { |key, item| [key.to_s, transportable(item)] }
        when Array then value.map { |item| transportable(item) }
        when Time, DateTime then { "$$date" => value.to_time.utc.iso8601(3) }
        when Date then { "$$date" => "#{value.iso8601}T00:00:00.000Z" }
        when Float then value.finite? ? value : nil
        when Symbol then value.to_s
        when String, Integer, true, false, nil then value
        else value.to_s
        end
      end

      private

      # Astro keeps a heading's own id and slugs the rest in order; only
      # the slugged ones count toward github-slugger's duplicate suffixes.
      def headings_for(collected)
        slugger = Andromeda::Slugger.new
        collected.map do |heading|
          slug = heading[:id] || slugger.slug(heading[:text])
          { depth: heading[:depth], slug: slug, text: heading[:text] }
        end
      end

      def resolve_image(image)
        node = { position: { start: { line: image[:line], column: image[:column] } } }
        @image_resolver.call(image[:url], node)
      end

      # `{local name => specifier}`, the shape Components reads imports in.
      def component_imports(compiled)
        compiled.bindings.to_h { |binding| [binding[:local], binding[:source]] }
      end

      def render_segments(segments)
        segments.map { |segment| segment.is_a?(String) ? segment : render_component(segment) }.join
      end

      def render_component(call)
        slots = call["slots"].to_h { |name, segments| [name, render_segments(segments)] }
        props = call["props"].to_h { |key, value| [key, rubyish(value)] }
        @components.render_call(call["component"], props, render_segments(call["children"]), slots)
      end

      # Props as partials receive them: rendered JSX as HTML, imported images
      # as Andromeda::Image.
      def rubyish(value)
        case value
        when Array then value.map { |item| rubyish(item) }
        when Hash
          return render_segments(value["$$html"]).html_safe if value.key?("$$html")
          return @graph_images.fetch(value["$$andromeda_image"]) if value.key?("$$andromeda_image")

          value.transform_values { |item| rubyish(item) }
        else value
        end
      end
    end
  end
end
