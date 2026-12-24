# Core coverage review

Reviewed on 2026-12-24 against Source RBS 4.4.0, CRuby 3.3.14 and 3.4.13 on Linux x86_64 (official `ruby` container images, `linux/amd64`).

This records the evidence for the coverage review that ADR-7 and ADR-8 require. USAMI Kenta approved it on 2026-12-24, including the decisions under "Decisions for the reviewer" and the limits under "Not reviewed", and `unresolved` in `rules/core.json` was cleared. A change to the rules, targets, or Source RBS needs a new review.

An adversarial review of the first version of this document found four defects it had missed: a broken `monitor` library signature, two type aliases, and a wrong deprecation annotation. They are fixed, and the method below now covers what let them through. The limits under "Not reviewed" still apply, so this review does not prove that no difference remains.

## Method

1. **Reflection.** `script/audit-dump.rb` dumps the names, visibility, ancestors, and parameter shapes of a core signature root. `script/audit-runtime.rb` compares a dump with the running Ruby. Each generated target core was compared on its exact Target Ruby. Findings that CRuby 4.0.10 also shows against the unshifted Source RBS were subtracted as upstream inaccuracies. The comparison was repeated with `set` and `pathname` loaded.
2. **Signature history.** `script/audit-diff.rb` compared each generated core with the upstream core of RBS 3.4.4 (Ruby 3.3) and RBS 3.9.5 (Ruby 3.4). It reports changed type aliases, changed interfaces, and changed parameter envelopes, which reflection cannot see.
3. **NEWS.** Every section of the Ruby 3.4 and 4.0 NEWS that can affect core was checked against the rules: language changes, core classes updates, compatibility issues, implementation improvements, JIT, and miscellaneous changes.
4. **Library signatures.** Every definition of each generated core was built together with every Source RBS library signature and compared with the unshifted core. The test suite repeats this check.

```sh
bundle exec ruby script/audit-dump.rb "$(bundle exec ruby -rrbs -e 'print RBS::EnvironmentLoader::DEFAULT_CORE_ROOT')" > source.json
bundle exec ruby script/audit-dump.rb build/data/3.4/core > 3.4.json
ruby script/audit-runtime.rb source.json > source.jsonl                   # on CRuby 4.0.10
ruby script/audit-runtime.rb --subtract source.jsonl 3.4.json             # on CRuby 3.4.13
ruby script/audit-diff.rb rbs-3.9.5.json 3.4.json                         # dump of the RBS 3.9.5 core
```

Reflection reports existence, visibility, and parameter shape. It does not check return types or behaviour, and it reports nothing for a C method with a variable arity. It reports a parameter mismatch only when the signature accepts a call the runtime rejects, not the reverse.

## Differences that became rules

| Difference | Targets | Rules |
| --- | --- | --- |
| Ractor before the Ruby 4.0 redesign: no `Ractor::Port`, `#default_port`, `#join`, `#value`, `#monitor`, `#unmonitor`, `.shareable_proc`, `.shareable_lambda`; `.yield`, `.receive_if`, `#take`, `#close_incoming`, `#close_outgoing` exist; `.select` takes `yield_value:` and `move:` | 3.3, 3.4 | `ractor.*.before_4.0` |
| `Ractor._require`, `.[]`, `.[]=`, `.main?`, `.store_if_absent` were added in 3.4, when `Ractor#[]` and `#[]=` became obsolete | 3.3 | `ractor.*.before_3.4` |
| The `Ruby` module was defined in 4.0 | 3.3, 3.4 | `ruby.module.before_4.0` |
| `Encoding::UNICODE_VERSION` was added in 4.0 | 3.3, 3.4 | `encoding.unicode_version.before_4.0` |
| `RubyVM::RJIT.enabled?` and `.enable` existed until RJIT was removed in 4.0 | 3.3, 3.4 | `ruby_vm.rjit.*.before_4.0` |
| `Refinement#refined_class` was removed in 3.4 | 3.3 | `refinement.refined_class.before_3.4` |
| `RubyVM::AbstractSyntaxTree::Location` and `Node#locations` were added in 3.4 | 3.3 | `ruby_vm.ast.*.before_3.4` |
| `Thread.each_caller_location` took no arguments before 3.4 | 3.3 | `thread.each_caller_location.arguments.before_3.4` |
| `Range#step` rejected a non-numeric step before 3.4 | 3.3 | `range.step.non_numeric.before_3.4` |
| The `:strict_unused_block` warning category was added in 3.4 | 3.3 | `warning.category.strict_unused_block.before_3.4` |
| `IO::Buffer` accepts the 128-bit integer types only from 4.0 | 3.3, 3.4 | `io.buffer.int128.before_4.0` |
| `File::Stat#birthtime` is not implemented on Linux before 4.0 | 3.3, 3.4 | `file.stat.birthtime.before_4.0` |

Corrections to earlier rules:

- `ractor.port.receive.timeout.before_4.1` kept `Ractor::Port` on both targets while its probe asserted that the class is absent. `ractor.port.before_4.0` replaces it.
- The `Ractor.select` replacement `(?) -> Array[untyped]` is replaced by the signature from RBS 3.9.5.
- `object_space._id2ref.before_4.1` no longer marks the method deprecated. It warns only from Ruby 4.0, and its probe now checks that the targets print no warning.
- The three rules that removed `Thread::Monitor`, its `ConditionVariable`, and the `Monitor` alias are withdrawn (ADR-28). They made the Source RBS `monitor` and `logger` signatures fail to build.

