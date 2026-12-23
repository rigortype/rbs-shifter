#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "digest"
require "pathname"
require "rbconfig"
require "stringio"
require "timeout"
require "tmpdir"

class RuntimeChecks
  class Failure < StandardError; end

  def initialize(branch)
    @branch = branch
  end

  def assert(condition, message)
    raise Failure, message unless condition
  end

  def rejects(error_class)
    begin
      yield
    rescue error_class
      return
    end
    raise Failure, "expected #{error_class}"
  end

  def captured
    begin
      yield
    rescue StandardError => error
      return error
    end
    raise Failure, "expected an exception"
  end

  def locations
    caller_locations(0, 1)
  end

  def absent(receiver, name)
    assert(!receiver.respond_to?(name, true), "#{receiver.class} unexpectedly responds to #{name}")
    rejects(NoMethodError) { receiver.public_send(name) }
  end

  def introduced(receiver, name)
    if @branch == "3.3"
      absent(receiver, name)
    else
      assert(receiver.respond_to?(name), "missing #{name}")
      yield
    end
  end

  def check_backtrace(error, trace)
    assert(error.instance_of?(RuntimeError) && error.message == "runtime probe", "wrong delivered exception: #{error.inspect}")
    expected = trace.map(&:to_s)
    assert(error.backtrace == expected, "backtrace differs")
    if trace.first.is_a?(Thread::Backtrace::Location)
      fields = ->(frames) { frames.map { |frame| [frame.path, frame.absolute_path, frame.lineno, frame.label, frame.base_label] } }
      actual = error.backtrace_locations
      assert(actual.is_a?(Array) && fields.call(actual) == fields.call(trace), "backtrace locations differ")
    end
  end

  def with_fiber
    fiber = Fiber.new do
      begin
        Fiber.yield(:ready)
      rescue StandardError => error
        error
      end
    end
    assert(fiber.resume == :ready, "fiber did not become ready")
    yield fiber
  ensure
    fiber.resume if fiber && fiber.alive?
  end

  def with_thread
    ready = Queue.new
    gate = Queue.new
    delivered = Queue.new
    thread = Thread.new do
      begin
        ready << true
        gate.pop
      rescue StandardError => error
        delivered << error
      end
    end
    thread.report_on_exception = false
    Timeout.timeout(5) do
      ready.pop
      yield thread, delivered
    end
  ensure
    if thread
      thread.kill
      thread.join
    end
  end

  def fiber_cause
    with_fiber do |fiber|
      rejects(ArgumentError) { fiber.raise(RuntimeError, "runtime probe", ["probe:1"], cause: RuntimeError.new("cause")) }
      check_backtrace(fiber.raise(RuntimeError, "runtime probe", ["probe:1"]), ["probe:1"])
    end
  end

  def fiber_backtrace
    trace = locations
    with_fiber do |fiber|
      if @branch == "3.3"
        rejects(TypeError) { fiber.raise(RuntimeError, "runtime probe", trace) }
        check_backtrace(fiber.raise(RuntimeError, "runtime probe", ["probe:1"]), ["probe:1"])
      else
        check_backtrace(fiber.raise(RuntimeError, "runtime probe", trace), trace)
      end
    end
  end

  def thread_cause
    with_thread do |thread, delivered|
      rejects(ArgumentError) { thread.raise(RuntimeError, "runtime probe", ["probe:1"], cause: RuntimeError.new("cause")) }
      thread.raise(RuntimeError, "runtime probe", ["probe:1"])
      check_backtrace(delivered.pop, ["probe:1"])
    end
  end

  def thread_backtrace
    trace = locations
    with_thread do |thread, delivered|
      if @branch == "3.3"
        rejects(TypeError) { thread.raise(RuntimeError, "runtime probe", trace) }
        thread.raise(RuntimeError, "runtime probe", ["probe:1"])
        check_backtrace(delivered.pop, ["probe:1"])
      else
        thread.raise(RuntimeError, "runtime probe", trace)
        check_backtrace(delivered.pop, trace)
      end
    end
  end

  def kernel_backtrace
    trace = locations
    [Kernel, Object.new].each do |receiver|
      [:raise, :fail].each do |name|
        cause = RuntimeError.new("cause")
        error = captured { receiver.__send__(name, RuntimeError, "runtime probe", ["probe:1"], cause: cause) }
        check_backtrace(error, ["probe:1"])
        assert(error.cause.equal?(cause), "Kernel #{name} lost explicit cause")
        if @branch == "3.3"
          rejects(TypeError) { receiver.__send__(name, RuntimeError, "runtime probe", trace) }
        else
          error = captured { receiver.__send__(name, RuntimeError, "runtime probe", trace, cause: cause) }
          check_backtrace(error, trace)
          assert(error.cause.equal?(cause), "Kernel #{name} lost explicit cause with locations")
        end
      end
    end
  end

  def probes
    exited_status = -> { Process.wait2(Process.spawn(RbConfig.ruby, "-e", "exit 7")).last }
    checks = {
      "array.rfind.before_4.0" => -> { absent([], :rfind) },
      "array.find.before_4.0" => -> {
        assert([].method(:find).owner == Enumerable, "Array#find is not inherited from Enumerable")
        assert([1, 2, 3].find { |value| value.even? } == 2, "Array#find returned wrong value")
        assert([].find(-> { :missing }) { true } == :missing, "Array#find lost fallback")
        assert([].find.is_a?(Enumerator), "Array#find without block is not an Enumerator")
      },
      "math.expm1.before_4.0" => -> { absent(Math, :expm1) },
      "math.log1p.before_4.0" => -> { absent(Math, :log1p) },
      "array.fetch_values.before_3.4" => -> {
        introduced([], :fetch_values) do
          assert([10, 20].fetch_values(1, 0) == [20, 10], "fetch_values returned wrong values")
          assert([10].fetch_values(0, 2) { |index| index * 3 } == [10, 6], "fetch_values fallback differs")
          rejects(IndexError) { [].fetch_values(0) }
        end
      },
      "string.append_as_bytes.before_3.4" => -> {
        introduced("", :append_as_bytes) do
          value = +"a"
          assert(value.append_as_bytes(0xff, "b").equal?(value), "append_as_bytes did not return receiver")
          assert(value.bytes == [97, 255, 98], "append_as_bytes changed byte values")
          assert(value.encoding == Encoding::UTF_8, "append_as_bytes changed encoding")
        end
      },
      "match_data.bytebegin.before_3.4" => -> {
        match = /(?<letter>\u00e9)(?<optional>z)?/.match("\u3042\u00e9")
        introduced(match, :bytebegin) do
          assert(match.bytebegin(:letter) == 3 && match.bytebegin(2).nil?, "bytebegin offsets differ")
        end
      },
      "match_data.byteend.before_3.4" => -> {
        match = /(?<letter>\u00e9)(?<optional>z)?/.match("\u3042\u00e9")
        introduced(match, :byteend) do
          assert(match.byteend(:letter) == 5 && match.byteend(2).nil?, "byteend offsets differ")
        end
      },
      "gc.config.before_3.4" => -> {
        introduced(GC, :config) do
          assert(GC.config.is_a?(Hash) && GC.config({}).is_a?(Hash), "GC.config did not return Hash")
        end
      },
      "warning.categories.before_3.4" => -> {
        introduced(Warning, :categories) do
          categories = Warning.categories
          assert(categories.is_a?(Array) && categories.include?(:deprecated) && categories.all? { |value| value.is_a?(Symbol) }, "Warning.categories differs")
        end
      },
      "hash.initialize.before_3.4" => -> {
        assert(Hash.new(:missing)[:key] == :missing, "Hash default differs")
        assert(Hash.new { |hash, key| hash[key] = key.to_s }[:key] == "key", "Hash default block differs")
        if @branch == "3.3"
          assert(Hash.new(capacity: 4)[:key] == { capacity: 4 }, "3.3 keywords must become the default Hash")
          rejects(ArgumentError) { Hash.new(:missing, capacity: 4) }
        else
          hash = Hash.new(:missing, capacity: 4)
          hash[:present] = 1
          assert(hash[:missing] == :missing && hash[:present] == 1, "capacity constructor lost default or entries")
          assert(Hash.new(capacity: 4).default.nil?, "capacity became default value")
          assert(Hash.new(capacity: 4) { |result, key| result[key] = key }[:key] == :key, "capacity constructor lost block")
          assert(Hash.new(capacity: -1).default.nil?, "negative capacity became a default value")
        end
      },
      "exception.set_backtrace.before_3.4" => -> {
        error = RuntimeError.new("runtime probe")
        assert(error.set_backtrace("probe:1") == ["probe:1"], "string backtrace differs")
        assert(error.set_backtrace(["probe:2"]) == ["probe:2"], "array backtrace differs")
        assert(error.set_backtrace(nil).nil? && error.backtrace.nil?, "nil backtrace differs")
        trace = locations
        if @branch == "3.3"
          rejects(TypeError) { error.set_backtrace(trace) }
        else
          assert(error.set_backtrace(trace) == trace, "set_backtrace did not return locations")
          check_backtrace(error, trace)
        end
      },
      "fiber.raise.cause_before_4.0" => -> { fiber_cause },
      "fiber.raise.backtrace_before_3.4" => -> { fiber_backtrace },
      "thread.raise.cause_before_4.0" => -> { thread_cause },
      "thread.raise.backtrace_before_3.4" => -> { thread_backtrace },
      "kernel.fail.before_3.4" => -> { kernel_backtrace },
      "binding.implicit_parameter_defined.before_4.0" => -> { absent(binding, :implicit_parameter_defined?) },
      "binding.implicit_parameter_get.before_4.0" => -> { absent(binding, :implicit_parameter_get) },
      "binding.implicit_parameters.before_4.0" => -> { absent(binding, :implicit_parameters) },
      "enumerator.produce.size_before_4.0" => -> {
        rejects(ArgumentError) { Enumerator.produce(1, size: 2, &:succ) }
        assert(Enumerator.produce(1, &:succ).take(2) == [1, 2], "Enumerator.produce lost initial value")
        assert(Enumerator.produce { |previous| (previous || 0) + 1 }.take(2) == [1, 2],
               "Enumerator.produce lost block-only form")
      },
      "process.status.bitand.before_4.0" => -> {
        status = exited_status.call
        assert((status & 0xff00) == (status.to_i & 0xff00), "Process::Status#& differs")
      },
      "process.status.rshift.before_4.0" => -> {
        status = exited_status.call
        assert((status >> 8) == status.exitstatus, "Process::Status#>> differs")
      },
      "object_space._id2ref.before_4.1" => -> {
        obj = Object.new
        deprecated = Warning[:deprecated]
        stderr = $stderr
        begin
          Warning[:deprecated] = true
          $stderr = StringIO.new
          assert(ObjectSpace._id2ref(obj.object_id).equal?(obj), "ObjectSpace._id2ref did not return original object")
          assert($stderr.string.empty?, "ObjectSpace._id2ref unexpectedly warned: #{$stderr.string.strip}")
        ensure
          $stderr = stderr
          Warning[:deprecated] = deprecated
        end
      },
      "integer.bit_count.before_4.1" => -> { absent(1, :bit_count) },
      "range.clamp.before_4.1" => -> { absent(1..5, :clamp) },
      "dir.self.scan.before_4.1" => -> { absent(Dir, :scan) },
      "dir.scan.before_4.1" => -> { assert(!Dir.method_defined?(:scan) && !Dir.private_method_defined?(:scan), "Dir unexpectedly defines #scan") },
      "enumerator.lazy.tap_each.before_4.1" => -> { absent([].lazy, :tap_each) },
      "gc.profiler.configure.before_4.1" => -> { absent(GC::Profiler, :configure) },
      "env.fetch_values.before_4.1" => -> { absent(ENV, :fetch_values) },
      "kernel.autoload_relative.before_4.1" => -> {
        absent(Kernel, :autoload_relative)
        absent(Object.new, :autoload_relative)
      },
      "module.autoload_relative.before_4.1" => -> { absent(Module.new, :autoload_relative) },
      "module.descendants.before_4.1" => -> { absent(Module.new, :descendants) },
      "match_data.integer_at.before_4.1" => -> { absent(/a/.match("a"), :integer_at) },
      "method.source_range.before_4.1" => -> { absent("".method(:size), :source_range) },
      "unbound_method.source_range.before_4.1" => -> { absent(String.instance_method(:size), :source_range) },
      "proc.source_range.before_4.1" => -> { absent(-> {}, :source_range) },
      "proc.refined.before_4.1" => -> { absent(-> {}, :refined) },
      "thread.backtrace.location.source_range.before_4.1" => -> { absent(locations.first, :source_range) },
      "ractor.alive?.before_4.1" => -> { assert(!Ractor.method_defined?(:alive?) && !Ractor.private_method_defined?(:alive?), "Ractor unexpectedly defines #alive?") },
      "ruby_vm.iseq.node_id.before_4.1" => -> { absent(RubyVM::InstructionSequence.compile("1"), :node_id) },
      "ruby_vm.iseq.source_hash.before_4.1" => -> { absent(RubyVM::InstructionSequence.compile("1"), :source_hash) },
      "ruby_vm.yjit.max_compile_time_ns.before_4.1" => -> {
        assert(defined?(RubyVM::YJIT), "RubyVM::YJIT is not defined")
        absent(RubyVM::YJIT, :max_compile_time_ns)
      },
      "ruby_vm.yjit.max_compile_time_ns=.before_4.1" => -> {
        assert(defined?(RubyVM::YJIT), "RubyVM::YJIT is not defined")
        absent(RubyVM::YJIT, :max_compile_time_ns=)
      },
      "ruby_vm.yjit.total_compile_time_ns.before_4.1" => -> {
        assert(defined?(RubyVM::YJIT), "RubyVM::YJIT is not defined")
        absent(RubyVM::YJIT, :total_compile_time_ns)
      },
      "errors.abstract_method_error.before_4.1" => -> {
        assert(!Object.const_defined?(:AbstractMethodError), "AbstractMethodError unexpectedly defined")
      },
      "array.find_index.offset.before_4.1" => -> {
        %i[find_index index].each do |name|
          assert([1, 2, 1].public_send(name, 1) == 0, "Array##{name} result differs")
          rejects(ArgumentError) { [1, 2].public_send(name, 1, offset: 0) }
        end
      },
      "array.rindex.offset.before_4.1" => -> {
        assert([1, 2, 1].rindex(1) == 2, "Array#rindex result differs")
        rejects(ArgumentError) { [1, 2].rindex(1, offset: 0) }
      },
      "dir.mkdir.keywords.before_4.1" => -> {
        Dir.mktmpdir("rbs-shifter-dir") do |dir|
          target = File.join(dir, "child")
          rejects(TypeError) { Dir.mkdir(target, parents: false) }
          rejects(TypeError) { Dir.mkdir(target, perm: 0o755) }
          rejects(TypeError) { Dir.mkdir(target, nil) }
        end
      },
      "dir.delete.keywords.before_4.1" => -> {
        Dir.mktmpdir("rbs-shifter-dir") do |dir|
          target = File.join(dir, "missing")
          %i[delete rmdir unlink].each do |name|
            rejects(ArgumentError) { Dir.public_send(name, target, parents: false) }
            rejects(ArgumentError) { Dir.public_send(name, target, ignore_non_empty: true) }
          end
        end
      },
      "file.unlink.recursive.before_4.1" => -> {
        Dir.mktmpdir("rbs-shifter-file") do |dir|
          target = File.join(dir, "missing")
          %i[unlink delete].each do |name|
            rejects(TypeError) { File.public_send(name, target, recursive: false) }
          end
        end
      },
      "gc.profiler.raw_data.options.before_4.1" => -> {
        rejects(ArgumentError) { GC::Profiler.raw_data(limit: 1) }
        rejects(ArgumentError) { GC::Profiler.raw_data(since: 0) }
      },
      "gc.start.global.before_4.1" => -> {
        error = captured { GC.start(global: false) }
        assert(error.is_a?(ArgumentError) && error.message.include?("global"), "expected unknown keyword :global, got #{error.inspect}")
      },
      "gc.garbage_collect.global.before_4.1" => -> {
        error = captured { Class.new { include GC }.new.__send__(:garbage_collect, global: false) }
        assert(error.is_a?(ArgumentError) && error.message.include?("global"), "expected unknown keyword :global, got #{error.inspect}")
      },
      "gc.stat.process.before_4.1" => -> { rejects(ArgumentError) { GC.stat(:count, process: false) } },
      "module.method_defined?.include_all.before_4.1" => -> { rejects(ArgumentError) { String.method_defined?(:size, true, true) } },
      "ractor.receive.timeout.before_4.1" => -> { assert(Ractor.instance_method(:receive).arity == 0, "Ractor#receive arity differs") },
      "ractor.self.receive.timeout.before_4.1" => -> { rejects(ArgumentError) { Ractor.receive(timeout: 0) } },
      "string.tr.hash.before_4.1" => -> { rejects(ArgumentError) { "abc".tr({ "a" => "b" }) } },
      "string.tr!.hash.before_4.1" => -> { rejects(ArgumentError) { (+"abc").tr!({ "a" => "b" }) } },
      "io.buffer.before_4.1" => -> {
        assert(IO::Buffer.const_defined?(:LOCKED), "IO::Buffer::LOCKED missing")
        assert(!IO::Buffer.const_defined?(:Storage), "IO::Buffer::Storage unexpectedly defined")
        assert(!IO::Buffer.const_defined?(:Slice), "IO::Buffer::Slice unexpectedly defined")
        assert(!IO::Buffer.const_defined?(:MAP_ALIGNMENT), "IO::Buffer::MAP_ALIGNMENT unexpectedly defined")
        assert(!IO::Buffer.const_defined?(:VERSION), "IO::Buffer::VERSION unexpectedly defined")
        buf = IO::Buffer.new(16)
        %i[external? internal? mapped? private? shared? resize transfer free].each do |name|
          assert(buf.respond_to?(name), "IO::Buffer##{name} missing")
        end
        %i[advance bit_count source].each { |name| absent(buf, name) }
        assert(buf.slice.instance_of?(IO::Buffer), "IO::Buffer#slice must return IO::Buffer")
        buf.free
      },
      "dir.entry_type.before_4.1" => -> {
        absent(Dir, :scan)
      },
      "class.initialize.before_4.1" => -> {
        assert(Class.private_instance_methods(false).include?(:initialize), "Class#initialize missing")
        assert(Class.new(Array) < Array, "Class.new(superclass) failed")
      },
      "hash.ruby2_keywords_hash.before_4.1" => -> {
        assert(Hash.respond_to?(:ruby2_keywords_hash), "Hash.ruby2_keywords_hash missing")
      },
      "hash.ruby2_keywords_hash?.before_4.1" => -> {
        assert(Hash.respond_to?(:ruby2_keywords_hash?), "Hash.ruby2_keywords_hash? missing")
      },
      "module.ruby2_keywords.before_4.1" => -> {
        assert(Module.private_instance_methods(false).include?(:ruby2_keywords), "Module#ruby2_keywords missing")
      },
      "proc.ruby2_keywords.before_4.1" => -> {
        assert(Proc.instance_methods(false).include?(:ruby2_keywords), "Proc#ruby2_keywords missing")
      },
      "ractor.self.select.before_4.0" => -> {
        expected = [[:rest, :ractors], [:key, :yield_value], [:key, :move]]
        assert(Ractor.method(:select).parameters == expected, "Ractor.select parameters differ: #{Ractor.method(:select).parameters.inspect}")
      },
      "ractor.port.before_4.0" => -> { assert(!Ractor.const_defined?(:Port), "Ractor::Port unexpectedly defined") },
      "ractor.self.shareable_proc.before_4.0" => -> { absent(Ractor, :shareable_proc) },
      "ractor.self.shareable_lambda.before_4.0" => -> { absent(Ractor, :shareable_lambda) },
      "ractor.default_port.before_4.0" => -> { absent(Ractor.current, :default_port) },
      "ractor.join.before_4.0" => -> { absent(Ractor.current, :join) },
      "ractor.monitor.before_4.0" => -> { absent(Ractor.current, :monitor) },
      "ractor.unmonitor.before_4.0" => -> { absent(Ractor.current, :unmonitor) },
      "ractor.value.before_4.0" => -> { absent(Ractor.current, :value) },
      "ractor.self.receive_if.before_4.0" => -> {
        assert(Ractor.singleton_class.public_method_defined?(:receive_if), "Ractor.receive_if missing")
        assert(Ractor.method(:receive_if).parameters == [[:block, :b]], "Ractor.receive_if parameters differ")
      },
      "ractor.self.yield.before_4.0" => -> {
        assert(Ractor.singleton_class.public_method_defined?(:yield), "Ractor.yield missing")
        assert(Ractor.method(:yield).parameters == [[:req, :obj], [:key, :move]], "Ractor.yield parameters differ")
      },
      "ractor.close_incoming.before_4.0" => -> {
        assert(Ractor.public_method_defined?(:close_incoming) && Ractor.instance_method(:close_incoming).arity == 0, "Ractor#close_incoming differs")
      },
      "ractor.close_outgoing.before_4.0" => -> {
        assert(Ractor.public_method_defined?(:close_outgoing) && Ractor.instance_method(:close_outgoing).arity == 0, "Ractor#close_outgoing differs")
      },
      "ractor.take.before_4.0" => -> {
        assert(Ractor.public_method_defined?(:take) && Ractor.instance_method(:take).arity == 0, "Ractor#take differs")
      },
      "ractor.self._require.before_3.4" => -> { introduced(Ractor, :_require) {} },
      "ractor.self.aref.before_3.4" => -> {
        introduced(Ractor, :[]) { assert(Ractor[:rbs_shifter_probe_missing].nil?, "Ractor.[] differs") }
      },
      "ractor.self.aset.before_3.4" => -> {
        introduced(Ractor, :[]=) { assert((Ractor[:rbs_shifter_probe] = 1) == 1 && Ractor[:rbs_shifter_probe] == 1, "Ractor.[]= differs") }
      },
      "ractor.self.main?.before_3.4" => -> { introduced(Ractor, :main?) { assert(Ractor.main? == true, "Ractor.main? differs") } },
      "ractor.self.store_if_absent.before_3.4" => -> {
        introduced(Ractor, :store_if_absent) do
          assert(Ractor.store_if_absent(:rbs_shifter_probe_store) { |value| value.nil? ? :stored : :unexpected } == :stored, "Ractor.store_if_absent differs")
        end
      },
      "ractor.aref.deprecation.before_3.4" => -> {
        assert(Ractor.public_method_defined?(:[]) && Ractor.current[:rbs_shifter_probe_missing].nil?, "Ractor#[] differs")
        assert(Ractor.respond_to?(:[]) == (@branch != "3.3"), "Ractor.[] replacement availability differs")
      },
      "ractor.aset.deprecation.before_3.4" => -> {
        assert(Ractor.public_method_defined?(:[]=) && (Ractor.current[:rbs_shifter_probe_instance] = 2) == 2, "Ractor#[]= differs")
        assert(Ractor.respond_to?(:[]=) == (@branch != "3.3"), "Ractor.[]= replacement availability differs")
      },
      "ruby.module.before_4.0" => -> { assert(!Object.const_defined?(:Ruby), "Ruby unexpectedly defined") },
      "encoding.unicode_version.before_4.0" => -> {
        assert(!Encoding.const_defined?(:UNICODE_VERSION), "Encoding::UNICODE_VERSION unexpectedly defined")
      },
      "ruby_vm.rjit.enabled?.before_4.0" => -> {
        assert(defined?(RubyVM::RJIT) && [true, false].include?(RubyVM::RJIT.enabled?), "RubyVM::RJIT.enabled? differs")
      },
      "ruby_vm.rjit.enable.before_4.0" => -> {
        assert(defined?(RubyVM::RJIT) && RubyVM::RJIT.method(:enable).parameters.empty?, "RubyVM::RJIT.enable differs")
      },
      "refinement.refined_class.before_3.4" => -> {
        refinement = Module.new { refine(String) {} }.refinements.first
        if @branch == "3.3"
          previous = Warning[:deprecated]
          Warning[:deprecated] = false
          begin
            assert(Refinement.public_method_defined?(:refined_class) && refinement.refined_class.equal?(String), "Refinement#refined_class differs")
          ensure
            Warning[:deprecated] = previous
          end
        else
          absent(refinement, :refined_class)
        end
      },
      "ruby_vm.ast.node.locations.before_3.4" => -> {
        node = RubyVM::AbstractSyntaxTree.parse("1")
        introduced(node, :locations) { assert(node.locations.all? { |location| location.is_a?(RubyVM::AbstractSyntaxTree::Location) }, "Node#locations differs") }
      },
      "ruby_vm.ast.location.before_3.4" => -> {
        assert(RubyVM::AbstractSyntaxTree.const_defined?(:Location) == (@branch != "3.3"), "RubyVM::AbstractSyntaxTree::Location availability differs")
      },
      "thread.each_caller_location.arguments.before_3.4" => -> {
        if @branch == "3.3"
          rejects(ArgumentError) { Thread.each_caller_location(0) { |_location| } }
        else
          frames = []
          Thread.each_caller_location(0, 1) { |location| frames << location }
          assert(frames.length == 1 && frames.first.is_a?(Thread::Backtrace::Location), "Thread.each_caller_location(start, length) differs")
        end
      },
      "warning.category.strict_unused_block.before_3.4" => -> {
        %i[deprecated experimental performance].each { |category| assert([true, false].include?(Warning[category]), "Warning[#{category.inspect}] differs") }
        if @branch == "3.3"
          rejects(ArgumentError) { Warning[:strict_unused_block] }
        else
          assert([true, false].include?(Warning[:strict_unused_block]), "Warning[:strict_unused_block] differs")
        end
      },
      "io.buffer.int128.before_4.0" => -> {
        assert(IO::Buffer.size_of(:u64) == 8 && IO::Buffer.size_of(:S64) == 8, "IO::Buffer.size_of differs for 64-bit types")
        %i[u128 U128 s128 S128].each { |type| rejects(ArgumentError) { IO::Buffer.size_of(type) } }
      },
      "file.stat.birthtime.before_4.0" => -> {
        stat = File.stat(__FILE__)
        assert(!stat.respond_to?(:birthtime), "File::Stat#birthtime is unexpectedly implemented")
        rejects(NotImplementedError) { stat.birthtime }
        assert(File.birthtime(__FILE__).is_a?(Time), "File.birthtime differs")
      },
      "range.step.non_numeric.before_3.4" => -> {
        assert((1..5).step(2).is_a?(Enumerator::ArithmeticSequence) && ("a".."e").step(2).to_a == %w[a c e], "Range#step with an integer differs")
        if @branch == "3.3"
          rejects(TypeError) { ("a".."aaa").step("a").first(1) }
        else
          assert(("a".."aaa").step("a").to_a == %w[a aa aaa], "Range#step with a non-numeric step differs")
        end
      }
    }
    %i[bit_clear bit_count bit_flip bit_get bit_index bit_put bit_set bit_set?
       bitwise_and bitwise_and! bitwise_not bitwise_not! bitwise_or bitwise_or!
       bitwise_xor bitwise_xor!].each do |name|
      checks["string.#{name}.before_4.1"] = -> { absent("", name) }
    end
    { "strip" => "value", "lstrip" => "value \t", "rstrip" => " \tvalue" }.each do |name, expected|
      [false, true].each do |bang|
        method = "#{name}#{bang ? '!' : ''}"
        id = "string.#{name}#{bang ? '_' : ''}.before_4.0"
        checks[id] = -> {
          value = +" \tvalue \t"
          result = value.public_send(method)
          assert(result == expected, "#{method} returned #{result.inspect}")
          if bang
            assert(result.equal?(value), "#{method} did not return receiver")
            assert(value.public_send(method).nil?, "#{method} should return nil when unchanged")
          else
            assert(value == " \tvalue \t", "#{method} mutated receiver")
          end
          rejects(ArgumentError) { value.public_send(method, "x") }
        }
      end
    end
    checks
  end
