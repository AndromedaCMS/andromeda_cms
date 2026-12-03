//! Compiles a whole MDX file into one ES module, as Astro does.
//!
//! Astro hands MDX to Sätteri's `mdxToJs` (`@astrojs/markdown-satteri`) and
//! runs the result; `satteri-mdxjs` is the Rust crate behind it. The steps
//! of `satteri_mdxjs::compile` are spelled out here instead of calling it, so
//! the mdast can be checked for depth (see `MAX_DEPTH` in lib.rs) before the
//! recursive conversions run, and so the hast can be changed before it
//! becomes JavaScript.

use crate::hast_pass;
use satteri_arena::{mdx_types::Place, Arena, Mdast};
use satteri_mdxjs::{ElementAttributeNameCase, Options, OutputFormat};
use serde_json::Value;

/// The JSX runtime the compiled module imports `jsx`/`jsxs`/`Fragment` from
/// (as `andromeda/jsx-runtime`); the host's JS runtime provides it.
pub const JSX_IMPORT_SOURCE: &str = "andromeda";

/// An MDX error, located by 1-based line and column.
pub struct MdxError {
    pub line: usize,
    pub column: usize,
    pub message: String,
}

fn compile_options() -> Options {
    Options {
        // Program, not FunctionBody: FunctionBody turns
        // `import X from "./a"` into `const { default: X } = arguments[0]`,
        // losing the specifier the host needs to resolve.
        output_format: OutputFormat::Program,
        jsx_import_source: Some(JSX_IMPORT_SOURCE.to_string()),
        // What Astro passes: attributes keep their HTML names (`class`,
        // not `className`), since the output is HTML, not React.
        element_attribute_name_case: ElementAttributeNameCase::Html,
        ..Options::default()
    }
}

/// Compiles `arena`, parsed with MDX enabled, to JavaScript, after the hast
/// pass (see `hast_pass`), whose findings come back alongside.
pub fn compile(
    arena: &Arena<Mdast>,
    frontmatter: &Value,
) -> Result<(String, hast_pass::Collected), MdxError> {
    let mut hast = satteri_ast::hast::mdast_arena_to_hast_arena_with_options(
        arena,
        &satteri_ast::hast::ConvertOptions::default(),
    );
    // The conversion does not carry the flag over (as in
    // `satteri_mdxjs::compile_with_convert_options`); an MDX arena makes
    // raw HTML an error instead of dropping it.
    hast.mdx = true;
    let collected = hast_pass::run(&mut hast, frontmatter)?;

    let code = satteri_mdxjs::compile_hast_arena(&hast, &compile_options()).map_err(|message| {
        let (line, column) = match message.place.as_deref() {
            Some(Place::Point(point)) => (point.line, point.column),
            Some(Place::Position(position)) => (position.start.line, position.start.column),
            None => (1, 1),
        };
        MdxError {
            line,
            column,
            message: message.reason,
        }
    })?;
    Ok((code, collected))
}

/// Expands tabs in indentation to spaces before parsing, as
/// `satteri_mdxjs::compile_with_convert_options` does (the function there is
/// private): micromark, which Astro's MDX used to run on, reads a tab inside
/// a list item as continuation, while Sätteri can read it as the start of an
/// indented code block.
pub fn expand_tabs(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for line in value.split('\n') {
        let mut column = 0usize;
        let mut in_indent = true;
        for ch in line.chars() {
            if in_indent && ch == '\t' {
                let spaces = 4 - (column % 4);
                out.extend(std::iter::repeat_n(' ', spaces));
                column += spaces;
            } else {
                if ch != ' ' {
                    in_indent = false;
                }
                out.push(ch);
                column += 1;
            }
        }
        out.push('\n');
    }
    if !value.ends_with('\n') {
        out.pop();
    }
    out
}
