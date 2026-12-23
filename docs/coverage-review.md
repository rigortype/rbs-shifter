# Core coverage review

Reviewed on 2026-12-24 against Source RBS 4.4.0, CRuby 3.3.14 and 3.4.13 on Linux x86_64 (official `ruby` container images, `linux/amd64`).

This records the evidence for the coverage review that ADR-7 and ADR-8 require. A human reviewer must still approve it before `unresolved` in `rules/core.json` is cleared.

## Method

1. **Reflection.** `script/audit-dump.rb` dumps the names, visibility, ancestors, and parameter shapes of a core signature root. `script/audit-runtime.rb` compares a dump with the running Ruby. Each generated target core was compared on its exact Target Ruby. Findings that CRuby 4.0.10 also shows against the unshifted Source RBS were subtracted as upstream inaccuracies. The comparison was repeated with `set` and `pathname` loaded.
2. **Signature history.** Parameter shapes of each generated core were compared with the upstream core of RBS 3.4.4 (Ruby 3.3) and RBS 3.9.5 (Ruby 3.4) to find argument changes in methods implemented in C, which reflection cannot see.
3. **NEWS.** Every entry under "Core classes updates" and "Compatibility issues" in the Ruby 3.4 and 4.0 NEWS was checked against the rules.

```sh
bundle exec ruby script/audit-dump.rb "$(bundle exec ruby -rrbs -e 'print RBS::EnvironmentLoader::DEFAULT_CORE_ROOT')" > source.json
bundle exec ruby script/audit-dump.rb build/data/3.4/core > 3.4.json
ruby script/audit-runtime.rb source.json > source.jsonl                   # on CRuby 4.0.10
ruby script/audit-runtime.rb --subtract source.jsonl 3.4.json             # on CRuby 3.4.13
```

Reflection reports existence, visibility, and parameter shape. It does not check return types or behaviour, and it reports nothing for a C method with a variable arity.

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

The earlier `ractor.port.receive.timeout.before_4.1` rule kept `Ractor::Port` on both targets while its probe asserted that the class is absent. `ractor.port.before_4.0` replaces it. The earlier `Ractor.select` replacement, `(?) -> Array[untyped]`, is replaced by the signature from RBS 3.9.5.

## Differences that need no rule

- **`Set`, `Pathname`, `Time#xmlschema`, `Time#iso8601`.** Kept in core (ADR-28). With the libraries loaded, their public methods match on both targets. `Set` on the targets also has `pretty_print`, `pretty_print_cycle`, the protected `flatten_merge`, the private `do_with_enum`, and the constants `VERSION` and `InspectKey`, none of which upstream has declared. Passing arguments to `Set#to_set` and `Enumerable#to_set` was deprecated in 4.0, but upstream has never declared those arguments.
- **Fiber scheduler hooks.** Source RBS core declares no `Fiber::Scheduler` interface, so the hooks added in 3.4 and 4.0 have no signature to shift.
- **`Range#size`, `Range#overlap?`, `Range#max`, `Range#to_set`.** Behaviour changed in 3.4 and 4.0. The Source RBS return types already cover the values the targets return.
- **`Integer#**` and `Rational#**`.** The targets can return `Float` for a large result. The Source RBS return types include it.
- **`IO.select`, `Kernel#open`, `Kernel#Float`, `String#to_f`, `Hash#inspect`, `Set#inspect`, backtrace and error message formats, `Proc#parameters`, `Binding#local_variables`, `Object#singleton_method`, `Symbol#to_s`.** Behaviour changed without a change to parameters or return types.
- **`IO#nread`, `IO#ready?`, `Random::Formatter` methods.** Standard library extensions, absent from core on the targets.
- **Private `RubyVM::YJIT` helpers** (`add_yjit_hook`, `call_yjit_hooks` on 3.4; `total_exit_count`, `print_sorted_cfunc_calls` on 3.3). Undocumented internals.
- **`Monitor` and `Class#json_creatable?`.** Defined by libraries that RubyGems loads, not by core.

## Decisions for the reviewer

- **`File::Stat#birthtime`.** Not implemented on Linux for 3.3 and 3.4; Ruby 4.0 added it through `statx`. It works on macOS on every version. No rule removes it, because the signature would then reject valid code off Linux, but Linux x86_64 is the only guaranteed platform (ADR-24).
- **Bundled RubyGems.** RubyGems 3.5 and 3.6, bundled with the targets, still define deprecated APIs that RubyGems 4 removed, such as `Gem::Specification#has_rdoc`, `Gem::Platform.match`, and `Gem::ConfigMap`. Upstream declares none of them and RubyGems can be updated independently of Ruby, so no rule restores them.
- **Promoted library APIs.** ADR-28 accepts that a checker cannot report a missing `require` for them.

## Validation of the candidate

- Runtime: all 123 probes pass on CRuby 3.3.14 and on 3.4.13, both `x86_64-linux`.
- Consumer: `script/check-consumer.rb` ran Rigor 0.4.7 with RBS 4.4.0 on Ruby 4.0.10, `x86_64-linux`. All 23 accept and reject cases pass on both targets, and the unshifted core accepts the control cases. The check still fails: Rigor 0.4.7's core overlay redeclares `Enumerator::Lazy#collect`, which RBS 4.4.0 core now declares, so `Enumerator::Lazy` does not build. The same failure occurs with the unshifted core.
- Rigor does not report unknown constants, calls on `untyped` receivers, `Integer#bit_count` on a literal, or the removed `capacity:` and `size:` keywords, so those rules have runtime evidence only (ADR-27).
