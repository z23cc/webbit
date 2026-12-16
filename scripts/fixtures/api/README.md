# Public API freeze

`0.6.sha256` records the public MoonBit interfaces for the 0.6 release
series (`0.1.sha256` through `0.5.sha256` are retained as historical baselines,
each pinning the API of the series it was released with). A released series
file is never rewritten: `0.5.sha256` pins `0.5.0` exactly as published, so an
interface change lands in a new series file beside it.
`python3 scripts/verify_packages.py` extracts the candidate archives,
generates their interfaces and checks both the `.mbti` snapshots and this
baseline. The baseline covers all `z23cc/webbit` core packages on native, JS
and wasm-gc and `z23cc/webbit_native/runtime` on native.

The independent experimental `z23cc/webbit_browser` module is decoupled from
the core release checksum series. Its canonical JS interface is verified
against `packages/webbit-browser/pkg.generated.mbti` (`preferred_target = "js"`),
and its portable `native`/`wasm-gc` interface is verified against
`browser.portable.mbti` in this directory.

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

For a `z23cc/webbit_browser` portable interface change, review the generated
`_build/native/debug/check/z23cc/webbit_browser/webbit_browser.mbti` after
running `moon info --target native,js,wasm-gc`, then copy it to
`browser.portable.mbti` in this directory. `webbit_browser` changes need no
core series checksum update.
