# Implementation status

Checked on 2026-12-24.

## Working development baseline

- Strict RBS syntax-tree transformations support adding, removing, and replacing
  members and declarations. Missing, changed, or ambiguous preconditions fail.
- Source RBS is 4.4.0 and the source API baseline is Ruby 4.0.10. The 123 rules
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
- `script/check-upstream.rb` reports which rules stop applying on the unreleased
  upstream signatures, and which declarations differ from Source RBS. The
  weekly job runs it against ruby/rbs `master` and never fails on a difference.

## Observed verification

- The full suite passed on CRuby 4.0.10 on macOS arm64: 93 tests and 901 assertions.
  It builds every Source RBS library signature on each shifted core.
- All 123 native API probes passed on CRuby 3.3.14 and 3.4.13 on Linux x86_64,
  in the official `ruby` container images.
- The [core coverage review](coverage-review.md) compared each generated core
  with its Target Ruby by reflection, with older upstream signatures, and with
  the Ruby 3.4 and 4.0 NEWS. Every difference it found has a rule or a recorded
  reason. It lists what it did not review.
- `script/check-consumer.rb` passed on both targets with Rigor 0.5.1 and RBS
  4.4.0 on Ruby 4.0.10 on Linux x86_64: 18 accept and reject cases, and every
  definition built with every library signature. CI does not run this check.

## Work required before a production release

- The coverage review was approved on 2026-12-24 and `unresolved` in
  `rules/core.json` is empty.
- Each release candidate needs runtime and consumer results and an approved
  evidence report for its exact manifest, checked with `release-check`.
- The gem version is still a prerelease. Nothing has been published.
