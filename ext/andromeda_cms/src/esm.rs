//! Turns an ES module into a function body the host's JS runtime can run.
//!
//! The MDX compiler and imported `.js`/`.ts` files both produce ES modules,
//! but neither mini_racer nor a bare Node `vm` context resolves `import`
//! statements on its own. The host resolves every import up front (it needs
//! the specifiers to decide what each one is: a component, JSON, another
//! module, an image) and hands the runtime a registry, so each module is
//! rewritten to read its imports from a synchronous `__import(specifier)`
//! and to return its exports as an object:
//!
//! ```js
//! import Card, { x as y } from "./Card.astro";   // before
//! export const title = "Hi";
//!
//! const { default: Card, "x": y } = __import("./Card.astro");   // after
//! const title = "Hi";
//! return { "title": title };
//! ```
//!
//! The body is meant for an `AsyncFunction("__import", ...)`, so top-level
//! `await` keeps working, and starts with `"use strict"` because a module is
//! strict and a Function body is not. Statements are located with oxc's AST and replaced
//! by their spans, so string contents or comments that merely look like
//! `import`/`export` are never touched.

use oxc_allocator::Allocator;
use oxc_ast::ast::{
    Declaration, ExportDefaultDeclarationKind, ImportDeclarationSpecifier, ModuleExportName,
    Program, Statement,
};
use oxc_codegen::Codegen;
use oxc_parser::Parser;
use oxc_semantic::SemanticBuilder;
use oxc_span::{GetSpan, SourceType, Span};
use oxc_transformer::{TransformOptions, Transformer};
use serde_json::{json, Value};
use std::path::Path;

/// A JavaScript/TypeScript error at a byte offset of the source it came from.
pub struct JsError {
    pub offset: usize,
    pub message: String,
}

/// The rewritten module: its body, the specifiers it imports (in source
/// order, without duplicates), the names it exports, and its import
/// bindings as `{local, imported, source}` (`imported` is `"default"` for a
/// default import and `"*"` for a namespace).
pub struct Module {
    pub code: String,
    pub imports: Vec<String>,
    pub exports: Vec<String>,
    pub bindings: Vec<Value>,
}

impl Module {
    pub fn to_json(&self) -> Value {
        json!({
            "code": self.code,
            "imports": self.imports,
            "exports": self.exports,
            "bindings": self.bindings,
        })
    }
}

const DEFAULT_LOCAL: &str = "__andromeda_default";
const REEXPORT_LOCAL: &str = "__andromeda_reexport";

/// Rewrites JavaScript `source` (an ES module) as described above.
pub fn rewrite(source: &str) -> Result<Module, JsError> {
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, source, SourceType::mjs()).parse();
    if let Some(error) = parsed.errors.first() {
        return Err(js_error(error));
    }
    Ok(rewrite_program(source, &parsed.program))
}

/// Removes TypeScript syntax from `source` and prints plain JavaScript (still
/// an ES module). `filename` decides how it is parsed: `.ts`/`.mts`/`.cts` as
/// TypeScript, anything else as JavaScript, which then passes through as is.
pub fn strip_types(source: &str, filename: &str) -> Result<String, JsError> {
    let path = Path::new(filename);
    let source_type = match path.extension().and_then(|ext| ext.to_str()) {
        Some("ts" | "mts" | "cts") => SourceType::ts(),
        _ => return Ok(source.to_string()),
    };

    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, source, source_type).parse();
    if let Some(error) = parsed.errors.first() {
        return Err(js_error(error));
    }
    let mut program = parsed.program;
    let scoping = SemanticBuilder::new()
        .build(&program)
        .semantic
        .into_scoping();
    let transformed = Transformer::new(&allocator, path, &TransformOptions::default())
        .build_with_scoping(scoping, &mut program);
    if let Some(error) = transformed.errors.first() {
        return Err(js_error(error));
    }
    Ok(Codegen::new().build(&program).code)
}

fn js_error(error: &oxc_diagnostics::OxcDiagnostic) -> JsError {
    let offset = error
        .labels
        .as_ref()
        .and_then(|labels| labels.first())
        .map_or(0, |label| label.offset());
    JsError {
        offset,
        message: error.message.to_string(),
    }
}

/// One replacement of `span` in the source by `text`.
struct Edit {
    span: Span,
    text: String,
}

