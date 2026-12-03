//! The hast-stage work Astro does in its MDX plugins, split so the parts
//! that need the host happen in Ruby.
//!
//! Astro assigns heading ids, highlights code and processes images while the
//! document is still hast. The rules for the first two already live in Ruby
//! (`Andromeda::Slugger`, `Renderer::CodeHighlighter`), and images go
//! through the host's asset pipeline, so rather than port any of it this
//! pass marks each element with its index into a list (a `data-andromeda-*`
//! attribute) and returns the lists. Ruby fills in slugs, highlighted HTML
//! and resolved URLs before the module runs, and the JSX runtime applies
//! them by index when it renders a marked element, removing the marker.
//! Running the module never has to call back into Ruby, so Node works the
//! same as mini_racer.
//!
//! Two of Astro's plugins are ported as they are, since they change what
//! the module renders rather than needing the host:
//! `literalizeScriptStyleExpression` and `collapseScriptStyleText`, which
//! move the content of a `<script>`/`<style>` made only of text into
//! `set:html` so it is output unescaped. The pass also lists the component
//! tags the document uses, for the host to supply the ones it never imports.

use oxc_allocator::Allocator;
use oxc_ast::ast::Expression;
use oxc_parser::Parser;
use oxc_span::SourceType;
use satteri_arena::{Arena, Hast, StringRef};
use satteri_ast::hast::codec::{
    decode_element_prop, decode_element_prop_count, decode_element_tag, decode_text_data,
    encode_element_data,
};
use satteri_ast::hast::HastNodeType;
use satteri_ast::mdast::codec::{
    decode_mdx_jsx_attr, decode_mdx_jsx_attr_count, decode_mdx_jsx_element_name,
    decode_mdx_jsx_explicit, encode_mdx_jsx_element_data,
};
use satteri_ast::shared::{MDX_ATTR_LITERAL_PROP, PROP_SPACE_SEP, PROP_STRING};
use serde_json::{json, Value};

use crate::mdxjs::MdxError;

pub const HEADING_MARKER: &str = "data-andromeda-heading";
pub const CODE_MARKER: &str = "data-andromeda-code";
pub const IMAGE_MARKER: &str = "data-andromeda-image";

/// The prefix every marker shares. The runtime trusts a marker on any
/// element, so an author's `<div data-andromeda-code="0">` would be replaced
/// by a highlighted code block; the prefix is reserved instead.
const RESERVED_PREFIX: &str = "data-andromeda-";

/// Languages left as plain `<pre><code>`, as Astro's default
/// `syntaxHighlight.excludeLangs` (`math` blocks are for a math renderer).
const UNHIGHLIGHTED_LANGUAGES: &[&str] = &["math"];

/// What the pass found, in document order; each list's index is the value
/// of the matching marker attribute.
#[derive(Default)]
pub struct Collected {
    /// `{depth, text, id}`: `id` is the heading's own id (only the footnotes
    /// label has one), which Astro keeps instead of slugging the text.
    headings: Vec<Value>,
    /// `{lang, value}` of fenced code blocks, `value` without the newline
    /// the hast conversion appends (an mdast `code` value has none).
    code_blocks: Vec<Value>,
    /// `{url, line, column}` of Markdown images (not JSX `<img>`, which is
    /// an MDX JSX element and stays as written, as in Astro).
    images: Vec<Value>,
    /// Component tag names (capitalized or dotted, MDX's rule), once each in
    /// document order, imported or not.
    components: Vec<String>,
}

impl Collected {
    pub fn into_json(self) -> Value {
        json!({
            "headings": self.headings,
            "code_blocks": self.code_blocks,
            "images": self.images,
            "components": self.components,
        })
    }
}

