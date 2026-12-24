# frozen_string_literal: true

require "stringio"
require "tmpdir"

module RBS
  module Shifter
    # Reports what a later revision of the upstream signatures would change for
    # the shift rules, without generating anything. It answers two questions
    # before the Source RBS pin moves: which rules stop applying, and which
    # declarations differ from Source RBS and so need a reviewer's decision.
    class UpstreamCheck
      class SemanticWriter < RBS::Writer
        def write_comment(_comment); end

        def preserve_empty_line(_previous, _current); end
      end
      private_constant :SemanticWriter

      def initialize(upstream_root:, rules_path: ROOT.join("rules/core.json"),
                     source_root: RBS::EnvironmentLoader::DEFAULT_CORE_ROOT, validator: Validator.new)
        @rule_set = RuleSet.new(path: rules_path)
        @source = read(source_root, "Source RBS")
        @upstream = read(upstream_root, "upstream signatures")
        @validator = validator
      end

      def check
        {
          "source_rbs" => RBS::VERSION,
          "files" => file_changes,
          "declarations" => declaration_changes,
          "targets" => @rule_set.targets.keys.sort.to_h { |branch| [branch, shift(branch)] }
        }
      end

      private

      def read(root, description)
        root = Pathname(root).realpath
        paths = root.glob("**/*.rbs").sort
        raise Error, "#{description} has no core signatures: #{root}" if paths.empty?

        paths.to_h { |path| [path.relative_path_from(root).to_s, path.read] }
      rescue SystemCallError => error
        raise Error, "Cannot read #{description}: #{error.message}"
      end

      def file_changes
        {
          "added" => (@upstream.keys - @source.keys).sort,
          "removed" => (@source.keys - @upstream.keys).sort,
          "changed" => (@source.keys & @upstream.keys).reject { |path| @source[path] == @upstream[path] }.sort
        }
      end

      # Applies every rule of a target to the upstream signatures. A rule that
      # no longer applies is recorded and skipped, so one run lists them all.
      def shift(branch)
        files = @upstream.transform_values(&:dup)
        broken = []
        @rule_set.rules.each do |rule|
          next unless rule.fetch("targets").include?(branch)

          files = Transformer.new(rules: [rule]).transform(files: files, target: branch)
        rescue Error => error
          broken << { "id" => rule.fetch("id"), "file" => rule.fetch("file"), "message" => error.message }
        end
        { "broken_rules" => broken }.merge(validation(files))
      end

      def validation(files)
        Dir.mktmpdir("rbs-shifter-upstream") do |directory|
          core = Pathname(directory).join("core")
          files.each do |relative, text|
            path = core.join(relative)
            path.parent.mkpath
            path.write(text)
          end
          @validator.validate(core_root: core)
        end
        { "valid" => true }
      rescue Error => error
        { "valid" => false, "validation_error" => error.message }
      end

      def declaration_changes
        before = index(@source)
        after = index(@upstream)
        unparsed = (before.fetch(:unparsed) + after.fetch(:unparsed)).uniq.sort
        before = before.fetch(:entries)
        after = after.fetch(:entries)
        {
          "added" => (after.keys - before.keys).sort,
          "removed" => (before.keys - after.keys).sort,
          "changed" => (before.keys & after.keys).reject { |key| before[key] == after[key] }.sort,
          "unparsed_files" => unparsed
        }
      end

      def index(files)
        entries = Hash.new { |hash, key| hash[key] = [] }
        unparsed = []
        files.each do |path, text|
          _, _, declarations = RBS::Parser.parse_signature(text)
          collect(declarations, "::", entries)
        rescue RBS::ParsingError
          unparsed << path
        end
        { entries: entries.transform_values(&:sort), unparsed: unparsed }
      end

      def collect(nodes, namespace, entries)
        nodes.each do |node|
          if node.is_a?(RBS::AST::Declarations::Base)
            name = declaration_name(node, namespace)
            if node.respond_to?(:members)
              entries[name] << header(node)
              collect(node.members, "#{name}::", entries)
            else
              entries[name] << written(node)
            end
          else
            entries[member_name(node, namespace.delete_suffix("::"))] << written(node)
          end
        end
      end

      def declaration_name(node, namespace)
        name = node.respond_to?(:new_name) ? node.new_name.to_s : node.name.to_s
        name.start_with?("::") ? name : "#{namespace}#{name}"
      end

      def member_name(member, owner)
        case member
        when RBS::AST::Members::MethodDefinition, RBS::AST::Members::Attribute
          "#{owner}#{separator(member.kind)}#{member.name}"
        when RBS::AST::Members::Alias
          "#{owner}#{separator(member.kind)}#{member.new_name}"
        when RBS::AST::Members::Mixin
          "#{owner} #{member.class.name.split('::').last.downcase} #{member.name}"
        when RBS::AST::Members::Var
          "#{owner} #{member.name}"
        else
          "#{owner} #{member.class.name.split('::').last.downcase}"
        end
      end

      def separator(kind)
        { instance: "#", singleton: ".", singleton_instance: "?." }.fetch(kind)
      end

      # A class or module without its members, so a change inside it is
      # reported for the member and not for the whole declaration.
      def header(node)
        written(node.update(members: []))
      end

      def written(node)
        out = StringIO.new
        writer = SemanticWriter.new(out: out)
        node.is_a?(RBS::AST::Declarations::Base) ? writer.write_decl(node) : writer.write_member(node)
        out.string
      end
    end
  end
end
