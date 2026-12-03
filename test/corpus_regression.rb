# frozen_string_literal: true

# Parses and renders a large body of real Astro content, as a regression net
# for Sätteri upgrades: the gem pins a pre-1.0 engine, so "still parses
# everything the ecosystem actually writes" is the property worth guarding.
#
# The corpus is fetched rather than vendored (thousands of files from other
# projects do not belong in a gem), which is why this lives outside the
# default test run. Use `rake test:corpus`.

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

require "andromeda_cms"
require "json"

CORPUS_DIR = ENV.fetch("ANDROMEDA_CORPUS", File.expand_path("corpus_large", __dir__))

abort "no corpus at #{CORPUS_DIR} -- run test/fetch_corpus.sh first" unless Dir.exist?(CORPUS_DIR)

files = Dir["#{CORPUS_DIR}/**/*.{md,mdx}"].sort
abort "no content found under #{CORPUS_DIR}" if files.empty?

# Files that fail for a known reason, by name, with the error they fail with.
# Each is counted when it fails as expected, and is itself a failure when it
# renders, so the list cannot go stale.
EXPECTED_FAILURES = {
  # Starlight's aside directive `:::tip{icon="heart"}` needs its remark
  # plugin, which Andromeda does not have. Without it MDX reads
  # `{icon="heart"}` as an expression assigning an undeclared name, which
  # throws in strict mode, as it does in Astro without the plugin.
  "withastro_starlight__docs_src_content_docs_de_guides_authoring-content.mdx" => /ReferenceError: icon is not defined/
}.freeze

# Components are not the subject here; every tag resolves to the same stand-in
# so a missing partial cannot mask a parser regression.
stub_components = Class.new do
  def render(name, _attributes, children_html, _node) = "<div data-component=\"#{name}\">#{children_html}</div>"
  def evaluate_expression(*) = ""
end.new

failures = []
started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

files.each do |path|
  source = File.read(path)
  _data, body = Andromeda::Frontmatter.parse(source, path: path)
  tree = Andromeda::Parser.parse(body, mdx: path.end_with?(".mdx"), path: path)
  html = Andromeda::Renderer.new(components: stub_components).render(tree).html
  failures << "#{path}: rendered empty" if html.strip.empty? && body.strip.length > 40
rescue StandardError => e
  failures << "#{path}: #{e.class}: #{e.message.lines.first.to_s.strip}"
end

elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
puts format("corpus: %d files in %.1fs (%.2f ms/file)", files.size, elapsed, elapsed * 1000 / files.size)

# MDX also runs as JavaScript when a runtime is installed (mini_racer, or
# Node). The corpus holds each file without the project around it, so an
# import of a file it does not have is expected and skipped; anything else
# that fails to compile or run is a regression.
script_runtime = Andromeda::Script.runtime
if script_runtime
  script_components = Class.new do
    def render_call(name, _props, content, _slots) = "<div data-component=\"#{name}\">#{content}</div>"
  end
  Andromeda.config.project_root = CORPUS_DIR
  mdx_files = files.select { |path| path.end_with?(".mdx") }
  skipped = 0
  expected_failures = 0
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  mdx_files.each do |path|
    data, body = Andromeda::Frontmatter.parse(File.read(path), path: path)
    Andromeda::Script::Document.new(
      source: body, path: path, frontmatter: data, content_root: File.dirname(path),
      image_resolver: ->(url, _node) { url }, components: ->(_imports) { script_components.new }
    ).render(script_runtime)
    expected = EXPECTED_FAILURES[File.basename(path)]
    failures << "#{path} (#{script_runtime.name}): expected to fail with #{expected.source}, but rendered" if expected
  rescue StandardError => e
    next skipped += 1 if e.is_a?(Andromeda::JavaScriptError) && e.message.include?("cannot import")

    message = e.message.lines.first.to_s.strip
    expected = EXPECTED_FAILURES[File.basename(path)]
    next expected_failures += 1 if expected && message.match?(expected)

    failures << "#{path} (#{script_runtime.name}): #{e.class}: #{message}"
  end
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  puts format("corpus: %d MDX files run on %s in %.1fs (%.2f ms/file), %d skipped for a missing import, " \
              "%d failed as expected",
              mdx_files.size, script_runtime.name, elapsed, elapsed * 1000 / mdx_files.size, skipped, expected_failures)
  Andromeda::Script.reset!
end

if failures.empty?
  puts "corpus: no failures"
else
  failures.first(40).each { |failure| warn failure }
  abort "corpus: #{failures.size} of #{files.size} files failed"
end
