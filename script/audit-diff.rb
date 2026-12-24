#!/usr/bin/env ruby
# frozen_string_literal: true

# Compares two dumps from script/audit-dump.rb and prints what reflection on a
# running Ruby cannot show: changed type aliases and interfaces, and changed
# parameter envelopes of methods. Use it with the upstream core of the RBS
# release that described a Target Ruby as OLD and a generated core as NEW:
#
#   ruby script/audit-diff.rb rbs-3.9.5.json audit-3.4.json
#
# Most lines are upstream corrections. Each one still needs a reviewer to decide
# whether it reflects an API change between the two Ruby versions (ADR-8).

require "json"

old, new = ARGV.first(2).map { |path| JSON.parse(File.read(path)) }
abort "usage: audit-diff.rb OLD_DUMP NEW_DUMP" unless old && new

{ "type_aliases" => "type alias", "interfaces" => "interface" }.each do |section, label|
  before = old.fetch(section, {})
  after = new.fetch(section, {})
  (before.keys | after.keys).sort.each do |name|
    next if before[name] == after[name]

    puts "#{label} #{name}"
    puts "  old: #{before[name].nil? ? '(absent)' : JSON.generate(before[name])}"
    puts "  new: #{after[name].nil? ? '(absent)' : JSON.generate(after[name])}"
  end
end

# The loosest call a set of overloads accepts.
def envelope(overloads)
  return nil if overloads.any? { |overload| overload["untyped"] }

  [overloads.map { |overload| overload["req"] }.min,
   overloads.any? { |overload| overload["rest"] } ? "any" : overloads.map { |overload| overload["req"] + overload["opt"] }.max,
   overloads.flat_map { |overload| overload["keyreq"] + overload["key"] }.uniq.sort,
   overloads.any? { |overload| overload["keyrest"] }]
end

before = old.fetch("modules")
after = new.fetch("modules")
(before.keys - after.keys).sort.each { |name| puts "module #{name}: only in old" }
(after.keys - before.keys).sort.each { |name| puts "module #{name}: only in new" }
(before.keys & after.keys).sort.each do |name|
  %w[instance_methods singleton_methods].each do |level|
    left = before[name][level]
    right = after[name][level]
    (left.keys | right.keys).sort.each do |method|
      a = left[method]
      b = right[method]
      next unless [a, b].compact.any? { |entry| entry["defined_in"].include?(name) }

      label = "#{name}#{level.start_with?('singleton') ? '.' : '#'}#{method}"
      if a.nil? || b.nil?
        puts "method #{label}: only in #{a ? 'old' : 'new'}"
        next
      end
      from = envelope(a["overloads"])
      to = envelope(b["overloads"])
      puts "method #{label}: #{from.inspect} -> #{to.inspect}" if from && to && from != to
    end
  end
end
