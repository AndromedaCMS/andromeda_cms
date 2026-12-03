//! Native Markdown/MDX parser for the `andromeda_cms` gem.
//!
//! Wraps Sätteri (the Rust engine Astro 7+ uses by default) to extract an
//! mdast tree as JSON. See `Cargo.toml` for why Sätteri.
//!
//! Parsing happens fully in Rust; the mdast tree crosses the FFI boundary as
//! a single JSON string rather than as nested Ruby objects, because building
//! Ruby `Hash`/`Array` objects node-by-node through the Ruby C API is far
//! slower than one `serde_json::to_string` + one `JSON.parse` on the Ruby
//! side (roughly comparable either way; JSON avoids also
//! having to hold the GVL while walking the arena).

mod errors;
mod esm;
mod hast_pass;
mod mdxjs;
mod nodes;

use magnus::{function, prelude::*, Error, Ruby};
use satteri_arena::{Arena, Mdast};
use satteri_pulldown_cmark::{Options, DEFAULT_OPTIONS};
use std::panic;

/// Identifies the engine backing `Parser.parse`, so host apps and tests can
/// assert on it without depending on Sätteri internals directly.
fn parser_backend() -> String {
    "satteri".to_string()
}

fn options_for(mdx: bool) -> Options {
    // satteri-pulldown-cmark's own MDX_OPTIONS constant is just
    // `DEFAULT_OPTIONS | ENABLE_MDX` (arena_build.rs); it is not used
    // directly below because ENABLE_SMART_PUNCTUATION also needs adding to
    // both the MDX and non-MDX cases. DEFAULT_OPTIONS already turns on GFM (tables,
    // strikethrough, task lists, autolinks), footnotes, math, and YAML
    // frontmatter, matching Astro's `markdown.gfm` default of `true`
    // (`@astrojs/markdown-satteri`'s `features: { gfm: gfm !== false, ... }`).
    //
    // Deliberately NOT enabled, to stay compatible with what Astro actually
    // ships: ENABLE_HEADING_ATTRIBUTES (remark doesn't parse `# H {#id}`,
    // and Astro derives heading ids via a separate github-slugger pass, not
    // Sätteri), ENABLE_DIRECTIVE / ENABLE_DEFINITION_LIST / ENABLE_SUPERSCRIPT
    // / ENABLE_SUBSCRIPT (no remark-directive/remark-supersub equivalent in
    // Astro's default pipeline).
    //
    // ENABLE_SMART_PUNCTUATION:
    // Astro enables remark-smartypants unconditionally
    // (packages/internal-helpers/src/markdown.ts's `markdownConfigDefaults`),
    // but DEFAULT_OPTIONS does *not*
    // include it -- confirmed by reading satteri-pulldown-cmark's
    // arena_build.rs (`DEFAULT_OPTIONS` bitset has no
    // `ENABLE_SMART_PUNCTUATION`). It has to be turned on explicitly here so
    // straight quotes/dashes/ellipses in Markdown text get the same
    // curly-quote/em-dash/ellipsis substitution Astro's output has by
    // default; `Options::ENABLE_SMART_PUNCTUATION` is itself just
    // `ENABLE_SMART_QUOTES | ENABLE_SMART_DASHES | ENABLE_SMART_ELLIPSES`
    // (satteri-pulldown-cmark's lib.rs), which is exactly what
    // retext-smartypants' default options transform.
    let base = DEFAULT_OPTIONS | Options::ENABLE_SMART_PUNCTUATION;

    if mdx {
        base | Options::ENABLE_MDX
    } else {
        base
    }
}

/// Parse options for compiling MDX to JavaScript: `options_for(true)`
/// without math. Astro's MDX leaves `$...$` as text (Sätteri's `math`
/// feature is off unless configured), while the Rust crate's
/// `DEFAULT_OPTIONS` turns it on. The Ruby renderer keeps math, so its
/// existing output does not change.
fn script_options() -> Options {
    options_for(true).difference(Options::ENABLE_MATH)
}

