# frozen_string_literal: true

require_relative "test_helper"

class CoreRulesTest < Minitest::Test
  def self.builders
    @builders ||= shifted_roots.to_h do |target, root|
      loader = RBS::EnvironmentLoader.new(core_root: root)
      environment = RBS::Environment.from_loader(loader).resolve_type_names
      [target, RBS::DefinitionBuilder.new(env: environment)]
    end
  end

  def self.shifted_roots
    @shifted_roots ||= begin
      rules = RBS::Shifter::RuleSet.new(path: RBS::Shifter::ROOT / "rules/core.json")
      source_root = RBS::EnvironmentLoader::DEFAULT_CORE_ROOT
      files = source_root.glob("**/*.rbs").to_h do |path|
        [path.relative_path_from(source_root).to_s, path.read]
      end
      base = Pathname(Dir.mktmpdir("shifted-core"))
      Minitest.after_run { FileUtils.remove_entry(base) }
      %w[3.3 3.4].to_h do |target|
        shifted = RBS::Shifter::Transformer.new(rules: rules.rules).transform(files: files, target: target)
        root = base / target
        shifted.each do |path, source|
          destination = root / path
          destination.dirname.mkpath
          destination.write(source)
        end
        [target, root]
      end
    end
  end

  def test_ruby_4_additions_are_absent_and_array_find_is_inherited
    %w[3.3 3.4].each do |target|
      array = definition(target, "Array")
      refute array.methods.key?(:rfind), target
      assert_equal "::Enumerable", array.methods.fetch(:find).defined_in.to_s, target
      assert_equal array.methods.fetch(:find).method_types, array.methods.fetch(:detect).method_types, target
      math = definition(target, "Math", singleton: true)
      refute math.methods.key?(:expm1), target
      refute math.methods.key?(:log1p), target
    end
  end

  def test_ruby_34_additions_are_absent_only_from_33
    [["Array", :fetch_values, false], ["String", :append_as_bytes, false],
     ["MatchData", :bytebegin, false], ["MatchData", :byteend, false],
     ["GC", :config, true], ["Warning", :categories, true]].each do |owner, method, singleton|
      refute definition("3.3", owner, singleton: singleton).methods.key?(method), "3.3 #{owner} #{method}"
      assert definition("3.4", owner, singleton: singleton).methods.key?(method), "3.4 #{owner} #{method}"
    end
  end

  def test_binding_implicit_parameter_methods_are_absent
    %w[3.3 3.4].each do |target|
      methods = definition(target, "Binding").methods
      %i[implicit_parameter_defined? implicit_parameter_get implicit_parameters].each do |name|
        refute methods.key?(name), "#{target} Binding##{name}"
      end
    end
  end

  def test_enumerator_produce_accepts_an_initial_value_without_a_size_keyword
    %w[3.3 3.4].each do |target|
      types = method_types(target, "Enumerator", :produce, singleton: true)
      assert_equal [
        "[T] () { (T? prev) -> T } -> ::Enumerator[T, untyped]",
        "[T] (T initial) { (T prev) -> T } -> ::Enumerator[T, untyped]"
      ], types.map(&:to_s), target
    end
  end

  def test_process_status_retains_deprecated_bitwise_operators
    %w[3.3 3.4].each do |target|
      methods = definition(target, "Process::Status").methods
      %i[& >>].each do |name|
        assert methods.key?(name), "#{target} Process::Status##{name}"
        method = methods.fetch(name)
        assert_equal ["(::Integer num) -> ::Integer"], method.method_types.map(&:to_s)
        assert_includes method.annotations.map(&:string), "deprecated"
      end
    end
  end

  def test_strip_methods_have_no_arguments_and_preserve_return_types
    %w[3.3 3.4].each do |target|
      %i[strip strip! lstrip lstrip! rstrip rstrip!].each do |name|
        types = method_types(target, "String", name)
        assert_equal 1, types.length
        function = types.fetch(0).type
        assert_empty function.required_positionals
        assert_empty function.optional_positionals
        assert_nil function.rest_positionals
        assert_empty function.required_keywords
        assert_empty function.optional_keywords
        expected = name.to_s.end_with?("!") ? "self?" : "::String"
        assert_equal expected, function.return_type.to_s
      end
    end
  end

  def test_hash_constructor_preserves_default_and_block_but_removes_33_capacity
    %w[3.3 3.4].each do |target|
      types = method_types(target, "Hash", :initialize)
      assert_equal 2, types.length
      assert_equal ["V"], types.fetch(0).type.optional_positionals.map { |param| param.type.to_s }
      assert_nil types.fetch(0).block
      assert_equal "V", types.fetch(1).block.type.return_type.to_s
      assert_equal ["instance", "::Hash::_Key"], types.fetch(1).block.type.required_positionals.map { |param| param.type.to_s }
      types.each do |type|
        assert_equal(target == "3.4" ? [:capacity] : [], type.type.optional_keywords.keys)
      end
      constructors = method_types(target, "Hash", :new, singleton: true)
      assert_equal(target == "3.4", constructors.any? { |type| type.type.optional_keywords.key?(:capacity) })
    end
  end

  def test_exception_backtrace_location_overload_is_target_specific
    old_types = method_types("3.3", "Exception", :set_backtrace).map(&:to_s)
    new_types = method_types("3.4", "Exception", :set_backtrace).map(&:to_s)
    assert_equal 2, old_types.length
    assert old_types.any? { |type| type.include?("::String | ::Array[::String]") }
    assert old_types.any? { |type| type == "(nil) -> nil" }
    refute old_types.any? { |type| type.include?("Backtrace::Location") }
    assert_equal 3, new_types.length
    assert new_types.any? { |type| type.include?("Backtrace::Location") }
  end

  def test_raise_cause_and_backtrace_changes_compose_without_changing_kernel_aliases
    %w[3.3 3.4].each do |target|
      %w[Fiber Thread].each do |owner|
        types = method_types(target, owner, :raise)
        assert_equal 2, types.length
        types.each { |type| refute type.type.optional_keywords.key?(:cause) }
        assert_equal(target == "3.4", types.any? { |type| type.to_s.include?("Backtrace::Location") })
      end
      [false, true].each do |singleton|
        fail_types = method_types(target, "Kernel", :fail, singleton: singleton)
        raise_types = method_types(target, "Kernel", :raise, singleton: singleton)
        assert_equal fail_types.map(&:to_s), raise_types.map(&:to_s)
        assert fail_types.any? { |type| type.type.optional_keywords.key?(:cause) }
        assert_equal(target == "3.4", fail_types.any? { |type| type.to_s.include?("Backtrace::Location") })
      end
    end
  end

  def test_ractor_keeps_the_api_from_before_the_ruby_40_redesign
    %w[3.3 3.4].each do |target|
      instance = definition(target, "Ractor").methods
      singleton = definition(target, "Ractor", singleton: true).methods
      %i[default_port join monitor unmonitor value].each { |name| refute instance.key?(name), "#{target} Ractor##{name}" }
      %i[shareable_proc shareable_lambda].each { |name| refute singleton.key?(name), "#{target} Ractor.#{name}" }
      %i[close_incoming close_outgoing take].each do |name|
        assert_equal :public, instance.fetch(name).accessibility, "#{target} Ractor##{name}"
      end
      assert_equal ["() -> bool"], method_types(target, "Ractor", :close_incoming).map(&:to_s)
      assert_equal ["() -> untyped"], method_types(target, "Ractor", :take).map(&:to_s)
      assert_equal ["(untyped obj, ?move: ::boolish) -> untyped"], method_types(target, "Ractor", :yield, singleton: true).map(&:to_s)
      assert_equal ["() { (untyped) -> ::boolish } -> untyped"], method_types(target, "Ractor", :receive_if, singleton: true).map(&:to_s)
      assert_equal ["(*::Ractor ractors, ?move: ::boolish, ?yield_value: untyped) -> [ ::Ractor | ::Symbol, untyped ]"],
                   method_types(target, "Ractor", :select, singleton: true).map(&:to_s)
      error = assert_raises(RuntimeError) { definition(target, "Ractor::Port") }
      assert_match(/Unknown name for build_instance: ::Ractor::Port/, error.message)
    end
  end

  def test_ractor_local_storage_class_methods_are_absent_only_from_33
    %i[_require [] []= main? store_if_absent].each do |name|
      refute definition("3.3", "Ractor", singleton: true).methods.key?(name), "3.3 Ractor.#{name}"
      assert definition("3.4", "Ractor", singleton: true).methods.key?(name), "3.4 Ractor.#{name}"
    end
    %i[[] []=].each do |name|
      assert_empty definition("3.3", "Ractor").methods.fetch(name).annotations, "3.3 Ractor##{name}"
      refute_empty definition("3.4", "Ractor").methods.fetch(name).annotations, "3.4 Ractor##{name}"
    end
  end

  def test_ruby_40_constants_are_absent_and_rjit_is_restored
    %w[3.3 3.4].each do |target|
      environment = self.class.builders.fetch(target).env
      refute environment.constant_decls.key?(RBS::TypeName.parse("::Encoding::UNICODE_VERSION")), target
      refute environment.constant_decls.key?(RBS::TypeName.parse("::Ruby::VERSION")), target
      assert_equal ["() -> bool"], method_types(target, "RubyVM::RJIT", :enabled?, singleton: true).map(&:to_s)
      refute definition(target, "File::Stat").methods.key?(:birthtime), "#{target} File::Stat#birthtime needs statx support from Ruby 4.0"
      assert definition(target, "File", singleton: true).methods.key?(:birthtime), "#{target} File.birthtime"
      assert_equal ["() -> nil"], method_types(target, "RubyVM::RJIT", :enable, singleton: true).map(&:to_s)
    end
  end

  def test_ruby_34_changes_outside_news_highlights_are_target_specific
    refined = definition("3.3", "Refinement").methods.fetch(:refined_class)
    assert_equal :public, refined.accessibility
    assert_equal ["() -> ::Module"], refined.method_types.map(&:to_s)
    assert_equal ["deprecated: Use #target instead"], refined.annotations.map(&:string)
    refute definition("3.4", "Refinement").methods.key?(:refined_class)

    refute definition("3.3", "RubyVM::AbstractSyntaxTree::Node").methods.key?(:locations)
    assert definition("3.4", "RubyVM::AbstractSyntaxTree::Node").methods.key?(:locations)
    error = assert_raises(RuntimeError) { definition("3.3", "RubyVM::AbstractSyntaxTree::Location") }
    assert_match(/Unknown name for build_instance/, error.message)
    assert definition("3.4", "RubyVM::AbstractSyntaxTree::Location")

    assert_equal ["() { (::Thread::Backtrace::Location) -> void } -> nil"],
                 method_types("3.3", "Thread", :each_caller_location, singleton: true).map(&:to_s)
    assert_equal 3, method_types("3.4", "Thread", :each_caller_location, singleton: true).length

    assert_equal ["(?::Numeric | ::int) -> (::Enumerator::ArithmeticSequence | ::Enumerator[E, self])",
                  "(?::Numeric | ::int) { (E element) -> void } -> self"], method_types("3.3", "Range", :step).map(&:to_s)
    assert_equal 4, method_types("3.4", "Range", :step).length
  end

  def test_type_aliases_exclude_values_added_after_the_target
    category = ->(target) { self.class.builders.fetch(target).env.type_alias_decls.fetch(RBS::TypeName.parse("::Warning::category")).decl.type.to_s }
    assert_equal ":deprecated | :experimental | :performance", category.call("3.3")
    assert_equal ":deprecated | :experimental | :performance | :strict_unused_block", category.call("3.4")
    %w[3.3 3.4].each do |target|
      type = self.class.builders.fetch(target).env.type_alias_decls.fetch(RBS::TypeName.parse("::IO::Buffer::int_get_type")).decl.type.to_s
      assert_includes type, ":S64", target
      refute_match(/128/, type, target)
    end
  end

  # Every Source RBS library signature must still build on a shifted core
  # (ADR-17). A library can depend on a declaration that a rule removes.
  def test_source_rbs_libraries_build_on_every_shifted_core
    libraries = RBS::Repository::DEFAULT_STDLIB_ROOT.children.select(&:directory?).map { |path| path.basename.to_s }.sort
    failures = lambda do |core_root|
      loader = core_root ? RBS::EnvironmentLoader.new(core_root: core_root) : RBS::EnvironmentLoader.new
      libraries.each { |library| loader.add(library: library, version: nil) }
      environment = RBS::Environment.from_loader(loader).resolve_type_names
      builder = RBS::DefinitionBuilder.new(env: environment)
      errors = environment.class_decls.keys.flat_map do |name|
        [-> { builder.build_instance(name) }, -> { builder.build_singleton(name) }].filter_map do |build|
          build.call
          nil
        rescue RBS::BaseError => error
          "#{name}: #{error.class}"
        end
      end
      errors + environment.class_alias_decls.keys.filter_map do |name|
        environment.normalize_module_name(name)
        nil
      rescue RBS::BaseError => error
        "#{name}: #{error.class}"
      end
    end
    baseline = failures.call(nil)
    self.class.shifted_roots.each do |target, root|
      assert_empty failures.call(root) - baseline, "#{target} breaks Source RBS library signatures"
    end
  end

  # Source RBS moved these APIs from standard libraries into core. The targets
  # still ship them in standard libraries, and the Source RBS library
  # signatures no longer declare them (ADR-28).
  def test_apis_promoted_from_standard_libraries_stay_in_core
    %w[3.3 3.4].each do |target|
      assert definition(target, "Set").methods.key?(:add), target
      assert definition(target, "Pathname").methods.key?(:join), target
      assert definition(target, "Kernel").methods.key?(:Pathname), target
      assert definition(target, "Thread::Monitor").methods.key?(:enter), target
      assert definition(target, "Thread::Monitor::ConditionVariable").methods.key?(:wait), target
      assert self.class.builders.fetch(target).env.class_alias_decls.key?(RBS::TypeName.parse("::Monitor")), target
      assert_equal ["(?::int fraction_digits) -> ::String"], method_types(target, "Time", :xmlschema).map(&:to_s), target
    end
  end

  def test_rbs_44_ruby_41_additions_and_removals_are_shifted_for_stable_targets
    %w[3.3 3.4].each do |target|
      object_space = definition(target, "ObjectSpace", singleton: true)
      assert object_space.methods.key?(:_id2ref), "#{target} ObjectSpace._id2ref"
      assert_equal ["(::Integer id) -> untyped"], method_types(target, "ObjectSpace", :_id2ref, singleton: true).map(&:to_s)
      assert_empty object_space.methods.fetch(:_id2ref).annotations, "#{target} ObjectSpace._id2ref is deprecated only from Ruby 4.0"

      refute definition(target, "Integer").methods.key?(:bit_count), "#{target} Integer#bit_count"
      refute definition(target, "Range").methods.key?(:clamp), "#{target} Range#clamp"
      refute definition(target, "Dir", singleton: true).methods.key?(:scan), "#{target} Dir.scan"
      refute definition(target, "Dir").methods.key?(:scan), "#{target} Dir#scan"
      refute definition(target, "Enumerator::Lazy").methods.key?(:tap_each), "#{target} Enumerator::Lazy#tap_each"
      refute definition(target, "GC::Profiler", singleton: true).methods.key?(:configure), "#{target} GC::Profiler.configure"
      refute definition(target, "Kernel", singleton: true).methods.key?(:autoload_relative), "#{target} Kernel.autoload_relative"
      refute definition(target, "Kernel").methods.key?(:autoload_relative), "#{target} Kernel#autoload_relative"
      refute definition(target, "Module").methods.key?(:autoload_relative), "#{target} Module#autoload_relative"
      refute definition(target, "Module").methods.key?(:descendants), "#{target} Module#descendants"
      refute definition(target, "MatchData").methods.key?(:integer_at), "#{target} MatchData#integer_at"
      refute definition(target, "Method").methods.key?(:source_range), "#{target} Method#source_range"
      refute definition(target, "UnboundMethod").methods.key?(:source_range), "#{target} UnboundMethod#source_range"
      refute definition(target, "Proc").methods.key?(:source_range), "#{target} Proc#source_range"
      refute definition(target, "Proc").methods.key?(:refined), "#{target} Proc#refined"
      refute definition(target, "Thread::Backtrace::Location").methods.key?(:source_range), "#{target} Location#source_range"
      refute definition(target, "Ractor").methods.key?(:alive?), "#{target} Ractor#alive?"
      refute definition(target, "RBS::Unnamed::ENVClass").methods.key?(:fetch_values), "#{target} ENV.fetch_values"
      %i[bit_clear bit_count bit_flip bit_get bit_index bit_put bit_set bit_set?
         bitwise_and bitwise_and! bitwise_not bitwise_not! bitwise_or bitwise_or!
         bitwise_xor bitwise_xor!].each do |name|
        refute definition(target, "String").methods.key?(name), "#{target} String##{name}"
      end
      refute definition(target, "RubyVM::InstructionSequence").methods.key?(:node_id), "#{target} ISeq#node_id"
      refute definition(target, "RubyVM::InstructionSequence").methods.key?(:source_hash), "#{target} ISeq#source_hash"
      %i[max_compile_time_ns max_compile_time_ns= total_compile_time_ns].each do |name|
        refute definition(target, "RubyVM::YJIT", singleton: true).methods.key?(name), "#{target} YJIT.#{name}"
      end

      %w[AbstractMethodError Ruby Ruby::SourceRange].each do |decl|
        error = assert_raises(RuntimeError) { definition(target, decl) }
        assert_match(/Unknown name for build_instance: ::#{Regexp.escape(decl)}/, error.message)
      end
      refute self.class.builders.fetch(target).env.type_alias_decls.key?(RBS::TypeName.parse("::Dir::entry_type"))

      %i[find_index index rindex].each do |name|
        method_types(target, "Array", name).each do |type|
          refute type.type.optional_keywords.key?(:offset), "#{target} Array##{name} offset:"
        end
      end

      dir_mkdir = method_types(target, "Dir", :mkdir, singleton: true)
      assert_equal ["(::path dirname, ?::int permissions) -> 0"], dir_mkdir.map(&:to_s)

      %i[delete rmdir unlink].each do |name|
        method_types(target, "Dir", name, singleton: true).each do |type|
          refute type.type.optional_keywords.key?(:parents), "#{target} Dir.#{name} parents:"
          refute type.type.optional_keywords.key?(:ignore_non_empty), "#{target} Dir.#{name} ignore_non_empty:"
        end
      end

      %i[unlink delete].each do |name|
        method_types(target, "File", name, singleton: true).each do |type|
          refute type.type.optional_keywords.key?(:recursive), "#{target} File.#{name} recursive:"
        end
      end

      method_types(target, "GC::Profiler", :raw_data, singleton: true).each do |type|
        assert_empty type.type.optional_keywords.keys
      end

      method_types(target, "GC", :start, singleton: true).each do |type|
        refute type.type.optional_keywords.key?(:global)
      end
      method_types(target, "GC", :garbage_collect).each do |type|
        refute type.type.optional_keywords.key?(:global)
      end
      method_types(target, "GC", :stat, singleton: true).each do |type|
        refute type.type.required_keywords.key?(:process)
        refute type.type.optional_keywords.key?(:process)
      end

      method_defined_types = method_types(target, "Module", :method_defined?)
      assert_equal 1, method_defined_types.length
      assert_equal 1, method_defined_types.first.type.optional_positionals.length

      assert_equal :private, definition(target, "Ractor").methods.fetch(:receive).accessibility
      %i[receive recv].each do |name|
        method_types(target, "Ractor", name).each { |type| refute type.type.optional_keywords.key?(:timeout) }
        method_types(target, "Ractor", name, singleton: true).each { |type| refute type.type.optional_keywords.key?(:timeout) }
      end

      assert_equal ["(::String::selector source, ::string replacement) -> ::String"], method_types(target, "String", :tr).map(&:to_s)
      assert_equal ["(::String::selector source, ::string replacement) -> self?"], method_types(target, "String", :tr!).map(&:to_s)

      io_buffer = definition(target, "IO::Buffer")
      %i[external? internal? mapped? private? shared? resize transfer free].each do |name|
        assert io_buffer.methods.key?(name), "#{target} IO::Buffer##{name}"
      end
      %i[advance bit_count source].each do |name|
        refute io_buffer.methods.key?(name), "#{target} IO::Buffer##{name}"
      end
      assert_equal ["(?::Integer? offset, ?::Integer? length) -> ::IO::Buffer"], method_types(target, "IO::Buffer", :slice).map(&:to_s)
      %w[IO::Buffer::Storage IO::Buffer::Slice].each do |decl|
        error = assert_raises(RuntimeError) { definition(target, decl) }
        assert_match(/Unknown name for build_instance: ::#{Regexp.escape(decl)}/, error.message)
      end

      class_init = method_types(target, "Class", :initialize)
      assert_equal 1, class_init.length
      assert_equal ["::Class superclass"], class_init.first.type.optional_positionals.map(&:to_s)

      [["Hash", :ruby2_keywords_hash, true], ["Hash", :ruby2_keywords_hash?, true],
       ["Module", :ruby2_keywords, false], ["Proc", :ruby2_keywords, false]].each do |owner, name, singleton|
        annotations = definition(target, owner, singleton: singleton).methods.fetch(name).annotations.map(&:string)
        refute_includes annotations, "deprecated", "#{target} #{owner} #{name}"
      end
    end
  end

  private

  def definition(target, owner, singleton: false)
    name = RBS::TypeName.parse("::#{owner}")
    builder = self.class.builders.fetch(target)
    singleton ? builder.build_singleton(name) : builder.build_instance(name)
  end

  def method_types(target, owner, name, singleton: false)
    definition(target, owner, singleton: singleton).methods.fetch(name).method_types
  end
end
