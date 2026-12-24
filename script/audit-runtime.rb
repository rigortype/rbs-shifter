#!/usr/bin/env ruby
# frozen_string_literal: true

# Compares a signature dump from script/audit-dump.rb with the running Ruby by
# reflection and prints one JSON finding per line. It needs no gems, so it runs
# on a bare Target Ruby:
#
#   ruby script/audit-runtime.rb audit-3.4.json > findings-3.4.jsonl
#
# Findings are candidates for the coverage review (ADR-8), not shift rules.
# Subtract the findings of the Source Ruby against the unshifted Source RBS to
# separate target differences from upstream inaccuracies. Only an identical
# finding is subtracted, so a mismatch that differs in detail stays visible:
#
#   ruby script/audit-runtime.rb --subtract findings-source.jsonl audit-3.4.json
#
# Reflection cannot see the parameters of methods implemented in C with a
# variable arity, return types, behaviour, type aliases, or interfaces. It also
# skips constants that are still autoloaded. Review those with
# script/audit-diff.rb and against every section of NEWS.

require "json"

$VERBOSE = nil
Warning[:deprecated] = false

subtract = []
if ARGV.first == "--subtract"
  ARGV.shift
  subtract = File.readlines(ARGV.shift).map { |line| JSON.parse(line) }
end
dump = JSON.parse(File.read(ARGV.fetch(0) { abort "usage: audit-runtime.rb [--subtract FINDINGS] DUMP" }))

# Signature-only helpers that never exist at runtime.
SKIPPED = /\A::(RBS|Rbs)(::|\z)|::_[A-Z]/.freeze

findings = []
report = lambda do |kind, owner, name = nil, note = nil|
  findings << { "kind" => kind, "owner" => owner, "name" => name, "note" => note }.compact
end

def resolve(name)
  name.split("::").drop(1).inject(Object) do |scope, part|
    return [:missing] unless scope.is_a?(Module) && scope.const_defined?(part, false)
    return [:autoload, scope.autoload?(part, false)] if scope.autoload?(part, false)

    scope.const_get(part, false)
  end.then { |value| [:ok, value] }
rescue NameError, LoadError => error
  [:missing, error.message]
end

def ranges(parameters)
  kinds = parameters.map(&:first)
  required = kinds.count(:req)
  maximum = kinds.include?(:rest) ? Float::INFINITY : required + kinds.count(:opt)
  [required, maximum]
end

def check_shape(overload, method)
  return [] if overload["untyped"]

  parameters = method.parameters
  kinds = parameters.map(&:first)
  # A C function with a variable arity reports only [[:rest]] and tells nothing.
  return [] if kinds == [:rest] && method.source_location.nil?

  minimum, maximum = ranges(parameters)
  runtime_keys = kinds.include?(:key) || kinds.include?(:keyreq) || kinds.include?(:keyrest)
  low = overload["req"]
  high = overload["rest"] ? Float::INFINITY : overload["req"] + overload["opt"]
  keywords = overload["keyreq"] + overload["key"]
  unless runtime_keys
    # Keywords reach a method without keyword parameters as a trailing hash.
    low += 1 unless overload["keyreq"].empty?
    high += 1 unless keywords.empty? && !overload["keyrest"]
  end
  problems = []
  problems << "positionals #{low}..#{high} outside runtime #{minimum}..#{maximum}" if low < minimum || high > maximum
  if runtime_keys && !kinds.include?(:keyrest)
    names = parameters.select { |kind, _| %i[key keyreq].include?(kind) }.map { |_, name| name.to_s }
    unknown = keywords - names
    problems << "unknown keywords #{unknown.join(',')}" unless unknown.empty?
    problems << "keyword splat without runtime keyrest" if overload["keyrest"] && names.empty?
    missing = names - keywords
    problems << "keywords not in signature #{missing.join(',')}" unless missing.empty? || overload["keyrest"]
    required = parameters.select { |kind, _| kind == :keyreq }.map { |_, name| name.to_s } - overload["keyreq"]
    problems << "runtime requires keywords #{required.join(',')}" unless required.empty?
  end
  problems
end

def own_methods(target)
  target.instance_methods(false) | target.private_instance_methods(false) | target.protected_instance_methods(false)
end

def visibility(target, name)
  return "public" if target.public_method_defined?(name)
  return "private" if target.private_method_defined?(name)

  "protected" if target.protected_method_defined?(name)
end