## Differences that need no rule

- **`Set`, `Pathname`, `Time#xmlschema`, `Time#iso8601`, `Monitor`.** Kept in core (ADR-28). With the libraries loaded, their public methods match on both targets. `Set` on the targets also has `pretty_print`, `pretty_print_cycle`, the protected `flatten_merge`, the private `do_with_enum`, and the constants `VERSION` and `InspectKey`, none of which upstream has declared. Passing arguments to `Set#to_set` and `Enumerable#to_set` was deprecated in 4.0, but upstream has never declared those arguments.
- **Fiber scheduler hooks.** Source RBS core declares no `Fiber::Scheduler` interface, so the hooks added in 3.4 and 4.0 have no signature to shift.
- **`Range#size`, `Range#overlap?`, `Range#max`, `Range#to_set`.** Behaviour changed in 3.4 and 4.0. The Source RBS return types already cover the values the targets return.
- **`Integer#**` and `Rational#**`.** The targets can return `Float` for a large result. The Source RBS return types include it.
- **`IO.select`, `Kernel#open`, `Kernel#Float`, `String#to_f`, `Hash#inspect`, `Set#inspect`, backtrace and error message formats, `Proc#parameters`, `Binding#local_variables`, `Object#singleton_method`, `Symbol#to_s`.** Behaviour changed without a change to parameters or return types.
- **`IO#nread`, `IO#ready?`, `Random::Formatter` methods.** Standard library extensions, absent from core on the targets.
- **Private `RubyVM::YJIT` helpers** (`add_yjit_hook`, `call_yjit_hooks` on 3.4; `total_exit_count`, `print_sorted_cfunc_calls` on 3.3). Undocumented internals.
- **`Class#json_creatable?`.** Defined by the `json` library that RubyGems loads, not by core.
- **`RubyVM::YJIT.enable`.** The runtime also takes `log:` on 3.4 and 4.0, and `mem_size:` and `call_threshold:` on 4.0. Upstream declares only `stats:`, which every target accepts.
- **Other type alias and interface changes since RBS 3.9.5** (`Kernel::redirect_fd`, `Method::param_types`, `Signal::trap_command`, `Time::subsec_unit`, `_Reader`, and new helper aliases). Upstream corrections that hold on the targets.

## Decisions for the reviewer

- **`File::Stat#birthtime`.** Removed for both targets. It raises `NotImplementedError` on Linux for 3.3 and 3.4; Ruby 4.0 added it through `statx`. Linux x86_64 is the only guaranteed platform (ADR-24). The signature therefore rejects the method on macOS, where those Ruby versions do implement it. `File.birthtime` and `File#birthtime` work on Linux and stay.
- **Bundled RubyGems.** RubyGems 3.5 and 3.6, bundled with the targets, still define deprecated APIs that RubyGems 4 removed, such as `Gem::Specification#has_rdoc`, `Gem::Platform.match`, and `Gem::ConfigMap`. Upstream declares none of them and RubyGems can be updated independently of Ruby, so no rule restores them.
- **Promoted library APIs.** ADR-28 accepts that a checker cannot report a missing `require` for them, and that it accepts the constant `Thread::Monitor`.
- **Upstream inaccuracies.** A signature that is wrong on a target and equally wrong on Ruby 4.0 is left as upstream wrote it. No ADR states this scope yet.

## Not reviewed

- The 63 methods whose parameter envelope changed since RBS 3.9.5 were each judged from the envelope and NEWS.
- Methods whose types changed without a change to the envelope, including return types, are not reported by any of the tools and were not read one by one.
- The content of each evidence page was not re-read for every rule; all evidence URLs resolve.

## Validation of the candidate

- Tests: 93 runs, 901 assertions, 0 failures.
- Runtime: all 123 probes pass on CRuby 3.3.14 and on 3.4.13, both `x86_64-linux`.
- Consumer: `script/check-consumer.rb` passes on both targets with Rigor 0.5.1 and RBS 4.4.0 on Ruby 4.0.10, `x86_64-linux`. All 18 cases pass, the unshifted core gives the opposite answer for each, and every definition builds with every library signature.
- Rigor does not report unknown constants, calls on `untyped` receivers, `Integer#bit_count` on a literal, or the removed `capacity:` and `size:` keywords, so those rules have runtime evidence only (ADR-27).
- Rigor 0.5.1 loads several core overlays whatever the selected core. They accept any `Range#step` argument and declare `Class#descendants`, `#source_range`, and `IO::Buffer#bit_count`, so Rigor does not report those on 3.3 or 3.4 and the matching rules have runtime evidence only (ADR-27). Rigor `master` at `89301496b` already reports the last two; the first two are rigortype/rigor#4204.
- Neither version reports an unknown keyword argument, so removed keywords such as `ObjectSpace.garbage_collect(global:)` also have runtime evidence only. An earlier version of this document attributed that one to an overlay.