/// Runs the pass over `arena` in place. `frontmatter` feeds heading text, as
/// in Astro (see `heading_text`). Fails when an element written in JSX uses
/// the markers' reserved prefix.
pub fn run(arena: &mut Arena<Hast>, frontmatter: &Value) -> Result<Collected, MdxError> {
    let mut elements = Vec::new();
    collect_elements(arena, 0, &mut elements);

    let mut collected = Collected::default();
    for id in elements {
        if node_type(arena, id) != Some(HastNodeType::Element) {
            reject_reserved_attributes(arena, id)?;
            jsx_element(arena, id, &mut collected);
            continue;
        }
        let tag = element_tag(arena, id);
        match tag.as_str() {
            "h1" | "h2" | "h3" | "h4" | "h5" | "h6" => {
                let existing_id = string_prop(arena, id, "id");
                let depth: u8 = tag[1..].parse().unwrap_or(1);
                collected.headings.push(json!({
                    "depth": depth,
                    "text": heading_text(arena, id, frontmatter),
                    "id": existing_id,
                }));
                if existing_id.is_none() {
                    add_marker(arena, id, HEADING_MARKER, collected.headings.len() - 1);
                }
            }
            "pre" => {
                if let Some((lang, value)) = code_block(arena, id) {
                    collected
                        .code_blocks
                        .push(json!({ "lang": lang, "value": value }));
                    add_marker(arena, id, CODE_MARKER, collected.code_blocks.len() - 1);
                }
            }
            "img" => {
                if let Some(src) = string_prop(arena, id, "src") {
                    let node = arena.get_node(id);
                    collected.images.push(json!({
                        "url": decode_uri(&src),
                        "line": node.start_line,
                        "column": node.start_column,
                    }));
                    add_marker(arena, id, IMAGE_MARKER, collected.images.len() - 1);
                }
            }
            _ => {}
        }
    }
    Ok(collected)
}

fn reject_reserved_attributes(arena: &Arena<Hast>, id: u32) -> Result<(), MdxError> {
    let data = arena.get_type_data(id);
    for index in 0..decode_mdx_jsx_attr_count(data) {
        let (_, name, _) = decode_mdx_jsx_attr(data, index);
        let name = arena.get_str(name);
        if name.starts_with(RESERVED_PREFIX) {
            let node = arena.get_node(id);
            return Err(MdxError {
                line: node.start_line as usize,
                column: node.start_column as usize,
                message: format!("attribute `{name}` is reserved: names starting with `{RESERVED_PREFIX}` are used by Andromeda"),
            });
        }
    }
    Ok(())
}

fn node_type(arena: &Arena<Hast>, id: u32) -> Option<HastNodeType> {
    HastNodeType::from_u8(arena.get_node(id).node_type)
}

/// Element and MDX JSX element ids in document order. Depth is bounded by
/// the mdast check in lib.rs (`MAX_DEPTH`), so recursion is safe here.
fn collect_elements(arena: &Arena<Hast>, id: u32, out: &mut Vec<u32>) {
    if matches!(
        node_type(arena, id),
        Some(HastNodeType::Element | HastNodeType::MdxJsxElement | HastNodeType::MdxJsxTextElement)
    ) {
        out.push(id);
    }
    for &child in arena.get_children(id) {
        collect_elements(arena, child, out);
    }
}

fn element_tag(arena: &Arena<Hast>, id: u32) -> String {
    arena
        .get_str(decode_element_tag(arena.get_type_data(id)))
        .to_string()
}

/// `(name, value type, value)` of each property of element `id`.
fn props(arena: &Arena<Hast>, id: u32) -> Vec<(StringRef, u8, StringRef)> {
    let data = arena.get_type_data(id);
    (0..decode_element_prop_count(data))
        .map(|index| decode_element_prop(data, index))
        .collect()
}

/// The value of a string- or list-valued property.
fn string_prop(arena: &Arena<Hast>, id: u32, name: &str) -> Option<String> {
    props(arena, id)
        .into_iter()
        .find(|(prop, kind, _)| {
            arena.get_str(*prop) == name && (*kind == PROP_STRING || *kind == PROP_SPACE_SEP)
        })
        .map(|(_, _, value)| arena.get_str(value).to_string())
}

fn add_marker(arena: &mut Arena<Hast>, id: u32, marker: &str, index: usize) {
    let mut entries = props(arena, id);
    let tag = decode_element_tag(arena.get_type_data(id));
    let name = arena.alloc_string(marker);
    let value = arena.alloc_string(&index.to_string());
    entries.push((name, PROP_STRING, value));
    arena.set_type_data(id, &encode_element_data(tag, &entries));
}

/// The string a text, comment, raw or MDX expression node stores (for an
/// expression, its source).
fn node_value(arena: &Arena<Hast>, id: u32) -> Option<&str> {
    match node_type(arena, id)? {
        HastNodeType::Text
        | HastNodeType::Comment
        | HastNodeType::Raw
        | HastNodeType::MdxFlowExpression
        | HastNodeType::MdxTextExpression => {
            Some(arena.get_str(decode_text_data(&arena.get_type_data(id)[..8])))
        }
        _ => None,
    }
}

