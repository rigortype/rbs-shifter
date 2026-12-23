# Keep APIs promoted from standard libraries in the shifted core

Source RBS declares these in core because a newer Ruby moved them there, while the targets still provide them from standard libraries:

- `Set`, autoloaded on 3.3 and 3.4.
- `Pathname` and `Kernel#Pathname`, which need `require "pathname"` on both.
- `Time#xmlschema` and its `iso8601` alias, which need `require "time"` on 3.3.
- `Thread::Monitor`, `Thread::Monitor::ConditionVariable`, and the `Monitor` alias, which describe Ruby 4.1. On both targets `require "monitor"` defines the same class as `Monitor`, with `MonitorMixin::ConditionVariable`.

We keep these signatures in the shifted core for those targets.

The Source RBS library signatures no longer declare the promoted members. `stdlib/pathname` holds only four methods and a constant. `stdlib/time` aliases `rfc3339` to an `xmlschema` it expects core to supply. `stdlib/monitor` reopens `Thread::Monitor` to add aliases and aliases `MonitorMixin::ConditionVariable` to the core class, and `stdlib/logger` depends on it. Removing the core signatures would leave `Pathname` almost empty and make `Time` and `Thread::Monitor` fail to build for any project that loads those libraries with Source RBS (ADR-17). Restoring them would mean shifting standard library signatures, which is outside the first release (ADR-2, ADR-25).

The cost is that a checker accepts these APIs in a program that never requires the library, and accepts the constant `Thread::Monitor`, which no target defines. Reflection on CRuby 3.3.14 and 3.4.13 with the libraries loaded found that the public methods of `Set`, `Pathname`, and `Monitor` match the kept signatures.

A test builds every definition of each shifted core together with every Source RBS library, so a rule that breaks a library signature fails the suite.
