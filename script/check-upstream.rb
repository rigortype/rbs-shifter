#!/usr/bin/env ruby
# frozen_string_literal: true

# Reports what a later revision of the upstream signatures would change for the
# shift rules, before a release of it becomes Source RBS:
#
#   git clone --depth 1 https://github.com/ruby/rbs upstream-rbs
#   bundle exec ruby script/check-upstream.rb upstream-rbs/core
#
# It prints JSON. A completed report exits 0 whatever it found, because a
# difference is expected until the pin moves; only a failure to produce the
# report exits 1. Under GitHub Actions it also writes a job summary and a
# warning for each rule that no longer applies.

require "json"
require "open3"
require_relative "../lib/rbs/shifter"
require_relative "../lib/rbs/shifter/upstream_check"

def summary(report)
  lines = ["## Upstream signatures against Source RBS #{report.fetch('source_rbs')}", ""]
  lines << "Upstream revision: `#{report['upstream_revision']}`" << "" if report["upstream_revision"]
  report.fetch("targets").each do |branch, result|
    broken = result.fetch("broken_rules")
    lines << "### Target #{branch}" << ""
    lines << "- Validation: #{result.fetch('valid') ? 'passes' : "fails (#{result['validation_error']})"}"
    lines << "- Rules that no longer apply: #{broken.length}"
    broken.each { |rule| lines << "  - `#{rule.fetch('id')}`: #{rule.fetch('message')}" }
    lines << ""
  end
  declarations = report.fetch("declarations")
  %w[added removed changed].each do |kind|
    names = declarations.fetch(kind)
    lines << "### Declarations #{kind} upstream: #{names.length}" << ""
    names.each { |name| lines << "- `#{name}`" }
    lines << ""
  end
  unparsed = declarations.fetch("unparsed_files")
  lines << "Files the pinned parser cannot read: #{unparsed.join(', ')}" << "" unless unparsed.empty?
  lines.join("\n")
end

begin
  root = ARGV.fetch(0) { raise RBS::Shifter::Error, "usage: ruby script/check-upstream.rb UPSTREAM_CORE_ROOT" }
  raise RBS::Shifter::Error, "usage: ruby script/check-upstream.rb UPSTREAM_CORE_ROOT" unless ARGV.length == 1

  report = RBS::Shifter::UpstreamCheck.new(upstream_root: root).check
  revision, status = Open3.capture2e("git", "-C", root, "rev-parse", "HEAD")
  report["upstream_revision"] = revision.strip if status.success?
  puts JSON.pretty_generate(report)

  if ENV["GITHUB_STEP_SUMMARY"]
    File.write(ENV.fetch("GITHUB_STEP_SUMMARY"), summary(report) + "\n", mode: "a")
    report.fetch("targets").each do |branch, result|
      result.fetch("broken_rules").each do |rule|
        puts "::warning title=Shift rule no longer applies (#{branch})::#{rule.fetch('id')}: #{rule.fetch('message')}"
      end
    end
  end
rescue StandardError => error
  warn "upstream check failed: #{error.class}: #{error.message}"
  exit 1
end