end

begin
  raise RuntimeChecks::Failure, "usage: ruby script/check-runtime.rb ROOT BRANCH" unless ARGV.length == 2
  root = Pathname(ARGV.fetch(0))
  branch = ARGV.fetch(1)
  manifest_text = root.join("manifest.json").read
  manifest = JSON.parse(manifest_text)
  target = manifest.fetch("targets").fetch(branch)
  version = target.fetch("ruby_version")
  unless %w[3.3 3.4].include?(branch) && version.is_a?(String) && /\A#{Regexp.escape(branch)}\.\d+\z/.match?(version)
    raise RuntimeChecks::Failure, "unsupported manifest target #{branch.inspect}: #{version.inspect}"
  end
  unless RUBY_ENGINE == "ruby" && RUBY_VERSION == version && /\Ax86_64-linux(?:-|\z)/.match?(RUBY_PLATFORM)
    raise RuntimeChecks::Failure, "unsupported runtime: need CRuby #{version} on Linux x86_64; got #{RUBY_ENGINE} #{RUBY_VERSION} #{RUBY_PLATFORM}"
  end
  rules_text = Pathname(__dir__).join("../rules/core.json").read
  rules = JSON.parse(rules_text)
  unless manifest.fetch("rules_revision") == Digest::SHA256.hexdigest(rules_text) && rules.fetch("targets").fetch(branch).fetch("ruby_version") == version
    raise RuntimeChecks::Failure, "manifest does not match bundled rules and target version"
  end
  active = rules.fetch("rules").select { |rule| rule.fetch("targets").include?(branch) }.map { |rule| rule.fetch("id") }
  unless target.fetch("applied_rules") == active && active.uniq == active && !active.empty?
    raise RuntimeChecks::Failure, "manifest applied_rules differ from active bundled rules"
  end
  probes = RuntimeChecks.new(branch).probes
  missing = rules.fetch("rules").map { |rule| rule.fetch("id") } - probes.keys
  raise RuntimeChecks::Failure, "missing runtime probes: #{missing.join(', ')}" unless missing.empty?
  results = probes.map do |id, probe|
    begin
      Timeout.timeout(10) { probe.call }
      { "id" => id, "passed" => true }
    rescue StandardError => error
      warn "#{id}: #{error.class}: #{error.message}"
      { "id" => id, "passed" => false, "error" => "#{error.class}: #{error.message}" }
    end
  end
  passed = results.all? { |result| result.fetch("passed") }
  puts JSON.pretty_generate({
    "manifest_sha256" => Digest::SHA256.hexdigest(manifest_text),
    "target" => branch, "ruby_version" => RUBY_VERSION, "platform" => "x86_64-linux",
    "ruby_platform" => RUBY_PLATFORM, "checked_rules" => active,
    "probes" => results, "runtime" => passed, "consumer" => false, "coverage_review" => false
  })
  exit(passed ? 0 : 1)
rescue StandardError => error
  warn "runtime check failed: #{error.class}: #{error.message}"
  exit 1
end
