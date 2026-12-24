# Support maintained stable Ruby branches

RBS Shifter targets older stable Ruby branches in normal or security maintenance, as listed in [Ruby Maintenance Branches](https://www.ruby-lang.org/en/downloads/branches/). Preview and EOL branches are outside the support scope. This keeps support aligned with Ruby's maintenance policy instead of maintaining an open-ended list of old versions.

Ruby now calls the second phase legacy maintenance and includes selected bug fixes in that phase. Branches in legacy maintenance remain eligible.

Developers may generate a preview target from an explicit rules file to review upcoming core API changes. The default build selects maintained stable targets, and publication checks reject preview targets. The manifest records the exact preview release, or the pinned development commit with its numeric version, so runtime evidence can be tied to it.
