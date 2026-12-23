# Keep APIs promoted from standard libraries in the shifted core

Source RBS declares `Set`, `Pathname`, `Kernel#Pathname`, and `Time#xmlschema` with its `iso8601` alias in core, because Ruby 4.0 and 3.4 moved them there. The targets still provide them from standard libraries: `Set` is autoloaded on 3.3 and 3.4, `Pathname` needs `require "pathname"` on both, and `Time#xmlschema` needs `require "time"` on 3.3. We keep these signatures in the shifted core for those targets.

The Source RBS library signatures no longer declare the promoted members. `stdlib/pathname` holds only four methods and a constant, and `stdlib/time` aliases `rfc3339` to an `xmlschema` it expects core to supply. Removing the core signatures would leave `Pathname` almost empty and make `Time` fail to build for any project that loads those libraries with Source RBS (ADR-17). Restoring them would mean shifting standard library signatures, which is outside the first release (ADR-2, ADR-25).

The cost is that a checker accepts `Pathname` on 3.3 and 3.4, and `Time#xmlschema` on 3.3, in a program that never requires the library. Reflection on CRuby 3.3.14 and 3.4.13 with the libraries loaded found no difference in the public methods of the three classes, so the kept signatures match the target APIs once the library is loaded.
