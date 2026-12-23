# Implementation status

Checked on 2026-12-24.

## Working development baseline

- Strict RBS syntax-tree transformations support adding, removing, and replacing
  members and declarations. Missing, changed, or ambiguous preconditions fail.
- Source RBS is 4.4.0 and the source API baseline is Ruby 4.0.10. The 122 rules
  shift the core to CRuby 3.3.14 and 3.4.13. They cover Ruby 3.4 and 4.0
  differences and shift back the Ruby 4.1 signatures that RBS 4.4.0 contains.
- An opt-in rules file generates a preview target for Ruby 4.1.0 at a pinned
  development commit. Publication checks reject it.
- Generation produces all targets atomically, checks RBS references and types,
  checks reproducibility, and records source, rule, and output digests.
- The candidate gem contains the generated cores and upstream license notices.
- Explicit selection checks the exact RBS version, file set, checksums, and path
  confinement. Unsupported targets fail rather than selecting a fallback.
- The Rigor adapter exposes full-core replacement options with the recorded
  Target Ruby, independent of the Ruby that runs Rigor (ADR-27).
- Publication checks reject unresolved coverage and incomplete human-reviewed
  runtime or consumer evidence.
- A read-only updater detects changes to stable RBS, target Ruby patches, and
  maintenance status. A weekly CI job reports changes without editing rules.

## Observed verification

- The full suite passed on CRuby 4.0.10 on macOS arm64: 93 tests and 897 assertions.
  It builds every Source RBS library signature on each shifted core.
- All 122 native API probes passed on CRuby 3.3.14 and 3.4.13 on Linux x86_64,
  in the official `ruby` container images.
- The [core coverage review](coverage-review.md) compared each generated core
  with its Target Ruby by reflection, with older upstream signatures, and with
  the Ruby 3.4 and 4.0 NEWS. Every difference it found has a rule or a recorded
  reason. It lists what it did not review.
- `script/check-consumer.rb` ran Rigor 0.4.7 with RBS 4.4.0 on Ruby 4.0.10 on
  Linux x86_64. All 18 accept and reject cases passed on both targets. The check
  fails overall because `Enumerator::Lazy` does not build; see below.

## Work required before a production release

- Rigor 0.4.7's core overlay redeclares `Enumerator::Lazy#collect`, which RBS
  4.4.0 core declares. Consumer validation needs a Rigor release that supports
  RBS 4.4.0, then a rerun of `script/check-consumer.rb` on both targets.
- `File::Stat#birthtime` is not implemented on Linux for either target. Remove
  it, or record in an ADR why a platform-dependent method stays.
- A human reviewer must approve the coverage review, including the decisions it
  lists, before `unresolved` in `rules/core.json` is cleared.
- The reviewer then assembles release evidence for the exact candidate manifest
  and runs `release-check`. Nothing has been published.