#[derive(Default)]
struct Rewriter<'s> {
    source: &'s str,
    edits: Vec<Edit>,
    /// Statements that read imports, moved to the top of the body: ES
    /// imports are bound before any of the module's code runs, wherever
    /// they appear in it.
    hoisted: Vec<String>,
    bindings: Vec<Value>,
    imports: Vec<String>,
    /// `(exported name, JavaScript expression that reads its value)`.
    exports: Vec<(String, String)>,
    /// Modules whose exports `export * from` re-exports.
    star_exports: Vec<String>,
    reexport_count: usize,
}

fn rewrite_program(source: &str, program: &Program) -> Module {
    let mut rewriter = Rewriter {
        source,
        ..Rewriter::default()
    };
    for statement in &program.body {
        rewriter.statement(statement);
    }

    let mut code = String::with_capacity(source.len() + 80);
    // An ES module is always strict, but a Function constructor's body is
    // sloppy unless it says otherwise: without this, assigning to an
    // undeclared name would create a global instead of throwing, as it does
    // in Astro. It must come first to count as a directive.
    code.push_str("\"use strict\";\n");
    for statement in &rewriter.hoisted {
        code.push_str(statement);
        code.push('\n');
    }
    let mut cursor = 0;
    let mut edits = rewriter.edits;
    edits.sort_by_key(|edit| edit.span.start);
    for edit in edits {
        code.push_str(&source[cursor..edit.span.start as usize]);
        code.push_str(&edit.text);
        cursor = edit.span.end as usize;
    }
    code.push_str(&source[cursor..]);
    code.push_str("\nreturn ");
    code.push_str(&exports_object(&rewriter.exports, &rewriter.star_exports));
    code.push_str(";\n");

    Module {
        code,
        imports: rewriter.imports,
        exports: rewriter.exports.into_iter().map(|(name, _)| name).collect(),
        bindings: rewriter.bindings,
    }
}

/// `{ ...star, "name": local }`. Named exports come last so they win over a
/// star export of the same name, as in ES modules; `default` is never
/// re-exported by `export *`.
fn exports_object(exports: &[(String, String)], star_exports: &[String]) -> String {
    let mut parts: Vec<String> = star_exports
        .iter()
        .map(|local| format!("...(({{ default: _, ...rest }}) => rest)({local})"))
        .collect();
    parts.extend(
        exports
            .iter()
            .map(|(name, value)| format!("{}: {value}", quote(name))),
    );
    format!("{{ {} }}", parts.join(", "))
}

fn quote(text: &str) -> String {
    Value::String(text.to_string()).to_string()
}

fn binding(local: &str, imported: &str, source: &str) -> Value {
    json!({ "local": local, "imported": imported, "source": source })
}

fn export_name(name: &ModuleExportName) -> String {
    name.name().to_string()
}

