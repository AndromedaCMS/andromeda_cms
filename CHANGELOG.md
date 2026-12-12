# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.12.1] - 2026-12-12

### Fixed

- Renaming or moving a file kept showing the old page in development when
  its contents and id stayed the same: an `.md` renamed to `.mdx` was still
  shown as Markdown, and relative images still pointed at the old
  directory. The stored page is now reused only while the file is at the
  same path.
- A dynamic tag name in MDX, as in `export const Tag = "!--"` followed by
  `<Tag>`, was written into the page as it was, producing broken markup.
  The name is now validated as in Astro: text after a valid name is dropped
  and a name that cannot be an element raises "Invalid element name".

## [0.12.0] - 2026-12-04

### Added

- `Entry#raw_frontmatter` holds the frontmatter as written, before the
  schema coerced it, for an entry the Loader built. MDX's `frontmatter`
  comes from it instead of reading the source file a second time.

### Changed

- `andromeda:build` writes a collection's `_index.json` once, after its
  last entry, instead of rewriting it for every entry. The time a build
  takes now grows with the number of entries rather than with its square:
  on 1,110 files it went from 8.9s to 4.3s without a JavaScript runtime and
  from 11.6s to 6.4s with mini_racer. A partial that reads the collection
  being built through `index` sees the previous build's index until the
  collection finishes.
- The component partials are scanned once per build for the render key,
  not once per entry.
- The release workflow uses `actions/upload-artifact@v6`,
  `actions/download-artifact@v7` and
  `rubygems/configure-rubygems-credentials@v2.2.0`, which run on Node 24.

### Fixed

- A JSON or image import in MDX rendered without a collection's base
  directory is checked against the entry's own directory. It used to be
  checked against the imported file's directory, so a `../` chain out of
  the project was reported as missing instead of refused.

## [0.11.0] - 2026-12-03

### Added

- `andromeda:import_astro` lists every `import` and `export` statement in
  the copied MDX under "Code that runs at build time", marking `?raw`
  imports and paths from the project root. That code runs when an entry is
  converted, so read the list before building a theme you did not write.
  The README's "Migrating from Astro" now says how imported content is
  trusted.

### Changed

- **Imports, Markdown images and `image()` attributes can no longer reach
  files under `config/`, dotfiles such as `.env`, or `.key` files**, and
  a symlink is followed before deciding whether a file is inside the
  project. Content that referred to such a file now fails to build with a
  "private file" error.
- **A Markdown image or an `image()` attribute must be a `.png`, `.jpg`,
  `.jpeg`, `.gif`, `.webp`, `.avif` or `.svg` file**, as an imported image
  already had to be. Any other file next to the content used to be copied
  into the public assets.
- **Imported JavaScript and MDX run in strict mode**, as ES modules do in
  Astro. Assigning to an undeclared name now throws instead of creating a
  global.
- **A collection's pattern only matches files whose real path is inside
  its base directory.** `{..}` in a pattern, or a symlink pointing out of
  the collection, used to pull in files from elsewhere; this applies to
  loading, to the development reload check and to `andromeda:fix`.
- **An entry whose id is `_index` is an error**, as a duplicate id is. It
  used to overwrite the collection's index and fail the build.
- `andromeda:import_astro` replaces a pattern that spells `..` with brace
  or bracket syntax, and copies from `src/assets` only images, fonts, CSS,
  audio, video and PDF files. Anything else, such as a `.css.erb` that
  Sprockets would run, is listed in the report instead.
- The Node runtime starts with only `PATH`, `HOME`, `TMPDIR`, `TZ`, `LANG`,
  `LC_ALL` and `LC_CTYPE` from the environment. MDX cannot see `process`,
  so this changes nothing for it; code that reaches out of Node's `vm`
  context no longer finds secrets such as `RAILS_MASTER_KEY` there.
- `andromeda:build` lists an exception raised by a partial (a
  `NoMethodError`, say) with the other problems, with the file and line in
  the application where it was raised, instead of stopping at the first
  file. In development it is still raised.
