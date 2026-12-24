require_relative "test_helper"
require "rbs/shifter/upstream_check"

class UpstreamCheckTest < Minitest::Test
  def setup
    @directory = Pathname(Dir.mktmpdir("shifter-upstream"))
    @upstream = @directory.join("core")
    FileUtils.cp_r(RBS::EnvironmentLoader::DEFAULT_CORE_ROOT, @upstream)
    @rules_path = @directory.join("rules.json")
    @rules_path.write(JSON.generate(
      "format" => 1, "source_rbs" => RBS::VERSION, "source_ruby" => "4.0.7",
      "targets" => { "3.3" => { "ruby_version" => "3.3.12", "maintenance" => "security" } },
      "unresolved" => [],
      "rules" => [
        rule("true.to_s", "true_class.rbs", "::TrueClass", "def to_s: () -> \"true\""),
        rule("nil.to_a", "nil_class.rbs", "::NilClass", "def to_a: () -> []")
      ]
    ))
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def rule(id, file, declaration, before)
    { "id" => id, "targets" => ["3.3"], "file" => file, "declaration" => declaration,
      "action" => "remove_member", "before" => before, "evidence" => ["https://example.com/#{id}"] }
  end

  def check
    RBS::Shifter::UpstreamCheck.new(upstream_root: @upstream, rules_path: @rules_path).check
  end

  def edit(file)
    path = @upstream.join(file)
    path.write(yield(path.read))
  end

  def test_unchanged_upstream_reports_nothing
    report = check
    assert_equal({ "added" => [], "removed" => [], "changed" => [] }, report.fetch("files"))
    assert_equal({ "added" => [], "removed" => [], "changed" => [], "unparsed_files" => [] }, report.fetch("declarations"))
    assert_equal({ "3.3" => { "broken_rules" => [], "valid" => true } }, report.fetch("targets"))
  end

  def test_comment_only_changes_are_not_declaration_changes
    edit("true_class.rbs") { |text| text.sub("class TrueClass", "# A new comment.\nclass TrueClass") }
    report = check
    assert_equal ["true_class.rbs"], report.dig("files", "changed")
    assert_empty report.dig("declarations", "changed")
    assert_empty report.dig("targets", "3.3", "broken_rules")
  end

  def test_reports_every_rule_that_no_longer_applies_and_keeps_applying_the_rest
    edit("true_class.rbs") { |text| text.sub('def to_s: () -> "true"', "def to_s: () -> String\n  def added: () -> void") }
    report = check
    assert_equal ["::TrueClass#added"], report.dig("declarations", "added")
    assert_equal ["::TrueClass#to_s"], report.dig("declarations", "changed")
    result = report.dig("targets", "3.3")
    assert_equal ["true.to_s"], result.fetch("broken_rules").map { |broken| broken.fetch("id") }
    assert_match(/precondition/, result.dig("broken_rules", 0, "message"))
    assert result.fetch("valid")
  end

  def test_reports_a_result_that_fails_validation
    edit("nil_class.rbs") { |text| text.sub("def to_a: () -> []", "def to_a: () -> NoSuchUpstreamType") }
    out, = capture_subprocess_io { @report = check }
    refute_nil out
    assert_equal ["::NilClass#to_a"], @report.dig("declarations", "changed")
    result = @report.dig("targets", "3.3")
    assert_equal ["nil.to_a"], result.fetch("broken_rules").map { |broken| broken.fetch("id") }
    refute result.fetch("valid")
    assert_match(/validation failed/, result.fetch("validation_error"))
  end

  def test_files_the_pinned_parser_cannot_read_are_listed
    edit("true_class.rbs") { |text| text + "\nclass ??? end\n" }
    report = check
    assert_equal ["true_class.rbs"], report.dig("declarations", "unparsed_files")
    assert_equal ["true.to_s"], report.dig("targets", "3.3", "broken_rules").map { |broken| broken.fetch("id") }
  end

  def test_missing_upstream_root_is_an_error
    assert_raises(RBS::Shifter::Error) do
      RBS::Shifter::UpstreamCheck.new(upstream_root: @directory.join("absent"), rules_path: @rules_path)
    end
  end
end
