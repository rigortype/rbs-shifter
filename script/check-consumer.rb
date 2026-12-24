#!/usr/bin/env ruby
# frozen_string_literal: true

# Checks that Rigor analyses a project against a packaged Target Ruby core:
#
#   bundle exec ruby script/check-consumer.rb build/data 3.4
#
# Run it on Linux x86_64 under the Ruby that hosts Rigor, with `rigor` and the
# pinned Source RBS in the same bundle (ADR-17, ADR-27). Set RIGOR to another
# command if needed. It also builds every definition of the shifted core
# together with every Source RBS library. The cases cover selected rules; they
# do not establish that Rigor reports every shifted API (ADR-27 lists the
# Rigor-side gaps).

require "digest"
require "json"
require "open3"
require "pathname"
require "rbs"
require "shellwords"
require "tmpdir"

# [source line, targets that must reject it]. Other targets must accept it.
# Every line is valid on one Ruby and invalid on another, so the unshifted core
# gives the opposite answer for at least one target.
# A rule that Rigor's own core overlay overrides has no case here: the overlay
# accepts any `Range#step` argument, so the 3.3 rule has runtime evidence only.
CASES = [
  ["[1, 2].rfind { |value| value > 1 }", %w[3.3 3.4]],
  ["Math.log1p(1.0)", %w[3.3 3.4]],
  ['" x ".strip(" ")', %w[3.3 3.4]],
  ["Ractor.shareable_proc { 1 }", %w[3.3 3.4]],
  ["binding.implicit_parameters", %w[3.3 3.4]],
  ['File.stat(".").birthtime', %w[3.3 3.4]],
  ["Warning[:strict_unused_block]", %w[3.3]],
  ["[1].fetch_values(0)", %w[3.3]],
  ["Warning.categories", %w[3.3]],
  ["Ractor.main?", %w[3.3]],
  ['"a".append_as_bytes("b")', %w[3.3]],
  ["Thread.each_caller_location(1) { |location| location }", %w[3.3]],
  ["Ractor.yield(1)", []],
  ["Ractor.new { 1 }.take", []],
  ["Ractor.new { 1 }.close_incoming", []],
  ["Ractor.receive_if { |message| message }", []],
  ["RubyVM::RJIT.enabled?", []],
  ["ObjectSpace._id2ref(1.object_id)", []]
].freeze
# The unshifted core accepts these lines and rejects all the others.
DEFAULT_ACCEPTS = (0..11).to_a.freeze
# Diagnostics that show a signature was consulted.
RULES = %w[call.undefined-method call.wrong-arity call.argument-type-mismatch].freeze

def analyse(rigor, target_ruby, core_root)
  Dir.mktmpdir("rbs-shifter-consumer") do |directory|
    project = Pathname(directory)
    project.join("lib").mkpath
    project.join("lib/cases.rb").write(CASES.map(&:first).join("\n") + "\n")
    config = { "target_ruby" => target_ruby, "paths" => ["lib"] }
    config["core_root"] = core_root.to_s if core_root
    project.join(".rigor.yml").write(JSON.generate(config))
    output, errors, = Open3.capture3(*rigor, "check", "--format=json", chdir: directory)
    report = JSON.parse(output)
    lines = report.fetch("diagnostics").select { |item| RULES.include?(item["rule"]) }.group_by { |item| item.fetch("line") }
    [lines, errors.scan(/RBS definition build failed for `([^`]+)`/).flatten.uniq]
  end
end

def build_failures(core_root)
  loader = core_root ? RBS::EnvironmentLoader.new(core_root: core_root) : RBS::EnvironmentLoader.new
  RBS::Repository::DEFAULT_STDLIB_ROOT.children.select(&:directory?).each { |path| loader.add(library: path.basename.to_s, version: nil) }
  environment = RBS::Environment.from_loader(loader).resolve_type_names
  builder = RBS::DefinitionBuilder.new(env: environment)
  environment.class_decls.keys.select do |name|
    builder.build_instance(name)
    builder.build_singleton(name)
    false
  rescue RBS::BaseError
    true
  end.map { |name| name.to_s.delete_prefix("::") }
end

begin
  raise "usage: ruby script/check-consumer.rb ROOT BRANCH" unless ARGV.length == 2
  root = Pathname(ARGV.fetch(0)).realpath
  branch = ARGV.fetch(1)
  manifest_text = root.join("manifest.json").read
  manifest = JSON.parse(manifest_text)
  target = manifest.fetch("targets").fetch(branch)
  rules_text = Pathname(__dir__).join("../rules/core.json").read
  raise "manifest does not match bundled rules" unless manifest.fetch("rules_revision") == Digest::SHA256.hexdigest(rules_text)
  raise "loaded RBS #{RBS::VERSION} is not Source RBS #{manifest.fetch('source_rbs')}" unless RBS::VERSION == manifest.fetch("source_rbs")
  raise "unsupported platform #{RUBY_PLATFORM}" unless /\Ax86_64-linux(?:-|\z)/.match?(RUBY_PLATFORM)

  rigor = Shellwords.split(ENV.fetch("RIGOR", "rigor"))
  version, status = Open3.capture2(*rigor, "--version")
  raise "cannot run #{rigor.join(' ')}" unless status.success?

  shifted, failed = analyse(rigor, target.fetch("ruby_version"), root.join(target.fetch("core")))
  default, default_failed = analyse(rigor, target.fetch("ruby_version"), nil)
  results = CASES.each_with_index.map do |(source, rejecting), index|
    expected = rejecting.include?(branch) ? "reject" : "accept"
    actual = shifted.key?(index + 1) ? "reject" : "accept"
    entry = { "source" => source, "expected" => expected, "actual" => actual, "passed" => expected == actual }
    entry["default_core"] = default.key?(index + 1) ? "reject" : "accept"
    entry["passed"] &&= entry["default_core"] == (DEFAULT_ACCEPTS.include?(index) ? "accept" : "reject")
    entry
  end
  results.reject { |entry| entry["passed"] }.each do |entry|
    warn "#{entry['source']}: expected #{entry['expected']}, got #{entry['actual']} (unshifted core: #{entry['default_core']})"
  end
  # Rigor reports a build failure only for a class the analysed code demands,
  # so build every definition with every Source RBS library as well.
  library_failures = build_failures(root.join(target.fetch("core"))) - build_failures(nil)
  failed |= library_failures
  warn "RBS definitions failed to build with the shifted core: #{failed.join(', ')}" unless failed.empty?
  passed = results.all? { |entry| entry["passed"] } && failed.empty?
  puts JSON.pretty_generate({
    "manifest_sha256" => Digest::SHA256.hexdigest(manifest_text), "target" => branch,
    "ruby_version" => target.fetch("ruby_version"), "platform" => "x86_64-linux",
    "rigor" => version.strip, "rigor_ruby" => RUBY_VERSION, "rbs" => RBS::VERSION,
    "cases" => results, "definition_build_failures" => failed,
    "default_core_definition_build_failures" => default_failed, "consumer" => passed
  })
  exit(passed ? 0 : 1)
rescue StandardError => error
  warn "consumer check failed: #{error.class}: #{error.message}"
  exit 1
end