- An attribute written in MDX may not start with `data-andromeda-`; those
  names mark headings, code blocks and images for the JavaScript path.

### Fixed

- Content that is not valid UTF-8, a `!ruby/...` tag, an undefined alias,
  YAML nested more than 100 levels, or a slug with a control character is
  reported as a problem with that file. Each used to end the build with an
  exception that did not name the file.
- `{true}` and `{false}` on an HTML element render as in Astro when MDX
  goes through the Ruby renderer: `aria-hidden={true}` is
  `aria-hidden="true"`, and a boolean attribute such as `hidden` is written
  bare or left out. `true` used to give an empty value, and `false` dropped
  the attribute.
- A footnote label is percent-encoded and escaped in its ids and links, so
  a quote in it no longer breaks the attribute.
- Link URLs are percent-encoded the same way whatever matched before. The
  character class read part of itself as an interpolated variable, so the
  result depended on the previous regexp match and could raise
  `RegexpError`, and a quote was left unencoded.
- An author's `data-andromeda-code` attribute no longer replaces the
  element with a highlighted code block.
- `andromeda:fix` renames only top-level frontmatter keys: lines inside a
  multi-line YAML string and keys of a TOML table are left alone.
- Rails' view annotations (`<!-- BEGIN ... -->`) are removed from a
  partial's output instead of being switched off while it renders. The
  switch did not reach a partial Rails had already compiled with them, and
  turned them off for other threads.
- After an interrupted render (a `Rack::Timeout`, say), the Node runtime
  restarts instead of handing the stale answer to the next file.
- A forked process closes the pipes to its parent's Node instead of
  leaking them.
- A Hash in frontmatter with a `__type` key is stored and read back as the
  same Hash. It used to come back as a reference or an image.
- `config.components_path` may end with `/`. It used to make every
  component import fail.

## [0.10.0] - 2026-12-03

### Added

- MDX runs as JavaScript, as it does in Astro, when a JavaScript runtime is
  available: the mini_racer gem in the application's bundle, or Node 18+ on
  the `PATH`. Expressions, `export const`/`export function`, top-level
  `await`, and imports of `.js`, `.ts`, `.json` (default and named),
  images and any file with `?raw` all work. Components are still rendered
  as Rails partials, with the evaluated props. Each file runs in a fresh
  context with a 10-second limit. See "JavaScript in MDX" in the README.
- `config.js_runtime` (`:auto`, `:mini_racer`, `:node` or `:none`) picks
  the runtime, and `config.node_path` the Node executable. A runtime that
  is pinned but not available raises `Andromeda::ConfigurationError`.
- `Andromeda::JavaScriptError` is raised for MDX whose JavaScript fails,
  times out, or imports something that cannot be resolved, with the
  file's path in the message.

### Changed

- **With mini_racer or Node available, MDX now goes through the JavaScript
  path by default, and its HTML can differ from before**: values render
  as Astro renders them, `$...$` stays text as in Astro's MDX, an element
  with `slot="..."` keeps its own tag in the slot, and expressions the Ruby
  renderer rejected now run. Set `config.js_runtime = :none` to keep the
  Ruby renderer. Markdown (`.md`) is unaffected.
- Sätteri is updated to satteri-ast 0.6 and satteri-arena 0.4. Parsing is
  unchanged on the 370-file corpus.

### Fixed

- A heading's id includes the text of inline code in it, as in Astro:
  `` ## `create()` `` gets `id="create"`. Inline code used to be left out,
  which could leave the id empty.
- A void element written in MDX, such as `<br />`, renders self-closed.
  It used to render as `<br></br>`, which browsers read as two line breaks.
- Link URLs are percent-encoded as Astro writes them, so `[x](#diseño)`
  links to `#dise%C3%B1o`.
