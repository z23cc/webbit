# webbit

An agent-first Web framework for MoonBit (`moonc v1.0.0-rc2`).

## Current Status (Phase 0 Prototype)

Phase 0 validates the two core architectural foundations across `native`, `js`, and `wasm-gc` with zero third-party dependencies in the core packages:

- `schema/`: Single-source bidirectional macro-less schema DSL (`ObjectBuilder[S]`) generating Draft 2020-12 JSON Schema, multi-error RFC 6901 JSON Pointer decoding, wire encoding, and secret-safe trace redaction.
- `contract/`: Target-neutral `OpSpec[I, O, E]`, orthogonal `Effect` + `idempotent`, `Fault`, and `IntoFault`.
- `core/`: Sans-IO `App[Env]`, bounded generic `bind` type erasure, narrow `PolicyError`, async trait objects (`&IdempotencyStore`, `&TraceSink`), `App::verify()`, and scope-filtered progressive discovery.
- `phase0_probe/`: Native `moonbitlang/async` integration tests proving cancellation bypasses domain/policy catches with zero dirty writes, cross-transport idempotent replay, digest mismatch rejection, and reauthorization checks.

See `AGENTS.md` for verified MoonBit 1.0-rc2 conventions and verification commands.