/// `Andromeda::Parser.native_parse(source, mdx)` -> mdast JSON string.
///
/// Ruby-facing errors: `Andromeda::SyntaxError` (source could not be parsed,
/// carries line/column) or `Andromeda::ParserError` (Sätteri itself panicked).
/// See `lib/andromeda/parser.rb` for the public wrapper that attaches `path`.
///
/// Nesting is capped at `MAX_DEPTH` (see there for why).
/// Deeper trees are rejected as a syntax error instead of converted.
///
/// Converting the tree to JSON, and rendering it to HTML on the Ruby side,
/// are both recursive over nesting depth. A few thousand nested `>` or
/// `<div>` overflow the native stack, and on a Ruby thread other than the
/// main one -- which is where Puma serves development requests -- the stack
/// is small enough that 5,000 levels already fail. Real content nests a handful of levels; 256 leaves ample room for it
/// while keeping every recursive step far from any stack limit.
const MAX_DEPTH: usize = 256;

/// Longest run of a single `*` or `_` accepted.
///
/// Sätteri resolves emphasis recursively while parsing, before there is a
/// tree for `MAX_DEPTH` to inspect, so its depth has to be bounded from the
/// source instead. On a Puma thread a run of about 50,000 exhausts the
/// stack; no real document has a run anywhere near 10,000.
const MAX_DELIMITER_RUN: usize = 10_000;

/// Byte offset where the first over-long `*`/`_` run starts, if any.
fn overlong_delimiter_run(source: &str) -> Option<usize> {
    let bytes = source.as_bytes();
    let mut start = 0;
    for (index, &byte) in bytes.iter().enumerate() {
        if index == 0 || byte != bytes[index - 1] {
            start = index;
        }
        if (byte == b'*' || byte == b'_') && index - start + 1 > MAX_DELIMITER_RUN {
            return Some(start);
        }
    }
    None
}

/// Parses `source` into an mdast arena, rejecting what could not be
/// converted safely: an unparseable source, a panic inside Sätteri, or
/// nesting past `MAX_DEPTH`.
fn parse_checked(ruby: &Ruby, source: &str, options: Options) -> Result<Arena<Mdast>, Error> {
    if let Some(offset) = overlong_delimiter_run(source) {
        let message = format!("a run of more than {MAX_DELIMITER_RUN} `*` or `_` characters is nested too deeply to parse");
        return Err(errors::syntax_error(ruby, source, offset, &message)?);
    }

    let parsed = panic::catch_unwind(panic::AssertUnwindSafe(|| {
        satteri_pulldown_cmark::parse(source, options)
    }));

    let (arena, mdx_errors) = match parsed {
        Ok(pair) => pair,
        // Sätteri is pre-1.0 (see Cargo.toml); a panic must not abort the
        // whole Ruby process, so it is converted into a normal exception.
        Err(payload) => return Err(errors::parser_error(ruby, payload.as_ref())?),
    };

    if let Some((offset, message)) = mdx_errors.first() {
        return Err(errors::syntax_error(ruby, source, *offset, message)?);
    }

    if let Some(id) = nodes::first_node_deeper_than(&arena, 0, MAX_DEPTH) {
        let offset = arena.get_node(id).start_offset as usize;
        let message = format!("content is nested more than {MAX_DEPTH} levels deep");
        return Err(errors::syntax_error(ruby, source, offset, &message)?);
    }

    Ok(arena)
}

fn rb_native_parse(ruby: &Ruby, source: String, mdx: bool) -> Result<String, Error> {
    let arena = parse_checked(ruby, &source, options_for(mdx))?;
    let json = nodes::node_to_json(&arena, 0);
    serde_json::to_string(&json)
        .map_err(|e| Error::new(ruby.exception_runtime_error(), e.to_string()))
}