- A list is loose, with every item's text in `<p>`, when any one of its
  items contains a blank line, as in Astro. Only the list's own flag used
  to count.

## [0.9.0] - 2026-12-02

### Added

- An MDX expression can read a JSON file imported by a default import, as
  Astro allows: after `import data from "./data.json"`, `{data.name}` works
  in body text, in an HTML attribute and in a component prop. The import
  must be a relative path that stays inside the project, and a missing or
  invalid file raises `Andromeda::Components::InvalidDataImportError`.
  A named import from a JSON file is still unsupported.
- A template literal without a `${...}` substitution is evaluated as a
  string, so `` {`const a = {x:1}`} `` no longer raises.

### Changed

- An expression in an HTML element's attribute, such as
  `<a href={frontmatter.url}>`, is now evaluated like one in body text:
  literals and `frontmatter.x` give their value, and anything else raises
  `UnsupportedExpressionError`. It used to output the expression's source,
  such as `href="frontmatter.url"`. **Content that relied on this now fails
  to build.**
- A spread attribute (`{...props}`) on a component or an HTML element now
  raises `UnsupportedExpressionError`. It used to be dropped, so the
  component rendered without those props. **Content that uses one now
  fails to build.**

### Fixed

- A string expression directly inside `<script>` or `<style>` is output
  without HTML escaping, as Astro does. `<` and `'` used to be escaped,
  which broke the script.
- `{false}`, `{null}` and `{undefined}` render nothing, as in Astro. They
  used to raise `UnsupportedExpressionError`, and `enabled={false}` on a
  component did too.
- An array expression renders its elements one after another, as in Astro
  (`{["a", "b"]}` gives `ab`), instead of Ruby's `["a", "b"]`.
- A heading made of an expression, such as `# {frontmatter.title}`, gets
  its id and `headings` text from the evaluated value. The id used to be
  empty.

## [0.8.1] - 2026-11-21

### Changed

- Supports tomlrb 3.0. The `tomlrb` dependency is now `>= 2.0, < 4`
  instead of the `~> 2.0` pin added in 0.6.3, so applications on Ruby 3.3
  or later can move to tomlrb 3.0; Ruby 3.2 keeps resolving to 2.x, which
  stays supported. Syntax errors in TOML (`+++`) frontmatter still report
  the file, line and column. Under tomlrb 3.0, an error that tomlrb reports
  without a position, such as a duplicate key, points at the start of the
  frontmatter.

## [0.8.0] - 2026-11-14

### Changed

- An MDX `import` now resolves only to a partial inside the components
  directory (`Andromeda.config.components_path`). An import that points
  anywhere else under `app/views`, such as a layout partial, is ignored and
  the component falls back to its conventional partial, as an import that
  does not resolve already did. Imported content could otherwise render
  any partial in the application.
- `rails g andromeda:import_astro` skips a collection whose name cannot
  become a valid Ruby class, such as a `src/content/blog-posts` directory or
  `const BEGIN = defineCollection(...)`, and lists it in the report. These
  used to produce an entry class that failed to load.

### Fixed

- Security: `rails g andromeda:import_astro` no longer writes text from the
  imported project into the generated entry classes as Ruby code. A
  malicious Astro project could put code in a `.default(...)` value, a glob
  `pattern`, a `reference(...)` name, a quoted field name or a schema
  comment, and it ran every time the application loaded the class. Defaults
  are now parsed into Ruby values, every imported value is written with
  `inspect`, and text placed in comments is kept on one line. A default that
  cannot be carried over is now noted in the class instead of silently
  dropped.
- Security: `rails g andromeda:import_astro` copies only files that are
  inside the Astro project. A `glob({ base: ... })` pointing elsewhere (such
  as `~/.ssh`) or a symlink to a file outside the project used to copy that
  file into the application. A glob `pattern` that leaves the collection
  directory is replaced with the default pattern.
- `rails g andromeda:import_astro` generates a partial stub for every
  component an MDX file uses, not only the first one, and none for
  lowercase HTML tags.