/// Heading text as Astro's `createHeadingIdsPlugin` takes it: the
/// concatenated text, where an MDX expression contributes its *source*
/// (`# {title}` reads "title"). Only when that text mentions `frontmatter`
/// is it collected again with `frontmatter.x` expressions replaced by their
/// value, which also picks up comment and raw values (`collectHastText`).
fn heading_text(arena: &Arena<Hast>, id: u32, frontmatter: &Value) -> String {
    let text = satteri_ast::hast::text_content(arena, id);
    if !text.contains("frontmatter") {
        return text;
    }
    let mut out = String::new();
    collect_text_with_frontmatter(arena, id, frontmatter, &mut out);
    out
}

fn collect_text_with_frontmatter(
    arena: &Arena<Hast>,
    id: u32,
    frontmatter: &Value,
    out: &mut String,
) {
    if let Some(value) = node_value(arena, id) {
        let is_expression = matches!(
            node_type(arena, id),
            Some(HastNodeType::MdxFlowExpression | HastNodeType::MdxTextExpression)
        );
        match is_expression
            .then(|| resolve_frontmatter(value.trim(), frontmatter))
            .flatten()
        {
            Some(resolved) => out.push_str(resolved),
            None => out.push_str(value),
        }
    }
    for &child in arena.get_children(id) {
        collect_text_with_frontmatter(arena, child, frontmatter, out);
    }
}

/// Astro's `resolveFrontmatterExpression`: `frontmatter.a.b`, `frontmatter[0]`
/// or `frontmatter["a"]` resolved to a string value, or `None`.
fn resolve_frontmatter<'v>(expression: &str, frontmatter: &'v Value) -> Option<&'v str> {
    let path = expression
        .strip_prefix("frontmatter")
        .filter(|rest| rest.starts_with('.') || rest.starts_with('['))?;
    let keys = path_keys(path);
    if keys.is_empty() {
        return None;
    }
    let mut value = frontmatter;
    for key in keys {
        value = match value {
            Value::Object(map) => map.get(&key)?,
            Value::Array(items) => items.get(key.parse::<usize>().ok()?)?,
            _ => return None,
        };
    }
    value.as_str()
}

/// The keys Astro's `/\.(\w+)|\[(\d+)\]|\["([^"]+)"\]|\['([^']+)'\]/g` finds
/// in `path`, scanning the same way: a position that starts no match is
/// skipped.
fn path_keys(path: &str) -> Vec<String> {
    let bytes = path.as_bytes();
    let mut keys = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        if let Some((key, next)) = path_key_at(path, i) {
            keys.push(key);
            i = next;
        } else {
            // Step over one character, not one byte: `path` can hold any
            // text (`frontmatter.タイトル`), and every slice must start on a
            // character boundary. A key always ends on an ASCII byte.
            i += path[i..].chars().next().map_or(1, char::len_utf8);
        }
    }
    keys
}

fn path_key_at(path: &str, start: usize) -> Option<(String, usize)> {
    let bytes = path.as_bytes();
    let rest = &path[start..];
    let word = |from: usize, accept: fn(u8) -> bool| {
        let end = from + bytes[from..].iter().take_while(|&&b| accept(b)).count();
        (end > from).then_some(end)
    };
    if rest.starts_with('.') {
        let end = word(start + 1, |b| b.is_ascii_alphanumeric() || b == b'_')?;
        return Some((path[start + 1..end].to_string(), end));
    }
    if rest.starts_with('[') {
        if let Some(end) = word(start + 1, |b| b.is_ascii_digit()) {
            if bytes.get(end) == Some(&b']') {
                return Some((path[start + 1..end].to_string(), end + 1));
            }
        }
        for quote in ['"', '\''] {
            let open = format!("[{quote}");
            if rest.starts_with(&open) {
                let body_start = start + 2;
                let close = path[body_start..].find(quote)? + body_start;
                if close > body_start && bytes.get(close + 1) == Some(&b']') {
                    return Some((path[body_start..close].to_string(), close + 2));
                }
            }
        }
    }
    None
}

/// An MDX JSX element: records a component tag, or collapses a
/// `<script>`/`<style>` made only of text.
fn jsx_element(arena: &mut Arena<Hast>, id: u32, collected: &mut Collected) {
    let data = arena.get_type_data(id);
    let name = arena.get_str(decode_mdx_jsx_element_name(data)).to_string();
    if name.starts_with(|c: char| c.is_ascii_uppercase()) || name.contains('.') {
        if !collected.components.contains(&name) {
            collected.components.push(name);
        }
    } else if name == "script" || name == "style" {
        collapse_script_style(arena, id);
    }
}