/// Runs `f`, turning a panic into `Andromeda::ParserError` (Sätteri and oxc
/// are both pre-1.0; see `parse_checked`).
fn catching_panics<T>(ruby: &Ruby, f: impl FnOnce() -> T) -> Result<T, Error> {
    panic::catch_unwind(panic::AssertUnwindSafe(f))
        .or_else(|payload| Err(errors::parser_error(ruby, payload.as_ref())?))
}

/// `Andromeda::Compiler.native_compile_mdx(source, frontmatter_json)` ->
/// JSON of `{code, imports, exports, headings, code_blocks, images}`: the
/// MDX body (frontmatter already removed) as one module, rewritten by
/// `esm::rewrite`, plus what `hast_pass` collected. `code` reads
/// `frontmatter` as a free variable and `andromeda/jsx-runtime` through
/// `__import`.
///
/// Ruby-facing errors: `Andromeda::SyntaxError` (with line/column) or
/// `Andromeda::ParserError` (a panic).
fn rb_native_compile_mdx(
    ruby: &Ruby,
    source: String,
    frontmatter_json: String,
) -> Result<String, Error> {
    let frontmatter: serde_json::Value = serde_json::from_str(&frontmatter_json).map_err(|e| {
        Error::new(
            ruby.exception_arg_error(),
            format!("frontmatter is not JSON: {e}"),
        )
    })?;
    let source = mdxjs::expand_tabs(&source);
    let arena = parse_checked(ruby, &source, script_options())?;
    let (program, collected) = catching_panics(ruby, || mdxjs::compile(&arena, &frontmatter))?
        .or_else(|e| Err(errors::syntax_error_at(ruby, e.line, e.column, &e.message)?))?;
    // The compiler's own output failing to parse is a bug, not the author's
    // mistake, so it is reported as a ParserError.
    let module = catching_panics(ruby, || esm::rewrite(&program))?.or_else(|e| {
        Err(errors::internal_error(
            ruby,
            &format!("compiled MDX did not parse: {}", e.message),
        )?)
    })?;
    let mut json = module.to_json();
    if let (Some(out), serde_json::Value::Object(found)) =
        (json.as_object_mut(), collected.into_json())
    {
        out.extend(found);
    }
    Ok(json.to_string())
}

/// `Andromeda::Compiler.native_compile_module(source, filename)` -> JSON of
/// `{code, imports, exports}` for an imported `.js`/`.ts` file: TypeScript
/// is stripped first (`filename`'s extension decides), then the module is
/// rewritten like compiled MDX.
fn rb_native_compile_module(
    ruby: &Ruby,
    source: String,
    filename: String,
) -> Result<String, Error> {
    let module = catching_panics(ruby, || {
        let js = esm::strip_types(&source, &filename)?;
        esm::rewrite(&js)
    })?;
    // An error offset points into the original source: TypeScript errors
    // come from parsing it, and the stripped output that `rewrite` parses
    // is printed by oxc itself, so it fails only on plain JavaScript files,
    // which pass through stripping unchanged.
    let module = module.or_else(|e| {
        Err(errors::syntax_error(
            ruby,
            &source,
            e.offset.min(source.len()),
            &e.message,
        )?)
    })?;
    Ok(module.to_json().to_string())
}

#[magnus::init]
fn init(ruby: &Ruby) -> Result<(), Error> {
    let namespace = ruby.define_module("Andromeda")?;
    let parser = namespace.define_module("Parser")?;
    parser.define_singleton_method("backend", function!(parser_backend, 0))?;
    parser.define_singleton_method("native_parse", function!(rb_native_parse, 2))?;
    let compiler = namespace.define_module("Compiler")?;
    compiler.define_singleton_method("native_compile_mdx", function!(rb_native_compile_mdx, 2))?;
    compiler.define_singleton_method(
        "native_compile_module",
        function!(rb_native_compile_module, 2),
    )?;
    Ok(())
}