- `rails g andromeda:import_astro` no longer stops partway through on an
  invalid component name, a content file that is not valid UTF-8, or a
  malformed generated JSON Schema. A `content.config.ts` that is not valid
  UTF-8 stops the import before anything is written.
- `rails g andromeda:import_astro` no longer gives a collection the
  schema of another collection whose name starts with the same text (`blog`
  and `blogPosts`), and parses a config with many collections in linear
  time.
- Renaming frontmatter keys (`andromeda:fix` and the Astro import) no longer
  corrupts a file whose frontmatter contains backslash sequences such as
  `\0` or `\&`.
- `rails g andromeda:component` turns a prop that is not a valid Ruby local
  name (such as `class`, `a:b` or `content`) into a TODO comment instead of
  writing a partial that fails to compile.

## [0.7.1] - 2026-11-08

### Changed

- The gem no longer restricts `json` to `< 3`, so applications can use
  json 3. The bound worked around Rails 8.1 failing to decrypt session
  cookies under json 3, which no longer happens: with json 3.1.0 the test
  suite passes on Rails 8.0.5.1 and 8.1.4.1, and session cookies are
  written and read back correctly on Rails 8.1.4.1.

### Removed

- The README's Troubleshooting entry, which recommended pinning `json` to
  2.x, is gone.

## [0.7.0] - 2026-10-16

### Changed

- YAML frontmatter is now read the way Astro 7.3.6 and later read it. Astro
  replaced js-yaml with the `yaml` package (core schema, timestamps, merge
  keys), and Andromeda follows. Plain scalars that only YAML 1.1 or Psych
  treat as numbers are now strings, as they are in Astro: values with
  underscores (`1_000`, `0x1_F`), the `0b` prefix, and signed hexadecimal
  or octal (`-0x1F`). Numbers in the core schema are unchanged, including
  `010` (10), `0o17`, `0x1F` and `1e3`.
- A mapping that repeats a key now raises `Andromeda::SyntaxError` at the
  second key, with its line and column, as Astro does. It used to keep the
  last value silently. Keys are compared after resolution, so `1` and `01`
  collide while `1` and `"1"` do not; repeated `<<` merge keys are allowed.
  Content that repeats a key will fail to build until the duplicate is
  removed.

## [0.6.3] - 2026-10-16

### Fixed

- `andromeda:import_astro` no longer silently mishandles a `glob()` `pattern`
  it cannot carry over. An array pattern is reduced to its first
  non-exclusion element (it used to take the first string, even a `!`
  exclusion), and a note in the report's "Needs a human" section plus a
  `# TODO` above the generated `collection` line name what was lost:
  exclusions that are not applied (those files are still copied and
  loaded) and extra patterns that were dropped (those files are copied but
  not loaded). An extglob pattern such as `!(drafts)/**/*.md`, which Ruby's
  glob cannot match, is flagged the same way instead of leaving the
  collection empty.
- The gem now requires `tomlrb ~> 2.0`. tomlrb 3.0 removed
  `Tomlrb::Scanner`, which TOML frontmatter parsing uses to report the line
  of a syntax error, so on Ruby 3.3 and later a fresh install picked up 3.0
  and every TOML frontmatter raised `NameError`.

## [0.6.2] - 2026-10-09

### Fixed

- `assets:precompile` no longer leaves out `tailwind.css` when an
  application partial rendered during `andromeda:build` calls `image_tag` or
  `asset_path`. Propshaft caches its file list on the first lookup, so a
  fresh build (an empty `app/assets/builds/`) shipped without the files
  written afterwards and every page raised `Propshaft::MissingAssetError`.
  `andromeda:build` now discards that cache when it finishes, whether or not
  the build succeeds.

## [0.6.1] - 2026-10-09

### Fixed