/// Astro's `literalizeScriptStyleExpression` followed by
/// `collapseScriptStyleText`: when every child is text or a string literal
/// expression (`{"..."}`, or a template literal without `${}`), the joined
/// text becomes a `set:html` attribute and the children are removed. Left
/// alone when there are no children, a `set:html`/`set:text` attribute
/// already, or any other child.
fn collapse_script_style(arena: &mut Arena<Hast>, id: u32) {
    let children = arena.get_children(id).to_vec();
    if children.is_empty() {
        return;
    }
    let data = arena.get_type_data(id).to_vec();
    let attrs: Vec<(u8, StringRef, StringRef)> = (0..decode_mdx_jsx_attr_count(&data))
        .map(|index| decode_mdx_jsx_attr(&data, index))
        .collect();
    if attrs
        .iter()
        .any(|(_, name, _)| matches!(arena.get_str(*name), "set:html" | "set:text"))
    {
        return;
    }

    let mut text = String::new();
    for child in children {
        let value = node_value(arena, child).unwrap_or_default();
        match node_type(arena, child) {
            Some(HastNodeType::Text) => text.push_str(value),
            Some(HastNodeType::MdxFlowExpression | HastNodeType::MdxTextExpression) => {
                match string_literal_value(value) {
                    Some(literal) => text.push_str(&literal),
                    None => return,
                }
            }
            _ => return,
        }
    }

    let mut attrs = attrs;
    let name = arena.alloc_string("set:html");
    let value = arena.alloc_string(&text);
    attrs.push((MDX_ATTR_LITERAL_PROP, name, value));
    let encoded = encode_mdx_jsx_element_data(
        decode_mdx_jsx_element_name(&data),
        &attrs,
        decode_mdx_jsx_explicit(&data),
    );
    arena.set_type_data(id, &encoded);
    arena.set_children(id, &[]);
}

/// The value of an expression that is only a string literal or a template
/// literal without substitutions, as Astro's `literalExpressionValue`.
fn string_literal_value(source: &str) -> Option<String> {
    let allocator = Allocator::default();
    let expression = Parser::new(&allocator, source, SourceType::mjs())
        .parse_expression()
        .ok()?;
    match expression {
        Expression::StringLiteral(literal) => Some(literal.value.to_string()),
        Expression::TemplateLiteral(template) if template.expressions.is_empty() => template
            .quasis
            .first()
            .and_then(|quasi| quasi.value.cooked.as_ref())
            .map(|cooked| cooked.to_string()),
        _ => None,
    }
}

/// JavaScript's `decodeURI`: the hast conversion percent-encodes `src`
/// (`./a b.png` becomes `./a%20b.png`), while the host resolves the path as
/// the author wrote it, as Astro does with `decodeURI(node.url)`. Escapes of
/// reserved characters (`#`, `?`, `/`, ...) stay encoded; a malformed escape,
/// where `decodeURI` would throw, leaves the URL as it is.
fn decode_uri(url: &str) -> String {
    const RESERVED: &[u8] = b";/?:@&=+$,#";
    let bytes = url.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let Some(byte) = url
                .get(i + 1..i + 3)
                .and_then(|hex| u8::from_str_radix(hex, 16).ok())
            else {
                return url.to_string();
            };
            if RESERVED.contains(&byte) {
                out.extend_from_slice(&bytes[i..i + 3]);
            } else {
                out.push(byte);
            }
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).unwrap_or_else(|_| url.to_string())
}

/// `(lang, value)` of a `<pre><code>` block to highlight, or `None` for
/// anything else (including excluded languages).
fn code_block(arena: &Arena<Hast>, pre: u32) -> Option<(Option<String>, String)> {
    let children = arena.get_children(pre);
    let [code] = children else { return None };
    if node_type(arena, *code) != Some(HastNodeType::Element) || element_tag(arena, *code) != "code"
    {
        return None;
    }
    let lang = string_prop(arena, *code, "className").and_then(|class| {
        class
            .split_whitespace()
            .find_map(|name| name.strip_prefix("language-").map(str::to_string))
    });
    if lang
        .as_deref()
        .is_some_and(|lang| UNHIGHLIGHTED_LANGUAGES.contains(&lang))
    {
        return None;
    }
    let mut value = satteri_ast::hast::text_content(arena, *code);
    if value.ends_with('\n') {
        value.pop();
    }
    Some((lang, value))
}
