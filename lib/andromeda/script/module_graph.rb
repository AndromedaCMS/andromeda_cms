# frozen_string_literal: true

require "json"

module Andromeda
  module Script
    # Resolves every import of a compiled MDX file, transitively, into the
    # module registry runtime.js reads (`modules`). Each imported file is
    # read and checked here, before anything runs, so a bad import fails
    # with the importing file's path.
    #
    # What a specifier resolves to, as in Astro unless noted:
    #
    # - `.astro` (and `.jsx`, `.tsx`, `.vue`, `.svelte`, `.md`, `.mdx`): a
    #   component. Astro renders it; here it becomes a Rails partial picked
    #   by the name it is imported under, exactly as the Ruby renderer does.
    # - `.json`: the parsed document, its top-level keys also named exports.
    # - `.js`, `.mjs`, `.ts`, `.mts`: a module, run (TypeScript types are
    #   removed first). A missing `.js` falls back to `.ts`, and a specifier
    #   without an extension tries the module extensions and `index.*`, as
    #   Vite resolves them.
    # - an image: published like an image attribute; the module's default
    #   export is `{src, format}` (Astro's ImageMetadata, without the
    #   dimensions), and passed to a component it arrives as an
    #   Andromeda::Image.
    # - `?raw` after any file: its text, as a string default export (Vite).
    #   Other queries are not supported.
    # - a specifier starting with `/` is relative to the project root, as
    #   Vite resolves it.
    # - a bare specifier (no `./`, `../` or `/`): a partial path under
    #   `config.components_path` (what `andromeda:import_astro` writes), or a
    #   package whose capitalized imports are components (Starlight's
    #   `Card`), resolved by name as the Ruby renderer does. Packages are
    #   not installed for Rails, so anything else from one is an error.
    #
    # Files must stay inside the project (or the collection's directory),
    # and never be a private file (`config/`, dotfiles, `*.key`; see
    # Andromeda::Assets.refusal), checked before their existence so a
    # crafted path never learns whether something outside exists.
    class ModuleGraph
      COMPONENT_EXTENSIONS = %w[.astro .jsx .tsx .vue .svelte .md .mdx].freeze
      MODULE_EXTENSIONS = %w[.js .mjs .ts .mts].freeze
      IMAGE_EXTENSIONS = %w[.png .jpg .jpeg .gif .webp .avif .svg].freeze
      JSX_RUNTIME = "andromeda/jsx-runtime"
      ENTRY = "entry"

      # @return [Hash{String => Hash}] runtime.js's `modules`.
      attr_reader :modules

      # @return [Array<Andromeda::Image>] images imported by the files, by
      #   the index their module's `$$andromeda_image` refers to.
      attr_reader :images

      # @param path [String] the MDX file's path.
      # @param content_root [String] the collection's directory, which
      #   decides where an imported image is published.
      def initialize(path:, content_root:)
        @path = File.expand_path(path)
        @content_root = File.expand_path(content_root || File.dirname(@path))
        @modules = {}
        @images = []
      end

      # Adds the compiled MDX file and everything it imports.
      #
      # @param compiled [Andromeda::Compiler::Module]
      # @return [String] the entry's module id.
      def add_entry(compiled)
        add_code(ENTRY, compiled, from: @path)
        ENTRY
      end

      private

      def add_code(id, compiled, from:)
        record = { kind: "code", code: compiled.code, imports: {} }
        @modules[id] = record
        compiled.imports.each do |specifier|
          bindings = compiled.bindings.select { |binding| binding[:source] == specifier }
          record[:imports][specifier] = resolve(specifier, from: from, bindings: bindings)
        end
      end

      # @return [String] the id of the module `specifier` names.
      def resolve(specifier, from:, bindings:)
        return JSX_RUNTIME if specifier == JSX_RUNTIME
        return resolve_bare(specifier, from: from, bindings: bindings) unless specifier.start_with?("./", "../", "/")

        path, query = specifier.split("?", 2)
        file = path.start_with?("/") ? File.join(Andromeda.config.project_root, path) : File.expand_path(path, File.dirname(from))
        return raw(file, specifier, from) if query == "raw"
        fail_import(specifier, from, "has a query (?#{query}); only ?raw is supported") if query

        extension = File.extname(file).downcase
        return component(specifier, bindings) if COMPONENT_EXTENSIONS.include?(extension)

        check_inside!(file, specifier, from)
        file = find_module(file) || file unless IMAGE_EXTENSIONS.include?(extension) || extension == ".json"
        fail_import(specifier, from, "does not exist") unless File.file?(file)
        return file if @modules.key?(file)

        case File.extname(file).downcase
        when ".json" then @modules[file] = { kind: "json", value: read_json(file, specifier, from) }
        when *IMAGE_EXTENSIONS then @modules[file] = { kind: "image", value: image(file, specifier) }
        when *MODULE_EXTENSIONS
          compiled = Andromeda::Compiler.compile_module(File.read(file), path: file)
          add_code(file, compiled, from: file)
        else
          fail_import(specifier, from, "is not a kind of file MDX can import " \
                                       "(components, JSON, JavaScript, TypeScript or images)")
        end
        file
      end

      def raw(file, specifier, from)
        check_inside!(file, specifier, from)
        fail_import(specifier, from, "does not exist") unless File.file?(file)
        id = "#{file}?raw"
        @modules[id] ||= { kind: "json", value: File.read(file) }
        id
      end

      def resolve_bare(specifier, from:, bindings:)
        return component(specifier, bindings) if partial_path?(specifier)

        values = bindings.reject { |binding| component_binding?(binding) }
        return component(specifier, bindings) if values.empty? && !bindings.empty?

        names = values.map { |binding| binding[:local] }.join(", ")
        fail_import(specifier, from,
                    "is a package import, and packages are not installed for Rails: only components " \
                    "(capitalized names, rendered through partials) can come from one, not #{names.empty? ? 'a side effect' : names}")
      end

      # Imports named with a capital, or a namespace (`Tabs.Item` reads it).
      def component_binding?(binding)
        binding[:imported] == "*" || binding[:local].match?(/\A[A-Z]/)
      end

      def partial_path?(specifier)
        base = Andromeda.config.components_path.sub(%r{\Aapp/views/}, "")
        specifier.start_with?("#{base}/")
      end

      # One record per specifier: export name -> the name the component is
      # resolved by, which is the local name it was imported under (what
      # the Ruby renderer, reading the tag, would see).
      def component(specifier, bindings)
        id = "component:#{specifier}"
        names = (@modules.dig(id, :names) || {}).dup
        bindings.each { |binding| names[binding[:imported]] ||= binding[:local] unless binding[:imported] == "*" }
        @modules[id] = { kind: "component", names: names }
        id
      end

      def check_inside!(file, specifier, from)
        reason = Andromeda::Assets.refusal(file, content_root: @content_root)
        fail_import(specifier, from, reason) if reason
      end

      # `./util.js` written for a `util.ts`, or `./util` for either.
      def find_module(file)
        return file if File.file?(file)

        extension = File.extname(file).downcase
        candidates =
          case extension
          when ".js" then [file.delete_suffix(File.extname(file)) + ".ts"]
          when ".mjs" then [file.delete_suffix(File.extname(file)) + ".mts"]
          when "" then MODULE_EXTENSIONS.map { |ext| file + ext } + MODULE_EXTENSIONS.map { |ext| File.join(file, "index#{ext}") }
          else []
          end
        candidates.find { |candidate| File.file?(candidate) }
      end

      def read_json(file, specifier, from)
        JSON.parse(File.read(file))
      rescue JSON::ParserError
        fail_import(specifier, from, "is not valid JSON")
      end

      def image(file, specifier)
        logical = Andromeda::Assets.publish(file, content_root: @content_root)
        image = Andromeda::Image.new(path: file, relative_path: specifier, asset: Andromeda::Assets.marker_for(logical))
        @images << image
        { "$$andromeda_image" => @images.size - 1, src: image.asset, format: File.extname(file).delete_prefix(".").downcase }
      end

      def fail_import(specifier, from, reason)
        raise JavaScriptError.new("cannot import #{specifier.inspect}: it #{reason}", path: display_path(from))
      end

      def display_path(file)
        root = Andromeda.config.project_root
        file.start_with?("#{root}#{File::SEPARATOR}") ? file.delete_prefix("#{root}#{File::SEPARATOR}") : file
      end
    end
  end
end
