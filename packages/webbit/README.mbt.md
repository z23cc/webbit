# z23cc/webbit

Agent-first Web framework core for MoonBit (`moonc v1.0.0-rc2`) with **zero third-party dependencies** across `native`, `js`, and `wasm-gc`.

Start with [a read](#author-one-operation) or [a keyed write](#try-a-keyed-write).
Both use the same three steps. Describe the operation with `OpSpec`, bind one
handler and policy, then check the registered application with `verify`.

## Author one operation

Use a sibling `catalog_api_spec` package shared by the server and browser. Run
`moon add z23cc/webbit@0.6.0` inside the application module (which adds
`"z23cc/webbit@0.6.0"` to `moon.mod`) and put `import { "z23cc/webbit" @wb, }`
in the spec's `moon.pkg`. For offline local candidates, put the extracted core
and your application in the same `moon.work` and omit registry copies.

1. Define input and output types with `#derive(Debug, Eq)`. Map every case of a
   domain `suberror` to a `Fault` via `IntoFault`. Include a stable code, a
   recovery hint and, for field errors, a JSON pointer such as `/id`.
2. Use an object input for HTTP and MCP. Declare each path parameter as a
   top-level scalar. Use `@wb.empty_object()` for a parameterless operation.
   Use `@wb.record` for a straightforward DTO. Each field supplies one
   constructor argument, in order. Webbit checks every field before running
   the constructor. The same fields drive encoding, validation and redaction.
3. Set the effect, opt into each binding, and supply example inputs, outputs and
   errors. This complete spec is also used by the archive consumer tests.

```moonbit nocheck
///|
#derive(Debug, Eq)
pub(all) struct BookInput {
  id : String
}

///|
#derive(Debug, Eq)
pub(all) struct Book {
  title : String
}

///|
#derive(Debug, Eq)
pub(all) suberror CatalogError {
  BookNotFound
}

///|
pub impl @wb.IntoFault for CatalogError with fn fault(self) {
  match self {
    BookNotFound =>
      @wb.Fault::not_found(
        code="catalog.book_not_found",
        message="Book not found",
        hint="Check the book ID and try again",
      )
  }
}

///|
pub fn get_book_spec() -> @wb.OpSpec[BookInput, Book, CatalogError] {
  @wb.OpSpec::new(
    name="catalog_get_book",
    summary="Get a book by ID",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.record(id => BookInput::{ id, }, b => {
      b.req("id", @wb.string(min_len=1), v => v.id)
    }),
    output=@wb.record(title => Book::{ title, }, b => {
      b.req("title", @wb.string(min_len=1), v => v.title)
    }),
    http=@wb.HttpBind::new(Get, "/books/{id}"),
    mcp=@wb.McpBind::default(),
    webmcp=@wb.WebMcpBind::default(),
    input_samples=[{ id: "field-guide", }],
    output_samples=[{ title: "Field Guide", }],
    error_samples=[BookNotFound],
  )
}
```

In your server package, import the spec as `@api` and the facade as `@wb`.
Register the policy and the typed handler together.

```moonbit nocheck
///|
fn catalog_app() -> @wb.App[Unit] {
  let app = @wb.App::new()
  app.add(
    @wb.bind(@api.get_book_spec(), @wb.Policy::public_unit(), (_, input) => {
      if input.id != "field-guide" {
        raise BookNotFound
      }
      { title: "Field Guide", }
    }),
  )
  app
}
```

Use `Policy::require_scopes` when the handler only needs `Principal` (note that
`Policy::require_scopes` passes `Principal`, not `Env`, as the capability). Use
`Policy::authenticated(scopes~, grant=(env, p) => ...)` to pass `Env` or a
narrowed application capability. Keep access decisions out of the handler. For
per-record ACLs or resource-level revocation, pass `authorize=(cap, input) => ...`
to `@wb.bind(...)`: it runs after input decoding and `grant`, and **before**
`IdempotencyStore::begin`, so revoking access to a specific record also blocks
cached replays for that record. For writes, check any expected record version
atomically with the change. A replay key deduplicates retries within its scope
and retention window. It cannot prevent a second editor from overwriting stale
data.

In tests, assert `app.verify(strict=true) == []` for all declarations and
`router.verify(strict=true) == []` for each HTTP listener.
Inspect each issue's `op_name`, `code` and
`message` on failure. Missing samples and missing remediation hints are
reported separately. Import `"z23cc/webbit/testkit"` for transport checks.
`app.call(spec, env, input)` takes three positional arguments even if the
environment is `Unit`. Import the separate `"z23cc/webbit_browser"` module in
browser JS entry points. Keep the shared spec free of native and DOM dependencies.

## Try a keyed write

Start with five bolts. Deduct two via HTTP, then repeat the request over MCP
HTTP and MCP STDIO. All three calls must report three left, with one write.

Use an empty directory with the core candidate extracted to `webbit/`.
Copy the files below or unpack `_build/stock-example.zip` from the repository's
`python3 scripts/verify_packages.py`. Run these commands from the directory
containing `moon.work`. The final argument to `moon test` is the package
directory containing the test's `moon.pkg` (`stock/server` here).

```sh
moon check --deny-warn --target native
moon test --target native stock/server
```

### Set up the application

The application imports the core. Its async test also needs `moonbitlang/async`.
The test uses no ports or network services.

`moon.work`

```text
members = ["./webbit", "./stock"]
```

`stock/moon.mod`

```text
name = "demo/stock"

version = "0.1.0"

import {
  "z23cc/webbit@0.6.0",
  "moonbitlang/async@0.22.11",
}
```

### Declare the operation

HTTP gets `id` from the path and the other fields from JSON. MCP accepts the
same fields at the top level. For `note`, use `None` in MoonBit or omit the
JSON field. A supplied string may contain up to 20 characters. A JSON `null`
requires an explicitly nullable schema.

`stock/stock_api_spec/moon.pkg`

```text
import {
  "z23cc/webbit" @wb,
}
```

`stock/stock_api_spec/take.mbt`

```moonbit nocheck
///|
#derive(Debug, Eq)
pub(all) struct Take {
  id : String
  qty : Int32
  note : String?
}

///|
#derive(Debug, Eq)
pub(all) struct Balance {
  remaining : Int32
}

///|
#derive(Debug, Eq)
pub(all) suberror StockError {
  Insufficient
}

///|
pub impl @wb.IntoFault for StockError with fn fault(self) {
  match self {
    Insufficient =>
      @wb.Fault::conflict(
        code="stock.insufficient",
        message="Not enough stock",
        pointer="/qty",
        hint="Check availability and reduce the quantity",
      )
  }
}

///|
pub fn take_spec() -> @wb.OpSpec[Take, Balance, StockError] {
  @wb.OpSpec::new(
    name="stock_take",
    summary="Deduct units from stock",
    effect=Mutating,
    idempotent=false,
    replay=Required,
    input=@wb.record(id => qty => note => Take::{ id, qty, note, }, b => {
      b
      .req("id", @wb.string(min_len=1), v => v.id)
      .req("qty", @wb.int(min=1), v => v.qty)
      .opt("note", @wb.string(max_len=20), v => v.note)
    }),
    output=@wb.record(remaining => Balance::{ remaining, }, b => {
      b.req("remaining", @wb.int(min=0), v => v.remaining)
    }),
    http=@wb.HttpBind::new(Post, "/items/{id}/take"),
    mcp=@wb.McpBind::default(),
    input_samples=[{ id: "bolts", qty: 2, note: None, }],
    output_samples=[{ remaining: 3, }],
    error_samples=[Insufficient],
  )
}
```

Read `id => qty => note => Take::{ id, qty, note, }` from left to right.
The first `.req` supplies `id`, the second supplies `qty`, and `.opt` supplies
`note`. Each getter (such as `v => v.qty`) reads the same field for encoding.
Use `.req_default("qty", @wb.int(min=1), 1, v => v.qty)` if an omitted
quantity should mean one. A supplied `null` still fails validation.

When adding a field, update the DTO, the constructor and its chain together.
The compiler checks the number and types of the arguments. Use distinct
sample values for same-typed fields so strict verification can detect swaps.
If you prefer to assemble by name, use `@wb.object` with typed handles.
Both constructors produce the same `Schema` for equivalent mappings.

### Bind the handler

The policy checks the scope before granting access to the stock. This
in-memory example shares one inventory and treats unknown items as empty.
The public `stock_app` and `Stock::new` entry points let a separate listener
construct the app. Keeping them public also avoids unused private helpers
in strict builds where only the white-box tests call them.

`stock/server/moon.pkg`

```text
import {
  "demo/stock/stock_api_spec" @api,
  "z23cc/webbit" @wb,
}

import {
  "moonbitlang/async",
  "z23cc/webbit/testkit" @tk,
} for "wbtest"

supported_targets = "+native"
```

`stock/server/app.mbt`

```moonbit nocheck
///|
pub struct Stock {
  units : Map[String, Int32]
  mut writes : Int32
}

///|
pub fn Stock::new() -> Stock {
  { units: { "bolts": 5 }, writes: 0, }
}

///|
pub fn stock_app() -> @wb.App[Stock] {
  let app : @wb.App[Stock] = @wb.App::new()
  let policy = @wb.Policy::authenticated(scopes=["stock:write"], grant=(
    stock,
    _,
  ) => stock)
  app.add(
    @wb.bind(@api.take_spec(), policy, (stock, input) => {
      let remaining = stock.units.get(input.id).unwrap_or(0) - input.qty
      if remaining < 0 {
        raise Insufficient
      }
      stock.units[input.id] = remaining
      stock.writes += 1
      { remaining, }
    }),
  )
  app
}
```

### Prove that retries share the result

The test fixture supplies one identity for both HTTP entry points. Keep it
in the test file. For a real listener provide a real authenticator and a
replay store, then verify the listener [before startup](#mounting-http-and-mcp).

`check_three_transport_replay_parity` checks the traces, typed responses and
write count on each leg. For a successful deduction, this helper and
`h.call` return `Ok(balance)`. Assert `Ok(200, balance)` for `h.http_call`
and `ToolOk(balance)` for `h.mcp_http_call`.

Use `fault_view()` to inspect `status`, `code` and `pointer` on failure.
For example, a zero quantity with a valid key yields `422 input.invalid`
at `/qty`. An authenticated caller missing the required scope gets
`403 auth.forbidden`. Check the successful result directly because
a missing fault alone does not prove the response decoded correctly.

The test-only imports above use `for "wbtest"` for
`*_wbtest.mbt`. A black-box `*_test.mbt` uses `for "test"` instead.

`stock/server/take_wbtest.mbt`

```moonbit nocheck
///|
struct TestAuth {
  identity : @wb.Identity
}

///|
impl @wb.Authenticator for TestAuth with fn authenticate(self, _) {
  Authenticated(self.identity, via=Bearer)
}

///|
async test "stock replays one deduction across transports" {
  let identity = @wb.Identity::new(subject="buyer", scopes=["stock:write"])
  let auth : TestAuth = { identity, }
  let h = @tk.TestHarness::new(stock_app(), authenticator=auth)
  assert_eq(h.verify(strict=true), [])
  let stock = Stock::new()
  let spec = @api.take_spec()
  let input : @api.Take = { id: "bolts", qty: 2, note: None, }
  let result = @tk.check_three_transport_replay_parity(
    h,
    spec,
    stock,
    input,
    http_headers=[],
    stdio_identity=identity,
    replay_key="order-1",
    get_mutations=s => s.writes,
  )
  assert_eq(result, Ok({ remaining: 3, }))
  let direct = h.call(
    spec,
    stock,
    input,
    principal=@wb.Principal::from_bearer(identity),
    replay_key="order-1",
  )
  assert_eq(direct, Ok({ remaining: 3, }))
  assert_eq(
    h.http_call(spec, stock, input, replay_key="order-1"),
    Ok(200, { remaining: 3, }),
  )
  assert_eq(
    h.mcp_http_call(spec, stock, input, replay_key="order-1"),
    ToolOk({ remaining: 3, }),
  )
  let missing = h.http_call(spec, stock, input)
  assert_eq(
    missing.fault_view().map(f => (f.status, f.code)),
    Some((422, "idempotency.key_required")),
  )
  let changed = h.mcp_http_call(
    spec,
    stock,
    { ..input, qty: 1, },
    replay_key="order-1",
  )
  assert_eq(
    changed.fault_view().map(f => f.code),
    Some("idempotency.digest_mismatch"),
  )
  let too_many = h.http_call(
    spec,
    stock,
    { ..input, qty: 4, },
    replay_key="order-2",
  )
  assert_eq(
    too_many.fault_view().map(f => (f.status, f.code, f.pointer)),
    Some((409, "stock.insufficient", Some("/qty"))),
  )
  assert_eq((stock.units.get("bolts"), stock.writes), (Some(3), 1))
}
```

Direct calls through `h.call` use `App::call` with the harness store and
trace. Pass the principal explicitly. Passing a different
input schema, output schema or replay policy under the same name returns
`Fault` with `internal.spec_mismatch` before any write. Direct output decode
failures also return `Fault` with the application's `internal.output_decode` code.

## Choosing a write contract

For a stock deduction use `effect=Mutating, idempotent=false, replay=Required`
in `OpSpec::new`. Two independent requests to deduct two units should deduct
four. Retrying one keyed request should deduct only two.

- `idempotent=true` describes what repeating the operation does **without**
  replay protection. It supplies MCP's `idempotentHint`. It does not activate
  a store or require a key.
- `replay=Optional` is the default. Unkeyed writes run independently. Reads
  ignore keys. Keyed writes always need an authenticated principal and a store.
- `replay=Required` accepts only authenticated writes. Bind with
  `Policy::require_scopes([...])` or `Policy::authenticated`. An authorized
  call missing its key returns `422 idempotency.key_required` before the
  handler runs. A public policy or read-only effect fails declaration checks.

Wire `@wb.RuntimeDeps::new(idempotency=store)` into `RouterConfig` for HTTP
and `McpConfig` for standalone MCP. Verify the real hosts. Required writes
need a store on the serving host and an authenticator on the HTTP Router.
`app.verify()` alone checks declarations. `TestHarness` defaults to an in-memory
store (pass `idempotency=custom_store as &@wb.IdempotencyStore` to test a
custom or persistent store directly across HTTP, MCP HTTP and STDIO), so a
passing default-store harness test does not prove production host wiring.

### Discovering how to retry

Inspect the write contract **before the first request** with the same identity
you will use to write. Check `available` even when `required` is false.

- HTTP publishes `x-webbit-replay` on the OpenAPI operation. Use the
  `Idempotency-Key` header.
- Direct MCP publishes `_meta.webbit_replay` on the listed tool. Send the key
  in `params._meta.idempotencyKey`, outside the tool's business arguments.
- Progressive MCP publishes `replay` on each write in the
  [call and full descriptions](#progressive-mcp-discovery).
  The advertised key `arguments.idempotency_key` is relative to JSON-RPC
  `params`. Send it at `params.arguments.idempotency_key` beside `tool_name`.
  Reserve the inner `arguments` object for business inputs.
- For `App::call`, supply `principal~`, `deps~` and
  `req=@wb.RequestMeta::new(replay_key=key)`. Typed TestHarness helpers
  accept `replay_key=key` directly.

Use a unique nonblank string without surrounding whitespace per intended
write. HTTP and MCP trim keys. Existing optional in-process keys are used
verbatim. When available, `key` names the wire location and `ttl_ms` is the
configured retention after settlement (`null` means no TTL expiry). Replay
depends on the same store retaining the result. The in-memory store loses
its history on restart. If replay is unavailable or the result may have
expired, reconcile an ambiguous write before attempting it again.

## Mounting HTTP and MCP

Replace `mcp_handler=mcp.http_handler()` with
`mcp_mount=mcp.http_mount()` in `RouterConfig::new`. The mount carries the
target registry, configuration check, runtime dependencies and dispatcher.
Custom adapters using `McpMount::new` must keep those four in sync and use
the supplied dependencies and lazy authentication callback.

- A Router compiles HTTP bindings at construction and picks up later
  additions on verification or matching. Finish registration and run
  strict verification before serving. Adding an operation does not
  automatically revalidate a running listener.
- The public `/llms.txt` budget covers the same entries the anonymous
  caller can discover. HTTP operations appear on their own host. MCP-only
  operations appear only when the host mounts its own App for MCP.
  Internal operations and unmounted tools do not create headings.
- Each Router owns its raw routes. `app.register_raw_decl` adds a declaration
  for `app.verify` only. Register the live page on its Router with `raw_route`.
- `router.verify` checks HTTP, WebMCP, the local raw routes and discovery
  budget, plus the mounted MCP service. Use `TestHarness::verify` to check
  the harness and all App declarations together. The harness applies
  its `mount_discovery` setting to both checks. When checking an App
  separately, use `app.verify(mount_discovery=false)` to check samples
  without the built-in discovery endpoints.
- With the same App, MCP HTTP shares the Router's replay store and trace
  sink. Pass the same dependencies to `McpConfig` for in-process STDIO
  to share that history too.
- With a different App of the same environment type, MCP HTTP uses the
  target's own `McpConfig.deps`. The Router still supplies the request
  identity and environment. Follow the `/mcp` link in `/llms.txt` and use
  `tools/list` to discover the target's tools.

## HTTP sample verification

With `strict=true`, Webbit checks each declared input sample against the
routes in scope without calling handlers. A sample for `GET /books/{slug}`
with `slug="latest"` triggers `verify.http_sample_shadowed` if the host
also serves `GET /books/latest`. Static routes keep their runtime priority.
Choose samples that exercise the intended operation and check edge cases
with the TestHarness. Passing samples establish reachability for those
values only.

For POST, PUT and PATCH, `verify.http_roundtrip_mismatch` indicates that
the path and JSON body cannot reconstruct the sample. Path parameters
need a concrete scalar value. Null, empty strings and dot segments cannot
fill a path parameter. Use a body field if null has business meaning.

## URL query inputs

For methods other than POST, PUT and PATCH, Webbit projects non-path fields
into query parameters. Repeated keys preserve order. For an array of strings,
`?tags=` supplies one empty string, and `?tags=null` supplies the string
`"null"`. Neither spelling clears a filter.

A missing key can represent only one of `null` and `[]`. Choose a matching
`req_default` when omission has that meaning. For example, a list can
default to `[]`, or a nullable list with `min_items=1` can default to `None`.
Use a JSON body if both states are valid, if the field distinguishes absence
from explicit null, or if list elements can be null.

Validation checks the declaration even when all examples have nonempty
values. `verify.query_empty_array_unrepresentable` indicates a lost empty
list. `verify.unrepresentable_query_field` covers other unsupported shapes
or nulls. `verify.query_roundtrip_mismatch` identifies the method, zero-based
sample index and failing field on a sample conversion.

## Form values and drafts

Array controls start with enough rows for `min_items`. A two-reviewer form
can accept both names on the first submission. Extra blank rows do not make
an optional field required. The renderer preserves longer drafts and prefill.
For a minimum above 32, supply enough visible rows or use a custom form.
Insufficient rows above that limit and contradictory bounds return
`form.unrepresentable_field` with the field pointer.

Pass stored business values to `render_op_form` in `values`. Missing fields use
their published defaults. If a control would change a supplied value on submit,
rendering returns `form.lossy_prefill` with a field or array pointer such as
`/tags/1`. This includes changes made by a field decoder such as trimming
whitespace. WebMCP sample checks also test the form controls.

For a failed submission, pass `form_pairs_to_values(pairs)` with `draft=true`.
This keeps submitted rows in order, including blank array inputs, without
refilling defaults. A numeric draft that a number input would clear is shown
in a text input for correction. Controls still reject CR, LF and NUL.

The Issues example shows the original multiline title separately and requires
an explicit replacement. This works because a blank title cannot be saved.
For optional fields or lists, preserve the original value until the user
chooses how to change it.

Two optional slots let an application own part of the form without owning its
invariants. `skip_fields=Set(["..."])` hides an input a page carries out of
band, such as a revision travelling in the action query: the field renders no
control, never prefills, and reports its `Fault.field_errors` on the form
alert. `render_field=ctx => ...` is consulted for every rendered property and
replaces the default control when it returns `Some(html)`; `None` falls back to
the default control and its flat-representability check. A `FormFieldContext`
carries the field's name, pointer, schema, required and `writeOnly` flags,
description, the rows the default control would show, its aligned field errors,
and the ready-made `field_id`, `error_id`, `help_id` and `described_by` values,
so custom markup keeps the same accessibility wiring. A field no flat control
can hold renders only through this slot, which also exempts it from the
whole-form `form.unrepresentable_field` rejection.

Neither slot can open a hole. A declared `_csrf` property, a secret
(`writeOnly`) field in a `GET` form, and a WebMCP form's
`is_webmcp_form_bindable_schema` contract are rejected whether a field is
skipped, custom-rendered, or both, and a `writeOnly` field's context never
carries a value to echo. `check_webmcp_form_contract(..., skip_fields=...)`
takes the same set so a conformance check can describe such a page, and
requires that a skipped field, like a route path parameter, contributes no
submitted value at all — not through a control and not through a named button.

## Progressive MCP discovery

Direct discovery returns the visible tools and their schemas in one
`tools/list` response. For a large catalog, group related operations by
`toolset` and set `exposure=Progressive(threshold=20)` on `McpConfig::new`.
Here 20 is an example. Only callers with **more than** 20 visible MCP tools
switch to the three discovery and invocation tools. Keep groups small.
Even a summary lists every matching operation. When you already know the
tool name, pass it directly to avoid downloading a large group.

Start with `webbit_list_toolsets` if you need the group names. Check
`tools/list` for the `detail` options on `webbit_describe_op`. Omit `detail`
on servers that do not advertise it. Pass one of these argument objects
to `webbit_describe_op` via `tools/call`.

| Goal | Arguments | Returned for each matching operation |
| --- | --- | --- |
| Shortlist a large group | `{"toolset":"issues","detail":"summary"}` | `tool_name`, `toolset`, `summary` and `effect` only |
| Prepare a call | `{"tool_name":"issues_rename","detail":"call"}` | Full description except `output_schema` and `fault_catalog`. Includes inputs, output mode and write replay rules |
| Inspect the full contract | `{"tool_name":"issues_rename"}` | All fields. Omission is equivalent to `"detail":"full"` |

Both filters are exact
and both must match when supplied together. With no filters you receive
all visible operations. To avoid extra round trips for a small group, use
`{"toolset":"issues","detail":"call"}` once for the whole group.

Before invoking a shortlisted tool, fetch its `call` or `full` description.
Check `input_schema` and the [replay rules](#discovering-how-to-retry) before
writing. For example, if replay is available, the arguments to
`webbit_call_op` for a new rename could be

```json
{
  "tool_name": "issues_rename",
  "arguments": {"id": "ISS-2", "title": "Review the release"},
  "idempotency_key": "rename-42"
}
```

Omit unused optional envelope fields such as `params`, `cursor`, `_meta`
and `arguments` where permitted. An explicit `null` fails validation for these
fields. A business field accepts `null` only when its schema allows it.

## MCP structured results

For direct tools, read `outputSchema` and `_meta.webbit_output_mode` on the
tool descriptor. In progressive mode, `webbit_describe_op` returns
`_meta.webbit_output_mode` in both `call` and `full` descriptions.
Request `full` for the operation's `output_schema`. The generic
`webbit_call_op` can return different object shapes for different operations.

- `object` means the entire `structuredContent` is the business object.
  This includes dictionaries and records whose only property is `value`.
- `value` means read `structuredContent.value` exactly once. A nullable record
  always uses this mode. An absent record gives `{"value":null}`, while a
  present record with a null `value` gives `{"value":{"value":null}}`.

Check `isError` before reading a result. Successful text content still
serializes the business JSON directly. Clients that inferred wrapping from
the presence of a `value` property must switch to the declared mode.

## Defaults and output contracts

`req_default` freezes the encoded value when you construct the schema. Each
missing key gets a fresh copy and passes through the field decoder. Explicit
`null` still requires `nullable`. Keep schema builders and refinement
predicates deterministic. Use an optional field and compute any time-dependent
fallback in the handler.

Verification reports `verify.invalid_default` for invalid input or output
defaults, even if every sample supplies the field. Check the operation name,
direction, field pointer and constraint code. JSON Schema publishes only valid,
normalized defaults that can be disclosed.

For custom values passed to `enum_str`, add `ToJson` and `FromJson` to
the type's existing `#derive(Debug, Eq)`. The payload must round-trip unchanged
through those codecs. Webbit takes a private snapshot when the schema is built
and restores a fresh value on each decode. The public wire format still uses
the declared string labels. An unmapped value fails validation even inside
`nullable`. Only `None` encodes a missing nullable value as JSON `null`.

The handler must return a value that survives encoding and decoding unchanged.
For example, an output declared with `string(trim=true)` must already be
trimmed. Check persisted records and list responses before enabling stricter
output constraints. Use the registered spec for typed calls.

- `internal.output_contract` means a handler result or a retained receipt
  failed the output contract. A write may already have taken effect. Check
  current state and avoid retrying with a new key.

### Recovering a keyed write

Keep the original key and arguments across transports. A retry with a
different tenant, subject, operation or key identifies a separate write.
Inspect the structured fault before deciding whether to retry.

- `idempotency.digest_mismatch` (409) means the key already identifies
  different arguments. Restore the original input for a retry. Use a new
  key only for a distinct write.
- `idempotency.store_unavailable` (503) means claim acquisition failed.
  This invocation did not enter the handler. Retry with the same key and
  unchanged input. If a claim survived the failure, the next call must
  respect that claim.
- `idempotency.in_flight` (409) means a live request is still acquiring,
  executing or settling the write.
  Wait for the advertised interval before retrying the same request.
- `idempotency.settle_failed` (500) means the handler returned but storage
  did not acknowledge completion. Stop automatic retries. If the store
  saved the outcome before losing the acknowledgement, a subsequent
  same-key request can replay it. Carries `suggested_ops` from `reconcile_ops`
  when declared on `OpSpec::new`.
- `idempotency.outcome_unknown` (409) means a matching claim remains
  without a confirmed result or live owner. Stop automatic retries.
  Reconcile against the business record (guided by `suggested_ops` inherited
  from `reconcile_ops` or `OutcomeUnknown` error samples). Never switch keys
  to bypass it.
- `idempotency.capacity_exhausted` (503, `retryable=false`) means the
  store reached its global or tenant limit. The handler did not run.
  Keep the original key and unchanged arguments. Do not retry
  automatically or switch keys. Space can become available when a pending
  claim is released or a completed result expires.
- `idempotency.release_failed` (500) means the handler raised and storage
  could not confirm release. Inspect the original claim before proceeding.
  The same trace event retains the handler's original fault code in
  `cause_code`. A failed release during cancellation is traced without
  a handler fault code and cancellation still propagates.

Handlers must roll back on error or cancellation before return. If a write
can commit before a failure, persist a business receipt atomically with
the write and enforce uniqueness at that boundary. The framework cannot
infer whether an external transaction committed from a raised error. If a
remote or external write times out after it may have committed, return
`@wb.Fault::outcome_unknown(...)` (carrying `write_outcome=Unknown`) instead of
a normal domain fault. Returning a `Fault` with `write_outcome=Unknown` from
**any** keyed write (`Required` or `Optional`) skips `IdempotencyStore::abort`,
clears `lease.active`, calls `IdempotencyStore::abandon(lease)` to reclaim local
handles, and keeps the claim unresolved for reconciliation.

For a host-enforced deadline, pass a per-request `deadline_expired`
callback to `Router::handle`. Signal expiry before cancelling dispatch.
The native HTTP adapter does this for handler and shutdown deadlines.
Once a keyed handler starts, a host deadline clears `lease.active`, calls
`abandon(lease)`, and retains its claim for reconciliation. With
`replay=Required`, **any** cancellation during the handler clears
`lease.active`, calls `abandon(lease)`, and retains the claim, including STDIO
`notifications/cancelled` and caller timeouts. A matching retry without a
confirmed result or live owner gets `idempotency.outcome_unknown`. For
`Optional`, ordinary cancellation attempts `abort` release, so a retry may
execute again. A typed handler error with `write_outcome=Known` attempts
`abort` release in both modes. Protected `complete` settlement can finish after
cancellation and record a replay; once `complete` is entered, `abandon` is
never called.

### Reconcile uncertain in-memory writes

Keep the concrete `MemoryIdempotencyStore` in trusted application code.
`store.uncertain_claims()` scans all tenants for pending claims without
a known live owner. Each handle includes the scope and input digest.
Keep these handles private. Do not expose them as HTTP or MCP operations.
Monitor `idempotency.outcome_unknown` traces and periodically check
`store.uncertain_claims().length()`. Unresolved claims occupy capacity
until reconciled, even after the result TTL has elapsed.
Direct calls to `begin` outside the kernel do not signal owner activity.

Check the business record for that exact attempt before taking action.

- If a receipt proves the write committed, pass its historical outcome
  and matching input digest in `store.confirm_completed(claim, stored)`.
  For a success, use `spec.output.encode(out)` for the original result.
  The replay window starts at confirmation. The result occupies a slot
  until it expires, just like a normal completion.
- If the write did not commit and cannot still commit, call
  `store.confirm_aborted(claim)` to release the slot immediately.
- If neither is proven, leave the claim in place. Missing receipts,
  elapsed time and a full store do not establish rollback.

Both methods return false for a stale handle, another store or a claim
that now has a live owner. A digest mismatch also rejects completion.
No change is made on rejection. The store cannot validate the business
evidence itself. Restarting loses the claims as well as completed results.

### Custom replay stores

`BeginReplay` includes `Uncertain`. Compare the digest before classifying
a pending claim. A different digest gives `DigestMismatch`. Return
`InFlight` only when you have evidence of a live owner.

For a local store, retain the original `ReplayLease` created with the
scope passed to `begin`. On a matching pending claim, check
`lease.scope.is_acquiring() || lease.is_active()` on that stored lease.
The first signal covers a wrapper that suspends after publishing the
claim. The second covers execution and settlement. The kernel clears
each signal on exit from its phase, including errors and cancellation.
Direct store calls with a fresh scope set neither signal.
A cancelled write or an `OutcomeUnknown` fault skips `abort`, clears
`lease.active`, and invokes `IdempotencyStore::abandon(lease)` (`nocancel`,
default no-op). Leaving `abandon` at its default preserves the unresolved claim
as `Uncertain`. A store holding a local database connection or write lock
**must** override `abandon` to close or release that local handle immediately
so other writers do not deadlock; it may release the replay key inside `abandon`
**only** when its own local transaction atomically covered all side effects of
the operation and physically rolled back. Verify custom stores with
`@tk.check_idempotency_store_conformance(store, ...)`.

Forward the original scope and lease through wrappers. Each invocation
gets a distinct scope instance, even for identical keys. Equality and
hashing use only tenant, subject, operation and key. Never check the
incoming retry's acquisition signal to infer the previous owner's
liveness. Reconstructing an identity from storage provides no such proof.

After a restart, consult durable records. If a matching business receipt
proves the outcome, settle under the original lease token and replay the
historical result. Release a claim only with proof that the original
transaction did not commit and cannot still commit. Otherwise retain the
claim and return `Uncertain`. Replay TTL governs completed results only.
The in-memory store loses all records on process exit.

Handle the new `BeginReplay::CapacityExhausted` case in exhaustive matches.
Return `CapacityExhausted` only for a key with no record. Answer known
keys as usual and never evict a pending or unexpired record to make room.
`MemoryIdempotencyStore::new(now_ms~, capacity=8192)` limits the number
of keys, counting pending claims and completed outcomes. Nonpositive
capacities become one. Each positive TTL starts at `complete`. The next
`begin` reclaims all expired results before admitting a new key. A result
stored with `ttl_ms <= 0` is kept until process exit. Size the limit for
the distinct keys expected over the replay window (24 hours by default)
plus pending claims. Payload sizes still determine memory usage.

The limit is shared by all operations, subjects and tenants in this store.
At the default TTL, 8,192 distinct writes in one day fill the store even
without pending claims. Set `per_tenant_capacity` below `capacity` to
limit a single tenant's share. For example, with `capacity=1000` and
`per_tenant_capacity=200`, a tenant's 201st key is refused even if there
is global space. Nonpositive tenant limits become one. Tenants still
share the global pool and can collectively fill it. For guaranteed
independent budgets, use separate stores or a partitioned backend.
For a shared production service, set a tenant limit and supply the tenant
when constructing each identity. Omitting it puts everyone in `default`.

Check the lease token on every completion or release. Reject a stale
completion or a result for a different digest. Persist both
`ReplayOutcome::Succeeded(Json)` and `ReplayOutcome::OutputContractViolation`
in `StoredReplay`. Isolate mutable JSON on write and read.

When both sides of a cross-App mount use replay, each store must implement
`replay_namespace()` and return a stable `Some(Ref[Unit])` for its storage
namespace. The memory store does this automatically. Wrappers must share the
same reference for the same namespace. The Router rejects missing tokens
(the default), tokens that change between consecutive reads, and shared
tokens. Verify external storage isolation by writing and
replaying the same key in both orders. Webbit cannot infer the backing
namespace from two independent clients.

### Upgrading an operation with retained keys

Before deployment, replay a request from the previous version against a
copy of its store. Check the business state, the receipt count and the
response against the new output schema. Startup verification checks the
current declarations and samples. It cannot inspect historical receipts.

- Keep the operation name stable. Renaming it creates a new replay scope,
  even when the HTTP method and path stay the same. A retry can write twice.
- Preserve the encoded input of old requests. A new optional field can be
  omitted, while a new default can change the digest and cause a 409.
- A successful replay returns the original stored JSON. The kernel first
  decodes it against the current output schema. If decoding fails, callers
  receive `internal.output_contract` (500). The receipt stays intact and
  the handler never runs. Decoding can normalize a value, for example by
  trimming whitespace, while replay preserves the original JSON. Check
  those values and migrate incompatible results before rollout.

Drain in-flight writes before migrating receipts. Keep the original
binding and store available until affected keys expire or are reconciled.
With permanent receipts there is no automatic expiry. Clearing records
or retrying under a fresh key can repeat a committed write.

## Migrating from 0.5 to 0.6

Upgrade `z23cc/webbit` and `z23cc/webbit_native` together to `0.6.0` (and
`z23cc/webbit_browser` to `0.1.3` if used). `0.5.0` specs, handlers, policies
and replay stores stay source-compatible. Two read-only structs gained a field;
see the last entry.

- **`Contract IR` export**: `render_contract_ir(app, config, principal?, deps?)`
  emits one versioned JSON document (`contract_ir_version`, currently `1`)
  describing every registered operation, including MCP-only ones that the
  OpenAPI projection necessarily drops. Unlike that projection it keeps each
  root `input_schema` whole, so `writeOnly`, `required`, `enum`, bounds and
  `default` survive, and it carries `reconcile_ops`, `revision_pointer` and a
  per-operation `fault_catalog`. It is pure and renders on all three targets.
  `tools/webbit-tsgen` turns that document into one strict TypeScript module.

- **Optional `revision_pointer` on an operation**: `OpSpec::new(...,
  revision_pointer="/expected_revision")` names the input field carrying the
  revision a caller last observed, so an agent recovering from an
  optimistic-lock conflict knows which field to re-pin. `App::verify` reports a
  bad one as `verify.invalid_revision_pointer`: the pointer must be RFC 6901
  (a bare `~` is rejected; only `~0` and `~1` are escapes), must resolve
  through declared `properties`, and must not cross or name a `writeOnly`
  field, since a redacted value can never be read back. A revision beside a
  secret sibling stays usable.

- **A `Public` operation that can still reject a caller publishes the auth
  codes**: `Policy::public_with` and `bind(..., authorize=...)` both raise
  `PolicyError`, which the kernel returns as `auth.unauthorized` or
  `auth.forbidden`. Those two codes now appear in such an operation's standard
  fault catalog, where a catalog keyed off `access` alone had omitted them.
  `Policy::public_unit()` on its own still publishes neither, so a plain public
  read does not gain codes it cannot return.

- **`OpMeta` and `OpSpec` each gained a field** (`revision_pointer`, plus a
  private flag on `OpMeta`). Both stay `pub` read-only, so construction and
  field access are unaffected, but an exhaustive pattern over either written
  without `..` needs updating. This is the same class of change as the
  `FaultView` field in 0.5.0.

## Migrating from 0.4 to 0.5

Upgrade `z23cc/webbit` and `z23cc/webbit_native` together to `0.5.0` (and
`z23cc/webbit_browser` to `0.1.2` if used). `0.4.0` specs, handlers, policies
and replay stores stay source-compatible. One read-only `testkit` struct gained
a field; see the last entry.

- **`WriteOutcome` crosses the wire**: every `Fault` publishes a
  `write_outcome` member (`"known"` / `"unknown"`) in its RFC 9457 Problem
  Details and in MCP `_meta.webbit_fault`, so an agent can tell a safe retry
  from a write it must reconcile first. `Fault::from_json` recovers the marker from
  a peer that predates it, and no longer infers `retryable` from the category
  alone: an unresolved write is never safely retryable.
- **An unreadable write result is unresolved**: `idempotency.settle_failed` and
  a non-`ReadOnly` `internal.output_contract` now report `Unknown` instead of
  claiming the write was refused. The hand-built Problem writers report it too,
  so `http.handler_timeout` on an unsafe method no longer invites a new-key
  retry of a write that may have committed. If your client branched on
  `retryable` alone, branch on `write_outcome` first.
- **Neutral HTTP projection kernel (`@wb.project_http_request`,
  `@wb.build_op_http_request`, `@wb.QueryOmissionPolicy`,
  `@wb.parse_fault_json(..., effect?)`)**: the target-neutral request/fault
  projection shared by the browser bridge is part of the core and reports
  `http.*` codes. `webbit_browser` keeps its published `browser.*` namespace.
  Pass the operation's `effect` to `parse_fault_json` so a bodyless `408` or
  `5xx` on a write is reported as unresolved.
- **Per-field HTML form slots (`render_op_form(..., skip_fields?, render_field?)`
  and `@wb.FormFieldContext`)**: hide an input the page carries out of band, or
  own one field's markup, without weakening any form invariant. See
  [Form values and drafts](#form-values-and-drafts).
- **Two form checks closed around their gap**: a `.secret()` **root** object now
  refuses a GET form (`form.secret_in_get`) and blanks every field of its POST
  form, where before only a field carrying the marker itself was caught; and
  `_csrf` is rejected as a reserved field (`form.reserved_field`) before a route
  path parameter of that name can skip the check. Both report the codes they
  always reported, so only an op that was relying on the gap changes behaviour.
- **`testkit` additions**: `check_webmcp_form_contract` takes the same
  `skip_fields`, and now rejects a named `<button>` for a skipped field or a
  route path parameter, which a flat control check used to miss.
  `FaultView` carries `write_outcome`, so
  `check_three_transport_fault_parity` proves HTTP, Streamable HTTP MCP and
  STDIO MCP hand an agent the same settlement marker. The struct stays
  read-only, so only an exhaustive pattern written without `..` needs updating.

## Migrating from 0.3 to 0.4

Upgrade `z23cc/webbit` and `z23cc/webbit_native` together to `0.4.0` (and
`z23cc/webbit_browser` to `0.1.1` if used). All `0.3.0` specs, handlers,
policies, replay stores, and tests remain 100% source-compatible:

- **Custom store injection in `TestHarness` (`TestHarness::new(..., idempotency?=...)`)**:
  Pass any custom or persistent `&@wb.IdempotencyStore` directly to
  `TestHarness::new` so `http_call`, `mcp_http_call`, `mcp_stdio_call`, `call`,
  and `check_three_transport_replay_parity` run against your real store.
- **Reconciliation hints on `idempotency.outcome_unknown` & `settle_failed` (`OpSpec::new(..., reconcile_ops=...)`)**:
  Declare optional `reconcile_ops=["..."]` on `OpSpec::new` (validated by
  `App::verify` via `verify.unknown_reconcile_op`). When omitted, Webbit
  automatically inherits `suggested_ops` from any `OutcomeUnknown` fault in
  `error_samples`. Both `idempotency.outcome_unknown` and
  `idempotency.settle_failed` now carry those `suggested_ops` so retrying
  agents keep their recovery path.
- **Signal-aware graceful shutdown (`NativeHttpServer::serve_graceful`)**:
  `z23cc/webbit_native/runtime` adds `serve_graceful(on_shutdown?=...)`,
  converting external cancellation (including `SIGINT`/`SIGTERM`) into a
  bounded drain up to `shutdown_grace_ms` and running `on_shutdown` protected
  from cancellation.
- **Readable `schema::record` signatures**: `RecordBuilder` and `record` use
  self-documenting type parameter names (`Record`, `FirstField`, `Field`, `Rest`)
  in `.mbti` snapshots.

## Migrating from 0.2 to 0.3

Upgrade `z23cc/webbit` and `z23cc/webbit_native` together to `0.3.0`. Core
operation specs, policies, handlers, replay stores, HTTP, MCP, HTML, and
`testkit` APIs remain source-compatible with `0.2.0`.

- **Browser WebMCP bridge moved to `z23cc/webbit_browser@0.1.0`**:
  `z23cc/webbit/browser` has been extracted out of the core module so
  `z23cc/webbit` is 100% pure MoonBit with zero `extern "js"` and zero
  platform-specific interface exceptions across `native`, `js`, and `wasm-gc`.
  Browser JS entry points should add `"z23cc/webbit_browser@0.1.0"` to
  `moon.mod` and replace `"z23cc/webbit/browser" @browser` with
  `"z23cc/webbit_browser" @browser` in `moon.pkg`. All browser symbols and
  signatures remain unchanged.
- **Native runtime observability hooks**: `z23cc/webbit_native/runtime` adds
  optional `observer? : &RuntimeObserver` on `HttpServerConfig::new` and
  `StdioServerConfig::new`, plus `RuntimeEvent` and `MemoryRuntimeObserver`.
- **Standalone Issues example**: The repository example moved from
  `packages/webbit-native/examples/issues` to the top-level module
  `examples/issues` (`z23cc/issues_example`).

## Migrating from 0.1 to 0.2

Upgrade `z23cc/webbit` and `z23cc/webbit_native` together to `0.2.0`. All
existing `0.1.0` specs, handlers, policies and custom `IdempotencyStore`
implementations remain source-compatible with one test-side detail (`TraceEvent.tenant`):

- **Uncertain write outcomes (`WriteOutcome` & `Fault::outcome_unknown`)**:
  `Fault` now carries a process-local `write_outcome : WriteOutcome` field
  (`Known` by default). Use `@wb.Fault::outcome_unknown(...)` when a handler
  cannot prove rollback (for example, a remote call that timed out after
  possible commit). Keyed writes returning `Unknown` never call `abort`.
- **Local handle cleanup (`IdempotencyStore::abandon`)**: `IdempotencyStore`
  adds a default no-op `async fn abandon(Self, ReplayLease) -> Unit nocancel`.
  Existing stores compile unchanged. Single-database transaction stores (such
  as SQLite `BEGIN IMMEDIATE` stores) should implement `abandon` to roll back
  uncommitted transactions and release local write locks on cancellation or
  `OutcomeUnknown`.
- **Resource-level authorization before replay (`bind(..., authorize?=...)`)**:
  Pass optional `authorize=(cap, input) => ...` to `@wb.bind` for per-record
  ACLs that must reject revoked callers even when a historical replay receipt
  exists.
- **Tenant traces (`TraceEvent.tenant`)**: `TraceEvent` adds `tenant : String?`
  (auto-populated from `Principal` in Core and MCP traces). Tests asserting
  exact `TraceEvent` equality with `TraceEvent::new(...)` should pass
  `tenant="default"` (or the identity's tenant).
- **Validation recovery hints (`Fault::validation`)**: `Fault::validation` now
  accepts optional `suggested_ops~ : Array[String] = []`.
- **Store conformance (`testkit::check_idempotency_store_conformance`)**: Run
  this pure suite against any custom `IdempotencyStore` to verify lease tokens,
  JSON snapshot isolation, scope isolation, `abort`/`abandon`/`OutcomeUnknown`,
  and TTL retention rules.

## Packages

- **`z23cc/webbit`** (root author facade, `@wb`): re-exports the canonical authoring API (`schema`, `spec`, `core`, `http`, `mcp`, `html`) via `pub using`. Zero third-party dependencies and zero `extern "js"`.
- **`z23cc/webbit/schema`**: single-pass cached bidirectional `ObjectBuilder[S]` / `RecordBuilder` (`string`, `int`, `double`, `boolean`, `enum_str`, `nullable`, `array`, `map`, `empty_object`, `req_default`, RFC 6901 pointers, `secret=true` redaction, and form coercion/round-trip verification).
- **`z23cc/webbit/spec`**: read-only `pub` contracts (`Access`, `Effect`, `WriteOutcome`, `HttpBind`, `McpBind`, `WebMcpBind`, canonical route segment overlap classifier, `Fault` including `Fault::outcome_unknown`, `Fault::internal(..., suggested_ops=...)`, and `Fault::validation(..., suggested_ops=...)`, `IntoFault`, `OpSpec` with `reconcile_ops`).
- **`z23cc/webbit/core`**: `Authenticator`, read-only `Principal`, stock `Policy` factories, `bind` with optional pre-replay `authorize(C, I)`, atomic lease `IdempotencyStore` with SHA-256 input digests and `nocancel` `complete`/`abort`/`abandon`, `TraceSink` with `TraceEvent.tenant`, typed `App::call`, `App::verify`, and scope-filtered discovery.
- **`z23cc/webbit/http`**: Sans-IO lossless `HttpRequest`/`HttpResponse`, streaming `BodySink`, injection-safe `SseEvent`, authenticated `RawRoute` & `RawRoute::form_post`, specificity `Router` with auto `HEAD`/`OPTIONS`, and `/llms.txt` + OpenAPI 3.1 projection.
- **`z23cc/webbit/mcp`**: first-party Sans-IO MCP JSON-RPC 2.0 server (`2025-11-25` / `2025-06-18`), unconditional `Origin` allowlist gate, Streamable HTTP, progressive discovery meta-tools, and bounded STDIO framing + `InFlightRegistry` cancellation.
- **`z23cc/webbit/html`**: XSS-safe `Html` builder (`text`, `el`, `fragment`, `raw_trusted`, `Html::render`), declarative WebMCP `render_op_form` (with `skip_fields` and `render_field` application slots over a read-only `FormFieldContext`), `render_document`, `page_route`, and `form_action_route`.
- **`z23cc/webbit/testkit`**: zero-port typed `TestHarness[Env]` (with optional custom `idempotency?` store), `VirtualClock`, HTML WebMCP contract checker (`skip_fields`-aware), transport-neutral `FaultView` carrying `write_outcome`, SSE `drain_body`, `check_idempotency_store_conformance`, and three-transport replay/fault/security/privacy conformance checks.
- **Separate experimental module — `z23cc/webbit_browser@0.1.3`**: W3C WebMCP (`document.modelContext.registerTool`) & progressive-enhancement browser bridge (`packages/webbit-browser`).

## License

Apache-2.0. See `LICENSE` in this module.
