require_relative "test_helper"

class GeneratorTest < Minitest::Test
  def setup
    @directory = Pathname(Dir.mktmpdir("shifter-generator"))
    @rules = {
      "format" => 1, "source_rbs" => RBS::VERSION, "source_ruby" => "4.0.7",
      "targets" => { "3.3" => { "ruby_version" => "3.3.12", "maintenance" => "security" } },
      "unresolved" => ["Test rules do not establish API coverage"], "rules" => []
    }
    @rules_path = @directory.join("rules.json")
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def generator
    @rules_path.write(JSON.generate(@rules))
    RBS::Shifter::Generator.new(rules_path: @rules_path)
  end

  def test_generates_reproducible_complete_candidate_packages
    first = @directory.join("one")
    second = @directory.join("two")
    manifest = generator.generate(output: first)
    generator.generate(output: second)
    assert_equal first.join("manifest.json").read, second.join("manifest.json").read
    assert_equal "candidate", manifest.fetch("status")
    assert_equal ["3.3"], RBS::Shifter::Catalog.new(root: first).targets
    assert first.join("RBS-BSDL").file?
    assert first.join("RBS-COPYING").file?
    checks = manifest.fetch("targets").fetch("3.3").fetch("validation")
    assert_equal true, checks.fetch("rbs")
    assert_equal true, checks.fetch("reproducible")
    assert_equal false, checks.fetch("runtime")
    assert_equal false, checks.fetch("consumer")
    assert_equal false, checks.fetch("coverage_review")
    one = RBS::Shifter::Catalog.new(root: first).core_root(target: "3.3")
    two = RBS::Shifter::Catalog.new(root: second).core_root(target: "3.3")
    assert_equal one.glob("**/*.rbs").map { |p| p.relative_path_from(one) }, two.glob("**/*.rbs").map { |p| p.relative_path_from(two) }
  end

  def test_failure_in_second_target_leaves_no_partial_package
    @rules["targets"]["3.4"] = { "ruby_version" => "3.4.11", "maintenance" => "normal" }
    @rules["rules"] << {
      "id" => "must-fail", "targets" => ["3.4"], "file" => "array.rbs", "declaration" => "::Array",
      "action" => "remove_member", "before" => "def this_api_does_not_exist: () -> void",
      "evidence" => ["https://docs.ruby-lang.org/en/4.0/NEWS_md.html"]
    }
    destination = @directory.join("output")
    assert_raises(RBS::Shifter::Error) { generator.generate(output: destination) }
    refute destination.exist?
    assert_empty @directory.glob(".rbs-shifter-*")
  end

  def test_generates_the_opt_in_master_target_with_exact_revision_and_parser_version
    destination = @directory.join("master")
    rules_path = RBS::Shifter::ROOT.join("rules/core-4.1-master.json")
    RBS::Shifter::Generator.new(rules_path: rules_path).generate(output: destination)

    catalog = RBS::Shifter::Catalog.new(root: destination)
    assert_equal ["4.1"], catalog.targets
    assert_equal "4.1.0", catalog.metadata(target: "4.1").fetch("ruby_version")
    assert_equal "070e09817693ea8a08d6f5fc9d3221a1ff963513", catalog.metadata(target: "4.1").fetch("ruby_revision")
    core = catalog.core_root(target: "4.1")
    assert_equal({ core_root: core, target_ruby: "4.1.0" }, catalog.rigor_options(target: "4.1"))

    loader = RBS::EnvironmentLoader.new(core_root: core)
    builder = RBS::DefinitionBuilder.new(env: RBS::Environment.from_loader(loader).resolve_type_names)
    integer = builder.build_instance(RBS::TypeName.parse("::Integer"))
    assert_equal ["() -> ::Integer"], integer.methods.fetch(:bit_count).method_types.map(&:to_s)
    match_data = builder.build_instance(RBS::TypeName.parse("::MatchData"))
    integer_at = match_data.methods.fetch(:integer_at).method_types.fetch(0).type
    assert_equal "::Integer | ::String | ::Symbol", integer_at.required_positionals.fetch(0).type.to_s
    assert_equal "::int", integer_at.optional_positionals.fetch(0).type.to_s
    array = builder.build_instance(RBS::TypeName.parse("::Array"))
    %i[index find_index rindex].each do |name|
      assert array.methods.fetch(name).method_types.all? { |type| type.type.optional_keywords.key?(:offset) }, name
    end
    object_space = builder.build_singleton(RBS::TypeName.parse("::ObjectSpace"))
    refute object_space.methods.key?(:_id2ref)
    file = builder.build_singleton(RBS::TypeName.parse("::File"))
    assert file.methods.fetch(:unlink).method_types.any? { |type| type.type.optional_keywords.key?(:one_file_system) }
    env = builder.build_instance(RBS::TypeName.parse("::RBS::Unnamed::ENVClass"))
    env.methods.fetch(:fetch_values).method_types.each do |type|
      assert_equal "::string", type.type.rest_positionals.type.to_s
    end
    object_space = builder.build_singleton(RBS::TypeName.parse("::ObjectSpace"))
    assert object_space.methods.fetch(:garbage_collect).method_types.any? { |type| type.type.optional_keywords.key?(:global) }
    object_space_instance = builder.build_instance(RBS::TypeName.parse("::ObjectSpace"))
    assert object_space_instance.methods.fetch(:garbage_collect).method_types.any? { |type| type.type.optional_keywords.key?(:global) }

    stable_rules = RBS::Shifter::RuleSet.new(path: RBS::Shifter::ROOT.join("rules/core.json"))
    assert_equal %w[3.3 3.4], stable_rules.targets.keys.sort
  end

  def test_only_preview_maintenance_can_select_a_preview_version
    @rules["targets"] = { "4.1" => { "ruby_version" => "4.1.0-preview2", "maintenance" => "normal" } }
    assert_raises(RBS::Shifter::Error) { generator }
    @rules["targets"]["4.1"] = { "ruby_version" => "4.1.0-preview2", "maintenance" => "preview", "ruby_revision" => "070e09817693ea8a08d6f5fc9d3221a1ff963513" }
    assert_raises(RBS::Shifter::Error) { generator }
    @rules["targets"]["4.1"] = { "ruby_version" => "4.1.0-preview2", "maintenance" => "preview", "ruby_revision" => nil }
    assert_raises(RBS::Shifter::Error) { generator }
    @rules["targets"]["4.1"] = { "ruby_version" => "4.1.0", "maintenance" => "preview" }
    assert_raises(RBS::Shifter::Error) { generator }
    @rules["targets"]["4.1"]["ruby_revision"] = nil
    assert_raises(RBS::Shifter::Error) { generator }
    @rules["targets"]["4.1"]["ruby_revision"] = "070e09817693ea8a08d6f5fc9d3221a1ff963513"
    assert_instance_of RBS::Shifter::Generator, generator
    @rules["targets"] = { "3.3" => { "ruby_version" => "3.3.14", "maintenance" => "security", "ruby_revision" => nil } }
    assert_raises(RBS::Shifter::Error) { generator }
  end

  def test_existing_output_is_preserved
    destination = @directory.join("output")
    destination.mkpath
    destination.join("user-file").write("keep")
    assert_raises(RBS::Shifter::Error) { generator.generate(output: destination) }
    assert_equal "keep", destination.join("user-file").read
  end

  def test_changed_parser_and_invalid_rule_configuration_fail_before_writing
    @rules["source_rbs"] = "0.0.0"
    assert_raises(RBS::Shifter::Error) { generator }
    @rules["source_rbs"] = RBS::VERSION
    @rules["targets"]["3.3"]["maintenance"] = "eol"
    assert_raises(RBS::Shifter::Error) { generator }
  end
end
