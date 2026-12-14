# Public API freeze

`0.2.sha256` records the public MoonBit interfaces for the 0.2 release
series (`0.1.sha256` is retained as the historical 0.1 baseline). `python3 scripts/verify_packages.py` extracts the candidate archives,
generates their interfaces and checks both the `.mbti` snapshots and this
baseline. The baseline covers the core packages on native, JS and wasm-gc
and the runtime on native. The experimental JS browser bridge has its own
`browser.js.mbti` snapshot. Its shared declarations are also captured in
the native and wasm-gc browser checksums.

Each checksum identifies one target and package. It hashes the UTF-8
interface after trimming each line and dropping blank lines and standalone
comments. Declaration order, visibility, types, trait methods, enum cases
and derives are preserved. Checksums detect interface changes and require
review even for compatible additions. Behavior is checked by the existing
consumer and ledger tests.

For an intentional change, regenerate the `.mbti` snapshots with `moon info`
and review the public diff against the compatibility promise in the root
README. Run `python3 scripts/verify_packages.py` to see the proposed checksum
diff. For a compatible change, include the matching checksum update so
reviewers can confirm it against the `.mbti` diff. A breaking change requires
a new minor release with migration guidance. Use the reported checksums to
create the new series file and retain the previous series baseline. Run the
package check again after updating the baseline.

For a JS-only browser change, review the generated
`_build/js/debug/check/z23cc/webbit/browser/browser.mbti` after running
`moon info --target native,js,wasm-gc`, then copy it to `browser.js.mbti`
in this directory. JS-only changes need no checksum update.
