# frozen_string_literal: true

require "cgi"
require_relative "slugger"
require_relative "renderer/errors"
require_relative "renderer/code_highlighter"
require_relative "renderer/literal_expression"

module Andromeda
  # Turns an mdast tree (as produced by `Andromeda::Parser.parse`) into HTML,
  # matching Astro's default rendering choices closely enough to display
  # copied-over content correctly -- displaying it correctly is the goal,
  # not a byte-exact match.
  #
  # One instance is stateless across calls to `#render` (each call resets
  # its own heading/footnote/definition bookkeeping), so a single Renderer
  # can be reused for many documents; what varies per host app is the
  # `components:`/`link_resolver:`/`image_resolver:` collaborators, not
  # per-document state.
  class Renderer
    # `render` returns one of these: `html` is the full rendered document,
    # `headings` is `[{depth:, slug:, text:}, ...]` in document order --
    # the same shape Astro's `render()` result carries, for a
    # future `toc` helper to walk without re-parsing the tree.
    Result = Struct.new(:html, :headings, keyword_init: true)

    # @param components [#render, nil] receives `(tag_name, attributes,
    #   children_html, node)` for every MDX component tag (capitalized, or
    #   containing a `.`) and must return an HTML string. `nil` (the
    #   default) means MDX component tags raise `MissingComponentError`
    #   instead -- the real Rails-partial-backed collaborator is wired in
    #   elsewhere; tests here use a stub that records calls.
    # @param link_resolver [#call, nil] `(url, node) -> url`, applied to
    #   every `link`/`linkReference` URL. Identity by default; relative-link
    #   and Propshaft resolution are plugged in here elsewhere.
    # @param image_resolver [#call, nil] `(url, node) -> url`, same shape,
    #   applied to every `image`/`imageReference` URL.
    def initialize(components: nil, link_resolver: nil, image_resolver: nil)
      @components = components
      @link_resolver = link_resolver || ->(url, _node) { url }
      @image_resolver = image_resolver || ->(url, _node) { url }
    end

    # @param tree [Hash] an mdast root node (symbol keys, as
    #   `Andromeda::Parser.parse` returns).
    # @return [Result]
    def render(tree)
      # Per-render state. A fresh Slugger means heading ids restart at
      # `-1`/`-2` for every document, matching Astro's "one Slugger per
      # file" behaviour rather than accumulating across renders.
      @slugger = Slugger.new
      @headings = []
      @definitions = {}
      @footnote_definitions = {}
      @footnote_order = []
      @footnote_ref_counts = Hash.new(0)

      # `definition`/`footnoteDefinition` nodes can appear anywhere in the
      # tree (often after the text that references them), so references
      # need every definition collected before the single rendering pass
      # below reaches them.
      collect_definitions_and_footnotes(tree)

      html = render_node(tree)
      html += render_footnotes_section if @footnote_order.any?

      Result.new(html: html, headings: @headings)
    end

    # @param text [String, nil]
    # @return [String] `text` with `&`, `<`, `>`, `"`, `'` entity-escaped.
    #   Shared by text content and attribute values -- escaping quotes in
    #   plain text is harmless, and using one helper everywhere means a raw
    #   node's `:value` is never accidentally escaped twice.
    def self.escape_html(text)
      CGI.escapeHTML(text.to_s)
    end

    class << self
      alias_method :escape_attr, :escape_html
    end

    # Characters a Markdown link's URL keeps as written; everything else is
    # percent-encoded as UTF-8, except an existing `%XX` escape. This is
    # micromark's `normalizeUri`, which Astro applies to link URLs, so
    # `[x](#diseño)` links to `#dise%C3%B1o`, the form browsers send.
    # `\#` is escaped: in a regexp literal `#$&` interpolates the last match.
    URI_SAFE = /[!\#$&-;=?-Z_a-z~]/

    # @param url [String]
    # @return [String] `url` normalized as Astro writes a link's href.
    def self.normalize_uri(url)
      url = url.to_s
      return url if url.match?(/\A[!\#$&-;=?-Z_a-z~]*\z/) && !url.include?("%")

      out = +""
      index = 0
      while index < url.length
        char = url[index]
        if char == "%" && url[index + 1, 2]&.match?(/\A[0-9A-Za-z]{2}\z/)
          out << url[index, 3]
          index += 3
          next
        end
        out << (char.match?(URI_SAFE) ? char : char.b.each_byte.map { |byte| format("%%%02X", byte) }.join)
        index += 1
      end
      out
    end

    private

    def collect_definitions_and_footnotes(node)
      case node[:type]
      when "definition"
        @definitions[node[:identifier].to_s.downcase] = node
      when "footnoteDefinition"
        @footnote_definitions[node[:identifier].to_s.downcase] = node
      end

      (node[:children] || []).each { |child| collect_definitions_and_footnotes(child) }
    end

    def render_children(node)
      (node[:children] || []).map { |child| render_node(child) }.join
    end

    def render_node(node)
      case node[:type]
      when "root" then render_children(node)
      when "paragraph" then "<p>#{render_children(node)}</p>\n"
      when "heading" then render_heading(node)
      when "thematicBreak" then "<hr />\n"
      when "blockquote" then "<blockquote>\n#{render_children(node)}</blockquote>\n"
      when "list" then render_list(node)
      # Reachable only if a `listItem` is ever walked outside `render_list`
      # (e.g. a future caller rendering a subtree directly); `spread: true`
      # is the safe default since it never drops a `<p>` that should stay.
      when "listItem" then render_list_item(node, spread: true)
      when "code" then CodeHighlighter.render(node[:value].to_s, node[:lang])
      when "inlineCode" then "<code>#{Renderer.escape_html(node[:value])}</code>"
      # No sanitization: raw HTML is passed through unchanged, matching
      # Astro -- content is trusted,
      # developer-authored input, not user-submitted.
      when "html" then node[:value].to_s
      when "yaml", "toml" then raise UnexpectedFrontmatterNodeError, node[:type]
      when "text" then Renderer.escape_html(node[:value])
      when "emphasis" then "<em>#{render_children(node)}</em>"
      when "strong" then "<strong>#{render_children(node)}</strong>"
      when "delete" then "<del>#{render_children(node)}</del>"
      when "break" then "<br />\n"
      when "link" then render_link(node)
      when "image" then render_image(node)
      when "definition" then "" # not visible output; only a reference target
      when "linkReference" then render_link_reference(node)
      when "imageReference" then render_image_reference(node)
      when "footnoteReference" then render_footnote_reference(node)
      when "footnoteDefinition" then "" # rendered once, at the end -- see render_footnotes_section
      when "table" then render_table(node)
      # Only reached if walked outside render_table (which renders rows/
      # cells directly to apply column alignment); dispatch here still
      # produces sane output rather than raising.
      when "tableRow", "tableCell" then render_children(node)
      when "math" then %(<div class="math math-display">#{Renderer.escape_html(node[:value])}</div>)
      when "inlineMath" then %(<span class="math math-inline">#{Renderer.escape_html(node[:value])}</span>)
      when "mdxJsxFlowElement", "mdxJsxTextElement" then render_jsx_element(node)
      when "mdxFlowExpression", "mdxTextExpression" then render_expression(node)
      when "mdxjsEsm" then "" # import/export bindings consumed elsewhere; nothing to render here
      else
        raise UnsupportedNodeError, node[:type]
      end
    end

    def render_heading(node)
      text = heading_text(node)
      slug = @slugger.slug(text)
      @headings << { depth: node[:depth], slug: slug, text: text }
      depth = node[:depth]
      "<h#{depth} id=\"#{Renderer.escape_attr(slug)}\">#{render_children(node)}</h#{depth}>\n"
    end

    # The heading's text as Astro slugs it (the rendered element's text
    # content): `text` and `inlineCode` nodes contribute their value, MDX
    # expressions their evaluated value; other leaf nodes (`html`, `break`,
    # ...) contribute nothing even though they carry a `:value`, and other
    # parent nodes (`emphasis`, `strong`, ...) contribute their descendant
    # text by recursing into `:children`.
    def heading_text(node)
      return node[:value].to_s if %w[text inlineCode].include?(node[:type])

      if EXPRESSION_TYPES.include?(node[:type])
        value = expression_value(node)
        return value == UNEVALUATED ? "" : stringify_expression_value(value)
      end

      (node[:children] || []).map { |child| heading_text(child) }.join
    end

    def render_list(node)
      tag = node[:ordered] ? "ol" : "ul"
      start_attr = node[:ordered] && node[:start] && node[:start] != 1 ? %( start="#{node[:start]}") : ""
      loose = list_loose?(node)
      items = (node[:children] || []).map { |item| render_list_item(item, spread: loose) }.join
      "<#{tag}#{start_attr}>\n#{items}</#{tag}>\n"
    end

    # A list is loose (every item's paragraphs keep their `<p>`) when it is
    # spread itself or any one of its items is: one item with a blank line
    # inside loosens them all. This is mdast-util-to-hast's `listLoose`,
    # which Astro uses; an item without a `spread` flag counts as spread
    # when it has more than one child.
    def list_loose?(node)
      return true if node[:spread]

      (node[:children] || []).any? do |item|
        item[:spread].nil? ? (item[:children] || []).size > 1 : item[:spread]
      end
    end

    def render_list_item(node, spread:)
      checked = node[:checked]
      class_attr = checked.nil? ? "" : ' class="task-list-item"'
      checkbox =
        if checked.nil?
          ""
        else
          %(<input type="checkbox" disabled=""#{checked ? ' checked=""' : ""} /> )
        end

      children = node[:children] || []
      body =
        if spread
          render_children(node)
        else
          # Tight lists (CommonMark): a listItem's direct paragraph children
          # render without a `<p>` wrapper; any other child (nested list,
          # blockquote, ...) still renders normally.
          children.map { |child| child[:type] == "paragraph" ? render_children(child) : render_node(child) }.join
        end

      "<li#{class_attr}>#{checkbox}#{body}</li>\n"
    end

    def render_link(node)
      url = Renderer.normalize_uri(@link_resolver.call(node[:url].to_s, node))
      title_attr = node[:title] ? %( title="#{Renderer.escape_attr(node[:title])}") : ""
      %(<a href="#{Renderer.escape_attr(url)}"#{title_attr}>#{render_children(node)}</a>)
    end

    def render_image(node)
      url = @image_resolver.call(node[:url].to_s, node)
      title_attr = node[:title] ? %( title="#{Renderer.escape_attr(node[:title])}") : ""
      %(<img src="#{Renderer.escape_attr(url)}" alt="#{Renderer.escape_attr(node[:alt])}"#{title_attr} />)
    end

    def render_link_reference(node)
      definition = @definitions[node[:identifier].to_s.downcase]
      return render_children(node) unless definition

      url = Renderer.normalize_uri(@link_resolver.call(definition[:url].to_s, node))
      title_attr = definition[:title] ? %( title="#{Renderer.escape_attr(definition[:title])}") : ""
      %(<a href="#{Renderer.escape_attr(url)}"#{title_attr}>#{render_children(node)}</a>)
    end

    def render_image_reference(node)
      definition = @definitions[node[:identifier].to_s.downcase]
      return "" unless definition

      url = @image_resolver.call(definition[:url].to_s, node)
      title_attr = definition[:title] ? %( title="#{Renderer.escape_attr(definition[:title])}") : ""
      %(<img src="#{Renderer.escape_attr(url)}" alt="#{Renderer.escape_attr(node[:alt])}"#{title_attr} />)
    end

    def render_footnote_reference(node)
      id = node[:identifier].to_s.downcase
      @footnote_order << id unless @footnote_order.include?(id)
      index = @footnote_order.index(id) + 1

      @footnote_ref_counts[id] += 1
      suffix = @footnote_ref_counts[id] == 1 ? "" : "-#{@footnote_ref_counts[id]}"

      safe = footnote_attr(id)
      %(<sup><a href="#user-content-fn-#{safe}" id="user-content-fnref-#{safe}#{suffix}" ) +
        %(data-footnote-ref="" aria-describedby="footnote-label">#{index}</a></sup>)
    end

    # remark-rehype writes a footnote label through normalizeUri, so
    # `[^q"x]` and `[^a b]` give `q%22x` and `a%20b`; escaping keeps an `&`
    # from starting a character reference.
    def footnote_attr(id)
      Renderer.escape_attr(Renderer.normalize_uri(id))
    end

    def render_footnotes_section
      items = @footnote_order.filter_map { |id|
        definition = @footnote_definitions[id]
        render_footnote_definition_li(id, definition) if definition
      }.join

      "<section data-footnotes=\"\" class=\"footnotes\">\n" \
        "<h2 id=\"footnote-label\" class=\"sr-only\">Footnotes</h2>\n" \
        "<ol>\n#{items}</ol>\n</section>\n"
    end

    def render_footnote_definition_li(id, node)
      children = node[:children] || []
      backrefs = footnote_backrefs(id)
      body_parts = children.map { |child| render_node(child) }

      if children.last && children.last[:type] == "paragraph" && body_parts.last.end_with?("</p>\n")
        body_parts[-1] = "#{body_parts.last.sub(/<\/p>\n\z/, "")}#{backrefs}</p>\n"
      else
        body_parts << "<p>#{backrefs}</p>\n"
      end

      "<li id=\"user-content-fn-#{footnote_attr(id)}\">\n#{body_parts.join}</li>\n"
    end

    def footnote_backrefs(id)
      count = @footnote_ref_counts[id]
      return "" if count.nil? || count.zero?

      (1..count).map { |n|
        suffix = n == 1 ? "" : "-#{n}"
        label = n == 1 ? "Back to reference 1" : "Back to reference 1-#{n}"
        %( <a href="#user-content-fnref-#{footnote_attr(id)}#{suffix}" data-footnote-backref="" ) +
          %(aria-label="#{label}" class="data-footnote-backref">↩</a>)
      }.join
    end

    def render_table(node)
      aligns = node[:align] || []
      rows = node[:children] || []
      return "<table></table>\n" if rows.empty?

      header = render_table_row(rows[0], aligns, header: true)
      body = rows[1..].map { |row| render_table_row(row, aligns, header: false) }.join
      "<table>\n<thead>\n#{header}</thead>\n<tbody>\n#{body}</tbody>\n</table>\n"
    end

    def render_table_row(node, aligns, header:)
      tag = header ? "th" : "td"
      cells = (node[:children] || []).each_with_index.map { |cell, index|
        align = aligns[index]
        style_attr = align ? %( style="text-align:#{align}") : ""
        "<#{tag}#{style_attr}>#{render_children(cell)}</#{tag}>"
      }.join
      "<tr>#{cells}</tr>\n"
    end

    def render_jsx_element(node)
      name = node[:name]
      return render_children(node) if name.nil? # fragment: <>...</>

      component_tag?(name) ? render_component(node, name) : render_html_element(node, name)
    end

    # MDX's own rule: a tag is a component reference (not a plain HTML
    # element) if its name starts with an uppercase letter or contains a
    # `.` (member expression, e.g. `<Tabs.Item>`).
    def component_tag?(name)
      name.start_with?(/[A-Z]/) || name.include?(".")
    end

    def render_component(node, name)
      unless @components
        position = node[:position] || {}
        start = position[:start] || {}
        raise MissingComponentError.new(name, line: start[:line], column: start[:column])
      end

      @components.render(name, jsx_attributes(node), render_children(node), node)
    end

    def render_html_element(node, name)
      attrs = jsx_attributes(node, evaluate: true).map { |key, value| html_attribute(key, value) }.join
      children = render_html_element_children(node, name)
      # Astro writes a childless void element self-closed (`<br/>`); an end
      # tag would be a second, stray element to the browser.
      return "<#{name}#{attrs}/>" if children.empty? && VOID_ELEMENTS.include?(name.downcase)

      "<#{name}#{attrs}>#{children}</#{name}>"
    end

    # Astro's list of elements without an end tag.
    VOID_ELEMENTS = %w[area base br col command embed hr img input keygen link meta param source track wbr].freeze

    # Elements whose content is raw text (JS/CSS), not HTML.
    RAW_TEXT_ELEMENTS = %w[script style].freeze
    EXPRESSION_TYPES = %w[mdxFlowExpression mdxTextExpression].freeze

    # Inside <script>/<style>, a direct child expression's value is emitted
    # unescaped, matching Astro's MDX output -- escaping `<` or `'` there
    # would break the JS/CSS. Only direct children: anything nested (e.g. a
    # `<p>` MDX wrapped around body text) keeps the normal escaping.
    def render_html_element_children(node, name)
      return render_children(node) unless RAW_TEXT_ELEMENTS.include?(name)

      (node[:children] || []).map do |child|
        EXPRESSION_TYPES.include?(child[:type]) ? render_expression(child, escape: false) : render_node(child)
      end.join
    end

    # HTML's boolean attributes: present means true. The same list as
    # runtime.js's BOOLEAN_ATTRIBUTES (Astro's), so both renderers agree.
    BOOLEAN_ATTRIBUTES = /\A(?:allowfullscreen|async|autofocus|autoplay|checked|controls|default|defer|disabled|disablepictureinpicture|disableremoteplayback|formnovalidate|inert|loop|muted|nomodule|novalidate|open|playsinline|readonly|required|reversed|scoped|seamless|selected|itemscope)\z/i
    # Boolean only when given a boolean: `hidden="until-found"` is a value.
    BOOLEAN_WHEN_BOOLEAN = %w[hidden popover download].freeze

    # As Astro's addAttribute: a boolean attribute is written bare or left
    # out, and any other attribute keeps a boolean as text, so
    # `aria-hidden={true}` stays `aria-hidden="true"` rather than an empty
    # value ARIA reads as unset.
    def html_attribute(name, value)
      return "" if value.nil?

      boolean = name.match?(BOOLEAN_ATTRIBUTES) || (BOOLEAN_WHEN_BOOLEAN.include?(name) && [true, false].include?(value))
      return value ? %( #{name}) : "" if boolean

      %( #{name}="#{Renderer.escape_attr(value)}")
    end

    # @param evaluate [Boolean] true for a plain HTML element: an expression
    #   that is not a literal goes to the components collaborator's
    #   `evaluate_expression` (`frontmatter.x`, else an error), the same as
    #   a body expression, and a spread is an error. False for a component
    #   tag, whose real props `Andromeda::Components#build_props` computes
    #   from the node itself (it also knows imported images); this hash is
    #   only what the collaborator's `#render` is handed.
    # @return [Hash{String => Object}] attribute name -> evaluated value.
    #   Without `evaluate`, or without a collaborator that evaluates, a
    #   non-literal expression's raw source string is used as a fallback
    #   (see `LiteralExpression`).
    def jsx_attributes(node, evaluate: false)
      evaluate &&= @components.respond_to?(:evaluate_expression)
      (node[:attributes] || []).each_with_object({}) do |attribute, out|
        case attribute[:type]
        when "mdxJsxAttribute"
          out[attribute[:name]] = jsx_attribute_value(attribute[:value], node, evaluate)
        when "mdxJsxExpressionAttribute"
          # Spread ({...props}): its value only exists in JS, so it cannot
          # be expanded. `evaluate_expression` raises for it rather than the
          # attributes silently going missing.
          evaluate_with_components(attribute[:value].to_s, node) if evaluate
        end
      end
    end

    def jsx_attribute_value(value, node, evaluate)
      case value
      when nil then true # bare boolean prop: <Toggle enabled />
      when String then value
      when Hash
        return value unless value[:type] == "mdxJsxAttributeValueExpression"
        return LiteralExpression.evaluate(value[:value]) unless evaluate

        literal, matched = literal_expression(value[:value].to_s)
        matched ? literal : evaluate_with_components(value[:value].to_s, node)
      else
        value
      end
    end

    def evaluate_with_components(source, node)
      position = node[:position] || {}
      start = position[:start] || {}
      @components.evaluate_expression(source, line: start[:line], column: start[:column])
    end

    # @param escape [Boolean] false only for raw-text elements
    #   (<script>/<style>); see `render_html_element_children`.
    def render_expression(node, escape: true)
      value = expression_value(node)
      return expression_output(value, escape) unless value == UNEVALUATED

      "<!-- andromeda: unevaluated MDX expression: #{Renderer.escape_html(node[:value].to_s)} -->"
    end

    UNEVALUATED = Object.new.freeze

    # @return [Object] the expression's value, or `UNEVALUATED` when there
    #   is no collaborator to evaluate a non-literal with.
    def expression_value(node)
      value = node[:value].to_s
      trimmed = value.strip
      return "" if trimmed.start_with?("/*") && trimmed.end_with?("*/")

      literal, matched = literal_expression(value)
      return literal if matched

      # The `Andromeda::Components` collaborator knows how to evaluate
      # `{frontmatter.x}` and raise a clear error for anything
      # else in the static-expression subset -- it has file/line
      # context and frontmatter data this stateless renderer does not carry.
      # Without a components collaborator that understands expressions
      # (e.g. a test double that only implements `#render`), fall back to
      # a visible marker rather than raising, so plain
      # Markdown/MDX rendering still works without wiring one up.
      return evaluate_with_components(value, node) if @components.respond_to?(:evaluate_expression)

      UNEVALUATED
    end

    def expression_output(value, escape)
      text = stringify_expression_value(value)
      escape ? Renderer.escape_html(text) : text
    end

    # Tries the same literal grammar `LiteralExpression` uses, but reports
    # whether the whole source parsed as a literal instead of silently
    # handing back the original string on failure -- unlike
    # `LiteralExpression.evaluate` (kept as-is for component attribute
    # values, whose existing callers/tests rely on "fall back to raw source"
    # rather than raising or marking).
    def literal_expression(source)
      parser = LiteralExpression::Parser.new(source)
      value = parser.parse_value
      parser.skip_ws
      parser.eof? ? [value, true] : [nil, false]
    rescue LiteralExpression::Parser::Error
      [nil, false]
    end

    # As JSX renders a child: `null`/`undefined`/`false` render nothing,
    # and an array renders its elements one after another.
    def stringify_expression_value(value)
      case value
      when nil, false then ""
      when Array then value.map { |element| stringify_expression_value(element) }.join
      else value.to_s
      end
    end
  end
end