- `assets:precompile` no longer leaves out files written after
  `andromeda:build`, such as `tailwind.css` from `tailwindcss:build`.
  Checking a bare image path asked Propshaft's load path, which caches its
  file list on the first lookup, so a fresh build (an empty
  `app/assets/builds/`) shipped without them and every page raised
  `Propshaft::MissingAssetError`. The check now looks at the files directly.

## [0.6.0] - 2026-10-08

### Added

- `Entry.replace_entries(list)` swaps a collection's entries in tests without
  depending on internal cache variables; `reload!` restores the real ones.

### Fixed

- The gem now requires `json < 3`, so `bundle update` no longer pulls in a
  version that breaks session cookie decryption on Rails 8.1. The `Gemfile`
  pin from the README is no longer needed.

## [0.5.0] - 2026-10-07

### Changed

- `andromeda_content` now wraps the entry body in an `<andromeda-content>`
  element, so the body can be targeted from CSS. Browsers treat an unknown
  element as inline, so add `andromeda-content { display: block; }` to your
  stylesheet. Markup that selected the body's direct children from the
  parent element needs updating. Inside a component rendered during
  `andromeda:build` the wrapper is left out, so an embedded entry is not
  wrapped twice.

## [0.4.2] - 2026-09-30

### Fixed

- In development, a file added or edited under `app/content/` now shows up
  without restarting the server. `Entry` used to keep the list it loaded
  first, so a new file returned 404 and an edited one kept its old content.
  The list is now reloaded when the paths, mtimes or sizes of the collection's
  source files change; production is unchanged.

## [0.4.1] - 2026-09-29

### Fixed

- `image_tag andromeda_image_url(src)` in a component no longer fails
  `andromeda:build` with `Propshaft::MissingAssetError`. While converting,
  the asset helpers (`image_tag`, `asset_path`, `asset_url`...) pass an asset
  marker through untouched, so `andromeda_content` resolves it when the page
  is served.

## [0.4.0] - 2026-09-29

### Added

- An image imported in MDX (`import photo from './photo.png'`) can be passed
  to a component as a prop (`<Figure src={photo} />`). It is published like
  an `image` attribute, and the partial receives an `Andromeda::Image`.
- `rails g andromeda:component` writes a strict locals declaration that
  includes `content: nil`, since `content` is passed even to a self-closing
  tag.

### Fixed

- A component that queries entries (`Content::Post.find(slug)`) during
  `andromeda:build` in production reads source files instead of the
  previous build's `_index.json`, so an entry not converted yet is found.
- `andromeda_image_url` called inside a component while converting returns
  an asset marker instead of a URL without a digest, which 404'd in
  production. `andromeda_content` leaves markers in place there too.
- A component that renders another entry's HTML during `andromeda:build`
  converts that entry on the spot when it has not been converted yet,
  instead of raising `Andromeda::BuildMissing`. Entries whose components
  render each other fail with a "circular conversion" error.
- An `Andromeda::Error` raised inside a component partial (such as
  `EntryNotFound` from `find`) is no longer wrapped in
  `ActionView::Template::Error`, so the build lists it with the other
  problems instead of aborting with a stack trace.

## [0.3.0] - 2026-09-29

### Added

- `offset(count)` on `Andromeda::Relation` and on `Andromeda::Entry`
  subclasses skips the first `count` entries, so `offset(10).limit(10)`
  pages through a listing without leaving the relation.

## [0.2.0] - 2026-09-29

### Changed

- The reader for an `:array` attribute declared `of: :reference` now resolves
  each element to its entry, the way a single `:reference` reader already
  did: `post.tags` returns the tag entries, in frontmatter order, and raises
  `Andromeda::EntryNotFound` for an id with no entry. It used to return the
  `Andromeda::Reference` pointers, which are still in `post.data[:tags]`.
