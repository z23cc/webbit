# webbit-tsgen

Generate a strict TypeScript client contract from a webbit **Contract IR**
document. Runs on Bun with **zero npm dependencies** — no `package.json`, no
`node_modules`, not even `@types/bun` (the runtime members used are declared in
[`env.d.ts`](env.d.ts)).

It lives outside `packages/webbit/`, so the framework core keeps its
zero-dependency, zero-`extern "js"` purity guarantee.

## Why not `/openapi.json`

OpenAPI can only describe what HTTP carries. For a code generator that is three
losses:

- MCP-only operations have no path, so they are absent from the document.
- Each root `input_schema` is split across `parameters`, `requestBody` and query
  descriptions, so `required`, `enum`, bounds, defaults and `writeOnly` no
  longer sit in one place.
- `reconcile_ops`, `revision_pointer` and the per-operation fault catalog are
  not expressible at all.

`@wb.render_contract_ir` publishes all of it in one versioned document.

## Use

```sh
# Straight from the running service's registry.
moon run --target native examples/issues/cmd/contract_ir -- taskdesk \
  | bun run tools/webbit-tsgen/cli.ts - -o client/taskdesk.ts

# Or from a saved document.
bun run tools/webbit-tsgen/cli.ts contract-ir.json -o client/taskdesk.ts
```

## What it generates

For each operation, keyed by its wire name in an `Operations` interface:

| Member             | Meaning                                                             |
| ------------------ | ------------------------------------------------------------------- |
| `Input<N>`         | the whole root input schema, optional fields as `?:`                 |
| `Output<N>`        | the success payload                                                  |
| `FaultCode<N>`     | every declared and kernel fault code, as a union                     |
| `ReadablePointer<N>` | RFC 6901 pointers whose value the service can hand back            |
| `WriteOnlyPointer<N>` | pointers to `writeOnly` fields, which it never returns            |
| `ReconcileOp<N>`   | only the reads this operation declares for an unresolved write       |
| `RevisionPointer<N>` | the pointer carrying the revision the caller last observed         |

Plus an `operations` constant of `OpHandle` descriptors, narrowed with
`as const` so `reconcileOps` stays a literal tuple rather than `string[]`.

### The type-level secret boundary

A location is readable only when no `writeOnly` sits anywhere on its path *or*
anywhere in its subtree. Both halves matter: under a `.secret()` object every
pointer is write-only, and `@wb.nullable(secret)` emits
`anyOf: [{.., writeOnly: true}, null]` with no marker on the wrapper, so judging
a location by its own node alone would readmit a redacted value. A location that
somehow claims both sides fails the run rather than being guessed at.

Assigning a write-only pointer to `ReadablePointer` is a compile error:

```ts
const readable: ReadablePointer<"tasks_create"> = "/title";       // ok
const secret: WriteOnlyPointer<"tasks_create"> = "/audit_note";   // ok
const leaked: ReadablePointer<"tasks_create"> = "/audit_note";    // TS2322
```

### What it refuses to do

An unrecognized `type`, `$ref`, any other keyword `webbit/schema` does not emit,
or an unconstrained `"additionalProperties": true` map **fails the run**.
Emitting `unknown` instead would hand a client a type that still compiles
against a backend it no longer matches — the exact drift the IR exists to catch
— and an unconstrained map is the one shape whose generated type would still
look usable while its pointers were unknowable.

Cross-field `Schema::refine` predicates are deliberately absent from the IR:
they stay on the server and report through RFC 6901 `field_errors`.

## Verify

```sh
bun run tools/webbit-tsgen/verify.ts
```

Renders both business surfaces live through `moon run`, generates TypeScript for
each, and runs `bun check --no-script -p` over several throwaway projects under
`strict` + `exactOptionalPropertyTypes`:

- **positive** — both generated modules plus a hand-written client compile with
  zero errors;
- **negative 1** — `"/audit_note"` assigned to `ReadablePointer` is one `TS2322`
  at the expected line;
- **negative 2** — the *IR* is tampered with (a retyped field, a renamed field,
  a secret wrapped in `nullable`) and the **unchanged** client stops compiling,
  which is the real backend-drift scenario;
- **negative 3** — `"tasks_get"` passed as `tasks_create`'s reconcile step is a
  `TS2345`, proving the tuple is narrow (a nonexistent name would fail against
  any loose `OpName` and prove nothing).

Every negative has a positive twin in the client that differs by one token, so a
negative cannot "pass" because the generated module is broken or a union came
out empty. Each was mutation-tested: disabling `writeOnly` inheritance, judging
a location without looking into its subtree, widening a leaf type, and widening
`reconcileOp` to `string` each make the matching negative fail.