modules = dump.fetch("modules")
runtime = {}
modules.each do |name, entry|
  next if SKIPPED.match?(name)

  status, value = resolve(name)
  if status != :ok
    report.call(status == :autoload ? "autoloaded_module" : "missing_module", name, nil, value)
    next
  end
  unless value.is_a?(Module)
    report.call("not_a_module", name, nil, value.class.name)
    next
  end
  runtime[name] = value
  actual_kind = value.is_a?(Class) ? "class" : "module"
  report.call("kind", name, nil, "signature #{entry['kind']}, runtime #{actual_kind}") unless actual_kind == entry["kind"]
  if value.is_a?(Class) && entry["kind"] == "class"
    actual = value.superclass && "::#{value.superclass.name}"
    expected = entry["superclass"] || (name == "::BasicObject" ? nil : "::Object")
    expected = dump.fetch("aliases").fetch(expected, expected) if expected
    report.call("superclass", name, nil, "signature #{expected.inspect}, runtime #{actual.inspect}") unless actual == expected
  end
  {
    "included" => value.ancestors - [value],
    "extended" => value.singleton_class.ancestors
  }.each do |relation, ancestors|
    entry.fetch(relation).each do |mixin|
      next if SKIPPED.match?(mixin)

      status, mod = resolve(mixin)
      report.call("mixin_not_#{relation}", name, mixin) unless status == :ok && ancestors.include?(mod)
    end
  end
  direct = value.included_modules - (value.is_a?(Class) && value.superclass ? value.superclass.included_modules : [])
  direct.reject! { |mod| direct.any? { |other| !other.equal?(mod) && other.include?(mod) } }
  direct.each do |mod|
    next unless mod.name

    declared = modules.fetch(name).fetch("included").map { |mixin| dump.fetch("aliases").fetch(mixin, mixin) }
    report.call("mixin_not_in_signature", name, "::#{mod.name}") unless declared.include?("::#{mod.name}")
  end

  [["instance", value, entry.fetch("instance_methods")],
   ["singleton", value.singleton_class, entry.fetch("singleton_methods")]].each do |level, target, signatures|
    signatures.each do |method_name, signature|
      owners = signature.fetch("defined_in")
      next if owners.all? { |owner| SKIPPED.match?(owner) }
      # A module's signature also lists methods of its self types; check only its own.
      next if entry["kind"] == "module" && level == "instance" && !owners.include?(name)
      # `new` is derived from `initialize`, and `initialize` on a singleton is Class#initialize.
      next if level == "singleton" && method_name == "new" && !owners.include?(name)

      actual = visibility(target, method_name)
      if actual.nil?
        next unless owners.include?(name)

        report.call("#{level}_method_missing_at_runtime", name, method_name)
        next
      end
      next unless owners.include?(name)

      unless actual == signature["visibility"] || method_name == "initialize"
        report.call("#{level}_method_visibility", name, method_name, "signature #{signature['visibility']}, runtime #{actual}")
      end
      method = target.instance_method(method_name)
      problems = signature.fetch("overloads").flat_map { |overload| check_shape(overload, method) }.uniq
      next if problems.empty?

      report.call("#{level}_method_shape", name, method_name, "#{problems.join('; ')}; runtime #{method.parameters.inspect}")
    end
    own_methods(target).each do |method_name|
      next if signatures.key?(method_name.to_s)
      next if level == "singleton" && value.is_a?(Class) && %i[allocate].include?(method_name)

      report.call("#{level}_method_missing_in_signature", name, method_name.to_s, visibility(target, method_name))
    end
  end

  declared = modules.keys + dump.fetch("constants") + dump.fetch("aliases").keys
  value.constants(false).each do |constant|
    full = name == "::Object" ? "::#{constant}" : "#{name}::#{constant}"
    next if declared.include?(full)

    kind = value.autoload?(constant, false) ? "autoload" : (value.const_get(constant, false).class.name rescue "unknown")
    report.call("constant_missing_in_signature", name, constant.to_s, kind)
  end
end

dump.fetch("constants").each do |name|
  next if SKIPPED.match?(name)

  status, = resolve(name)
  report.call("constant_missing_at_runtime", name) unless status == :ok
end
dump.fetch("aliases").each do |name, target|
  next if SKIPPED.match?(name)

  status, value = resolve(name)
  _, expected = resolve(target)
  report.call("alias_differs", name, target) unless status == :ok && value.equal?(expected)
end
actual_globals = global_variables.map(&:to_s)
dump.fetch("globals").each { |name| report.call("global_missing_at_runtime", name) unless actual_globals.include?(name) }
(actual_globals - dump.fetch("globals")).each do |name|
  report.call("global_missing_in_signature", name) unless name.match?(/\A\$\d+\z/)
end

known = subtract.map { |finding| finding.sort.to_h }
findings.uniq.each do |finding|
  next if known.include?(finding.sort.to_h)

  puts JSON.generate(finding)
end
warn "#{RUBY_DESCRIPTION}: #{findings.size} findings, #{runtime.size} modules inspected"