- `andromeda:build` and `andromeda:check` now fail on content that used to
  pass and then broke when served. Run `andromeda:check` before upgrading a
  deploy to see what needs fixing:
  - a `:reference`, alone or in an array, whose id has no entry in the target
    collection, or that names a collection nobody registered;
  - an image in the body written as a bare path (`blog/posts/x.png`) that
    Propshaft's load path cannot find. These used to fall back to a plain
    `/assets/...` URL and 404 in production. Without Propshaft the path is
    still used as written.
- Declaring `:array` with `of: :reference` and no `collection:`, or with
  `of: :enum` and no `values:`, now raises `ArgumentError` at definition time.

### Fixed

- An `:array` of `:reference` built its elements without the declared
  `collection:`, so each `Andromeda::Reference` had a `nil` collection. The
  first process worked; the next one to read `.andromeda/` failed with
  `NoMethodError: undefined method 'to_sym' for nil`. `of: :enum` lost its
  `values:` the same way and raised `NoMethodError` on any value.
- An image in the body written as `./` or `../` with no file behind it was
  treated as an asset pipeline path and rendered as a broken `/assets/./...`
  URL. It now fails the build, as the documentation says, and so does a
  relative path that leaves the project.
- `andromeda:install` appended its ignore lines to the last line of a
  `.gitignore` or `.dockerignore` that did not end with a newline, breaking
  both that entry and `/.andromeda/`.

## [0.1.2] - 2026-09-27

### Fixed

- `Entry#body` returned `nil` in production. Entries there are read from the
  built index, which leaves bodies out, so anything using the raw Markdown --
  a reading-time estimate, a Markdown export -- failed with `NoMethodError`.
  The build now stores each entry's body in its own file (not the index), and
  `Entry#body` reads it from there when needed, the same way `html` works.
  Existing builds pick this up on the next `andromeda:build`.

## [0.1.1] - 2026-09-27

### Fixed

- `andromeda:build` failed with `Andromeda::BuildMissing` when run in
  production mode on a clean checkout -- which is exactly how
  `assets:precompile` runs in a Docker build -- because it listed entries from
  the built index instead of the source files. On a production machine that
  already had a build, the same path would have rewritten every page with an
  empty body. Builds now always read the source files.

## [0.1.0] - 2026-09-27

### Added

- Astro-compatible content collections: entry classes with a schema DSL, an
  Astro-compatible id scheme, and queries (`all`/`find`/`where`/`order`/scopes).
- Markdown and MDX conversion through Sätteri, the engine Astro 7 uses by
  default, with GFM, smart punctuation, github-slugger heading ids and Rouge
  syntax highlighting.
- MDX components rendered as Rails partials, including props, children and
  named slots.
- Frontmatter parsing with Astro-compatible semantics: YAML 1.2 scalars, TOML
  (`+++`), and line numbers preserved for error messages.
- Build pipeline: `andromeda:build` (hooked into `assets:precompile`),
  `andromeda:check`, `andromeda:fix` and `andromeda:clobber`, writing to
  `.andromeda/`; on-demand conversion in development.
- Images referenced from content published through the asset pipeline.
- View helpers: `andromeda_content`, `andromeda_toc`, `andromeda_meta_tags`,
  `andromeda_image_url`.
- Generators: `andromeda:install`, `andromeda:collection`,
  `andromeda:component` and `andromeda:import_astro`.

[0.12.1]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.12.1
[0.12.0]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.12.0
[0.11.0]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.11.0
[0.10.0]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.10.0
[0.9.0]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.9.0
[0.8.1]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.8.1
[0.8.0]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.8.0
[0.7.1]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.7.1
[0.7.0]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.7.0
[0.6.3]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.6.3
[0.6.2]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.6.2
[0.6.1]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.6.1
[0.6.0]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.6.0
[0.5.0]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.5.0
[0.4.2]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.4.2
[0.4.1]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.4.1
[0.4.0]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.4.0
[0.3.0]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.3.0
[0.2.0]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.2.0
[0.1.2]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.1.2
[0.1.1]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.1.1
[0.1.0]: https://github.com/AndromedaCMS/andromeda_cms/releases/tag/v0.1.0
