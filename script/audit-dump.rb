#!/usr/bin/env ruby
# frozen_string_literal: true

# Dumps the shape of a core signature root as JSON for script/audit-runtime.rb.
# Run with the pinned Source RBS:
#
#   bundle exec ruby script/audit-dump.rb build/data/3.4/core > audit-3.4.json
#
# The dump is an aid for the coverage review (ADR-8). For classes and modules
# it records names, visibility, ancestors, and parameter shapes, not types.
# Type aliases and interfaces have no runtime counterpart, so it records their
# full text for script/audit-diff.rb to compare between signature versions.

require "json"
require "pathname"
require "rbs"

root = ARGV.fetch(0) { abort "usage: audit-dump.rb CORE_ROOT" }
loader = RBS::EnvironmentLoader.new(core_root: Pathname(root))
env = RBS::Environment.from_loader(loader).resolve_type_names
builder = RBS::DefinitionBuilder.new(env: env)

def shape(method_type)
  function = method_type.type
  block = method_type.block
  entry = { "block" => block ? (block.required ? "required" : "optional") : "none" }
  if function.is_a?(RBS::Types::UntypedFunction)
    entry["untyped"] = true
    return entry
  end
  entry.merge(
    "req" => function.required_positionals.size + function.trailing_positionals.size,
    "opt" => function.optional_positionals.size,
    "rest" => !function.rest_positionals.nil?,
    "keyreq" => function.required_keywords.keys.map(&:to_s).sort,
    "key" => function.optional_keywords.keys.map(&:to_s).sort,
    "keyrest" => !function.rest_keywords.nil?
  )
end

def methods_of(definition)
  definition.methods.sort_by { |name, _| name.to_s }.to_h do |name, method|
    [name.to_s, {
      "visibility" => method.accessibility.to_s,
      "defined_in" => method.defs.map { |d| d.defined_in.to_s }.uniq,
      "overloads" => method.defs.map { |d| shape(d.type) }.uniq
    }]
  end
end

modules = {}
env.class_decls.keys.sort_by(&:to_s).each do |name|
  entry = env.class_decls.fetch(name)
  instance = builder.ancestor_builder.one_instance_ancestors(name)
  singleton = builder.ancestor_builder.one_singleton_ancestors(name)
  modules[name.to_s] = {
    "kind" => entry.is_a?(RBS::Environment::ClassEntry) ? "class" : "module",
    "superclass" => instance.super_class&.name&.to_s,
    "included" => (instance.included_modules || []).map { |a| a.name.to_s }.sort,
    "prepended" => (instance.prepended_modules || []).map { |a| a.name.to_s }.sort,
    "extended" => (singleton.extended_modules || []).map { |a| a.name.to_s }.sort,
    "instance_methods" => methods_of(builder.build_instance(name)),
    "singleton_methods" => methods_of(builder.build_singleton(name))
  }
rescue RBS::BaseError => error
  # Older upstream signatures can be invalid under the pinned Source RBS.
  warn "skipped #{name}: #{error.class}"
end

aliases = env.class_alias_decls.to_h do |name, entry|
  [name.to_s, env.normalize_module_name(entry.decl.old_name).to_s]
end

interfaces = env.interface_decls.to_h do |name, entry|
  methods = entry.decl.members.grep(RBS::AST::Members::MethodDefinition)
  [name.to_s, methods.to_h { |method| [method.name.to_s, method.overloads.map { |overload| overload.method_type.to_s }] }.sort.to_h]
end

puts JSON.pretty_generate(
  "rbs_version" => RBS::VERSION,
  "type_aliases" => env.type_alias_decls.to_h { |name, entry| [name.to_s, entry.decl.type.to_s] }.sort.to_h,
  "interfaces" => interfaces.sort.to_h,
  "modules" => modules,
  "aliases" => aliases.sort.to_h,
  "constants" => env.constant_decls.keys.map(&:to_s).sort,
  "globals" => env.global_decls.keys.map(&:to_s).sort
)