impl Rewriter<'_> {
    fn import(&mut self, specifier: &str) -> String {
        if !self.imports.iter().any(|seen| seen == specifier) {
            self.imports.push(specifier.to_string());
        }
        format!("__import({})", quote(specifier))
    }

    fn replace(&mut self, span: Span, text: String) {
        self.edits.push(Edit { span, text });
    }

    /// Removes the statement at `span` and puts `text` at the top instead.
    fn hoist(&mut self, span: Span, text: String) {
        self.replace(span, String::new());
        self.hoisted.push(text);
    }

    fn next_reexport_local(&mut self) -> String {
        self.reexport_count += 1;
        format!("{REEXPORT_LOCAL}{}", self.reexport_count)
    }

    fn statement(&mut self, statement: &Statement) {
        match statement {
            Statement::ImportDeclaration(import) => {
                let source = import.source.value.as_str();
                let call = self.import(source);
                let specifiers = import
                    .specifiers
                    .as_ref()
                    .map_or(&[][..], |list| list.as_slice());
                let mut fields = Vec::new();
                let mut namespace = None;
                for specifier in specifiers {
                    match specifier {
                        ImportDeclarationSpecifier::ImportDefaultSpecifier(default) => {
                            fields.push(format!("default: {}", default.local.name));
                            self.bindings
                                .push(binding(&default.local.name, "default", source));
                        }
                        ImportDeclarationSpecifier::ImportSpecifier(named) => {
                            fields.push(format!(
                                "{}: {}",
                                quote(&export_name(&named.imported)),
                                named.local.name
                            ));
                            let imported = export_name(&named.imported);
                            self.bindings
                                .push(binding(&named.local.name, &imported, source));
                        }
                        ImportDeclarationSpecifier::ImportNamespaceSpecifier(ns) => {
                            namespace = Some(ns.local.name.to_string());
                            self.bindings.push(binding(&ns.local.name, "*", source));
                        }
                    }
                }
                // `import a, * as ns from "x"` is the only form with both.
                let text = match (namespace, fields.is_empty()) {
                    (None, true) => format!("{call};"),
                    (None, false) => format!("const {{ {} }} = {call};", fields.join(", ")),
                    (Some(ns), true) => format!("const {ns} = {call};"),
                    (Some(ns), false) => {
                        format!(
                            "const {ns} = {call}; const {{ {} }} = {ns};",
                            fields.join(", ")
                        )
                    }
                };
                self.hoist(import.span, text);
            }
            Statement::ExportNamedDeclaration(export) => {
                if let Some(declaration) = &export.declaration {
                    for name in declared_names(declaration) {
                        self.exports.push((name.clone(), name));
                    }
                    // Drop the `export` keyword; the declaration stays.
                    let keyword = Span::new(export.span.start, declaration.span().start);
                    self.replace(keyword, String::new());
                    return;
                }

                if let Some(source) = &export.source {
                    let local = self.next_reexport_local();
                    let call = self.import(&source.value);
                    for specifier in &export.specifiers {
                        let value = format!("{local}[{}]", quote(&export_name(&specifier.local)));
                        self.exports.push((export_name(&specifier.exported), value));
                    }
                    self.hoist(export.span, format!("const {local} = {call};"));
                } else {
                    for specifier in &export.specifiers {
                        self.exports.push((
                            export_name(&specifier.exported),
                            export_name(&specifier.local),
                        ));
                    }
                    self.replace(export.span, String::new());
                }
            }
            Statement::ExportDefaultDeclaration(export) => {
                let declaration = &export.declaration;
                let named = match declaration {
                    ExportDefaultDeclarationKind::FunctionDeclaration(function) => {
                        function.id.as_ref().map(|id| id.name.to_string())
                    }
                    ExportDefaultDeclarationKind::ClassDeclaration(class) => {
                        class.id.as_ref().map(|id| id.name.to_string())
                    }
                    _ => None,
                };
                match named {
                    // A named function or class keeps its declaration (and
                    // with it, function hoisting).
                    Some(name) => {
                        let keyword = Span::new(export.span.start, declaration.span().start);
                        self.replace(keyword, String::new());
                        self.exports.push(("default".to_string(), name));
                    }
                    // An expression, or an anonymous function or class: the
                    // parentheses make the latter two parse as expressions.
                    None => {
                        let value = declaration.span().source_text(self.source);
                        self.replace(export.span, format!("const {DEFAULT_LOCAL} = ({value});"));
                        self.exports
                            .push(("default".to_string(), DEFAULT_LOCAL.to_string()));
                    }
                }
            }
            Statement::ExportAllDeclaration(export) => {
                let local = self.next_reexport_local();
                let call = self.import(&export.source.value);
                match &export.exported {
                    Some(name) => self.exports.push((export_name(name), local.clone())),
                    None => self.star_exports.push(local.clone()),
                }
                self.hoist(export.span, format!("const {local} = {call};"));
            }
            _ => {}
        }
    }
}

fn declared_names(declaration: &Declaration) -> Vec<String> {
    match declaration {
        Declaration::VariableDeclaration(variables) => variables
            .declarations
            .iter()
            .flat_map(|declarator| declarator.id.get_binding_identifiers())
            .map(|id| id.name.to_string())
            .collect(),
        Declaration::FunctionDeclaration(function) => {
            function.id.iter().map(|id| id.name.to_string()).collect()
        }
        Declaration::ClassDeclaration(class) => {
            class.id.iter().map(|id| id.name.to_string()).collect()
        }
        // TypeScript declarations are removed before rewriting (see
        // `strip_types`); in plain JavaScript they do not parse.
        _ => Vec::new(),
    }
}
