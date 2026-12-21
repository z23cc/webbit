# Webbit

[![CI](https://github.com/z23cc/webbit/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/z23cc/webbit/actions/workflows/ci.yml)
[![Mooncakes](https://img.shields.io/badge/mooncakes-z23cc%2Fwebbit%400.6.0-blue)](https://mooncakes.io/docs/z23cc/webbit)
[![License](https://img.shields.io/badge/license-Apache--2.0-green)](LICENSE)

**English** | [简体中文](README_zh.md)

Webbit is an **agent-first web framework for MoonBit**. Define an operation
once and expose it over HTTP and the Model Context Protocol (MCP). Both entry
points run the same validation, policy and handler.

- **Writing the app?** Use `OpSpec` to describe an operation, `bind` to attach
  its policy and handler, and `verify(strict=true)` to check declarations and
  sample requests before serving.
- **Calling the app?** Discover available tools and retry rules before writing.
  Structured errors tell you which input failed and what to try next.

[Quick start](#quick-start) ·
[Author one operation](packages/webbit/README.mbt.md#author-one-operation) ·
[Starter Template](https://github.com/z23cc/webbit-starter) ·
[Coding Agent Skill](skills/webbit/SKILL.md) ·
[Issues demo](#run-the-issues-app) ·
[Client integrations](#client-integrations)

## Why Webbit

- **One contract, multiple transports**: a single `OpSpec` drives REST HTTP,
  MCP (Streamable HTTP + STDIO), OpenAPI 3.1, `/llms.txt`, and zero-JS SSR /
  WebMCP HTML forms with identical schemas, policies, and handlers.
- **Write safety for retrying agents**: cross-transport idempotent replay
  (`replay=Required` / `Optional`), pre-replay per-record ACLs (`authorize`),
  explicit `OutcomeUnknown` signaling, and `reconcile_ops` recovery hints.
- **Machine-actionable errors & progressive discovery**: structured `Fault`
  payloads carry RFC 6901 `pointer`, `retryable`, `hint`, and `suggested_ops`;
  progressive MCP discovery (`webbit_list_toolsets` / `webbit_describe_op`)
  keeps large catalogs compact for agent context windows.
- **Zero-dependency core**: `z23cc/webbit` has zero third-party dependencies
  and zero `extern "js"`, compiling cleanly to `native`, `js`, and `wasm-gc`.
- **Fail-closed startup checks**: `verify(strict=true)` validates route
  collisions, path/query round-trips, defaults, samples, and `/llms.txt`
  budgets before a listener accepts traffic.

## Quick start

Requires MoonBit `1.0-rc2`.

### Clone the production starter (recommended)

For a ready-to-run service using Mooncakes `0.6.0` with a NUL-safe atomic
SQLite `IdempotencyStore`, pre-replay ACL revocation, `RuntimeObserver`,
`serve_graceful`, and `SIGKILL`/`SIGTERM` CI verification, start from
[`z23cc/webbit-starter`](https://github.com/z23cc/webbit-starter):

```sh
git clone https://github.com/z23cc/webbit-starter
cd webbit-starter
moon test --target native
```

### Add to an existing MoonBit module

```sh
moon add z23cc/webbit@0.6.0
moon add z23cc/webbit_native@0.6.0
# Optional experimental JS browser WebMCP bridge:
moon add z23cc/webbit_browser@0.1.3
```

Then follow [Author one operation](packages/webbit/README.mbt.md#author-one-operation)
or [Try a keyed write](packages/webbit/README.mbt.md#try-a-keyed-write) in the
core guide.

### Using a Coding Agent

Point Claude Code, Codex, Cursor, or another coding agent at
[`skills/webbit/SKILL.md`](skills/webbit/SKILL.md) (also bundled in
[`z23cc/webbit-starter`](https://github.com/z23cc/webbit-starter)). It gives
agents the exact `0.6.0` package layout, schema idioms, replay patterns, and
verification loop so new services compile on the first pass.

## One operation, two clients

In the [Issues app](examples/issues), these two calls
reach the [same rename handler](examples/issues/server/service.mbt).

| Client | Operation | Input |
| --- | --- | --- |
| HTTP | `PATCH /issues/ISS-2` | `{"title":"Review the release","expected_revision":1}` |
| MCP | `issues_rename` | `{"id":"ISS-2","title":"Review the release","expected_revision":1}` |

Both clients state the revision they read. `expected_revision` is required,
so neither a person nor an agent can submit an unconditional rename over a
concurrent writer. A new write with a stale revision returns
`409 revision_conflict`. Read the current issue and review the change before
submitting a new edit. The [workbench form](examples/issues/workbench_ui/results.mbt)
carries the revision in its action and omits the input control with
`render_op_form(..., skip_fields=...)`. The spec declares
`revision_pointer="/expected_revision"` and names `issues_list` as the
query clients can use to check an uncertain write.

<details>
<summary>See the MoonBit operation and its HTTP, MCP and WebMCP bindings</summary>

The [shared Issues spec](examples/issues/issues_api_spec/issues_spec.mbt) defines the schemas and sample data.

```moonbit
pub fn rename_issue_spec() -> @wb.OpSpec[
  RenameIssueInput,
  IssueView,
  IssueError,
] {
  @wb.OpSpec::new(
    name="issues_rename",
    toolset="issues",
    summary="Rename an existing issue",
    effect=Mutating,
    idempotent=false,
    input=rename_issue_input_schema(),
    output=issue_view_schema(),
    http=@wb.HttpBind::new(Patch, "/issues/{id}"),
    mcp=@wb.McpBind::default(),
    webmcp=@wb.WebMcpBind::named("issues_rename", title="Rename issue"),
    input_samples=[
      { id: "ISS-1", title: "Updated issue title", expected_revision: 1, },
    ],
    output_samples=[
      {
        id: "ISS-1",
        title: "Updated issue title",
        status: Open,
        tags: ["mcp"],
        revision: 2,
      },
    ],
    error_samples=[
      TitleTaken(title="Taken"),
      NotFound(id="ISS-999"),
      RevisionConflict(id="ISS-1", expected=1, actual=2),
    ],
    reconcile_ops=["issues_list"],
    revision_pointer="/expected_revision",
  )
}
```

</details>

### Retry a write

If the HTTP response gets lost, an agent can retry over MCP without
incrementing the issue revision twice. To do this, check the replay contract
**before the first request**, using the identity that will make the call.

| Client | Where to discover replay support | Where to send the key |
| --- | --- | --- |
| HTTP | `x-webbit-replay` in `/openapi.json` | `Idempotency-Key` header |
| Direct MCP | `_meta.webbit_replay` in `tools/list` | `params._meta.idempotencyKey` |
| Progressive MCP | `replay` in the [call or full description](packages/webbit/README.mbt.md#progressive-mcp-discovery) | `params.arguments.idempotency_key` beside `tool_name` in `webbit_call_op` |

When `available` is true, send a unique key with the original write. Retry
with the same tenant, subject, operation, key and arguments. For example, on
a fresh Issues server, the PATCH above with key `rename-42` advances ISS-2
from revision 1 to 2. Calling `issues_rename` through that server's `/mcp`
endpoint with the same key and original `expected_revision=1` returns the
saved revision 2. The revision check runs only for a new execution.

Both transports must share a store that still holds the result. The demo
loses its in-memory history on restart. If you get
`idempotency.outcome_unknown` or the result may have expired,
[reconcile the write](packages/webbit/README.mbt.md#recovering-a-keyed-write)
before retrying.

When a `replay=Required` handler is interrupted, its claim stays reserved
until the outcome can be established. The default `Optional` policy can
release a claim on ordinary cancellation. A handler that can commit before
an error or cancellation needs a durable business receipt in the same
transaction as the write. See the [SQLite ledger](examples/ledger/README.md).

### Recover from an error

If another issue already has that title, the agent can inspect `issues_list`
and choose a different title. The HTTP problem response and the MCP tool
result's `_meta.webbit_fault` include the same recovery fields.

```json
{
  "status": 409,
  "code": "title_taken",
  "pointer": "/title",
  "retryable": false,
  "hint": "Choose another title or inspect existing titles via issues_list.",
  "suggested_ops": ["issues_list"]
}
```

## Try a keyed write

The [stock example](packages/webbit/README.mbt.md#try-a-keyed-write) walks
through a complete keyed deduction: start with five units and deduct two over
HTTP, MCP HTTP, and MCP STDIO. All three transports report three units left
and the write counter stays at one.

- In `@wb.record`, declare fields in the order the constructor takes them.
  Each field supplies one argument after validation. For mappings that need
  named field handles, use `@wb.object`.
- The deduction uses `replay=Required`, so an authorized call without a key
  fails before any mutation. The Issues demo uses the default `replay=Optional`,
  so unkeyed writes execute independently.
  [Choosing a write contract](packages/webbit/README.mbt.md#choosing-a-write-contract)
  explains how this differs from `idempotent=true`.

<details>
<summary>Offline tryout from a local repository checkout (archive ZIPs)</summary>

From a checkout of this repository, Python 3 and `unzip` can unpack the
self-contained stock example alongside the local candidate archive:

```sh
moon check --target native
python3 scripts/verify_packages.py
demo=$(mktemp -d)
unzip -q _build/candidates/z23cc-webbit-0.6.0.zip -d "$demo/webbit"
unzip -q _build/stock-example.zip -d "$demo"
(cd "$demo" && moon test --target native stock/server)
echo "$demo/stock"
```

Edit `stock/stock_api_spec/take.mbt` for the contract and `stock/server/app.mbt`
for the handler.

</details>

### Keep a write across restarts

For a cloneable project template consuming public Mooncakes `0.6.0` with a
NUL-safe atomic SQLite `IdempotencyStore`, pre-replay resource ACL revocation,
`RuntimeObserver`, `serve_graceful`, and `SIGKILL`/`SIGTERM` CI verification,
start from **[`z23cc/webbit-starter`](https://github.com/z23cc/webbit-starter)**.

Inside this repository, the [SQLite ledger](examples/ledger) commits the stock
change and replay receipt together. After building local candidate archives
with `python3 scripts/verify_packages.py` (with SQLite development files
installed), run `sh examples/ledger/check.sh`. Two HTTP processes compete for
the same deduction, and a new MCP STDIO process then replays the original
balance from disk.

## Run the Issues app

### Zero-port replay check

Run this [in-process `TestHarness` suite](examples/issues/server/issues_testkit_wbtest.mbt)
from the repository root to create an issue over HTTP, retry over MCP HTTP and
MCP STDIO, and verify that the handler wrote once without opening a port:

```sh
moon test --target native examples/issues/server/issues_testkit_wbtest.mbt
```

### HTTP and browser

```sh
moon build --target js
moon run --target native examples/issues/cmd/main -- \
  --http --addr 127.0.0.1:0 \
  --web-asset _build/js/debug/build/z23cc/issues_example/cmd/web/web.js
```

Port `0` lets the OS choose a free port. Open the URL printed by the server,
sign in as **Demo Editor**, filter by `closed` and select **ISS-2**. Rename it
and refresh. The selection and filter persist, and the revision advances once.
The forms also work with JavaScript disabled.

The same server exposes `/llms.txt`, OpenAPI 3.1 at `/openapi.json`, MCP over
Streamable HTTP at `/mcp` and server-sent events for export progress. Discovery
reflects the caller's access and the operations mounted on this host.
With an authenticator configured, anonymous discovery points to sign-in
without listing restricted operations.

<details>
<summary>Check browser forms and experimental WebMCP</summary>

- Before sign-in the page shows no private issues. After sign-in a new
  search clears the selection, even when only one result matches.
- With JavaScript disabled, submit a short title to see inline errors
  (`422`). A valid creation redirects (`303`). The password field for
  `audit_token` stays empty on error and is excluded from WebMCP.
- In a browser with WebMCP support, call `issues_list` with `status=closed`,
  then `issues_select` with `{"id":"ISS-2"}`. Submit `issues_rename` and
  compare `visible_ids`, `selected_id` and `selected_revision` from
  `issues_ui_summary` with the visible page. Start a new search and check
  that the old rename form disappears.

</details>

### MCP over STDIO

For a local MCP client, launch the compiled server from the repository root.
Each process starts with its own in-memory data. The client exchanges JSON-RPC
messages on stdin and stdout. Diagnostics go to stderr.

```sh
moon build --target native
_build/native/debug/build/z23cc/issues_example/cmd/main/main.exe \
  --stdio --subject local-agent --scopes issues:read,issues:write
```

With the default settings, `tools/list` returns all seven tools in one
round trip. To try progressive discovery, append `--progressive-threshold 0`.
Call `webbit_list_toolsets`, then pass `{"toolset":"issues","detail":"call"}`
to `webbit_describe_op` to get the inputs and retry rules for just that group.
For a large group, [shortlist tools first](packages/webbit/README.mbt.md#progressive-mcp-discovery).

## Client integrations

**MoonBit clients** can share the service's `OpSpec` directly.
[op_binding](https://github.com/z23cc/op_binding) tracks drafts, revision
conflicts and idempotent retries. It can also bind fields to
[NativeBit](https://github.com/z23cc/nativebit) Signal controls. The
[macOS Issues client](https://github.com/z23cc/op_binding/tree/main/examples/macos_issues)
launches the Issues server from this repository.

**TypeScript clients** can generate types and operation descriptors from
Contract IR. The export includes MCP-only operations, whole input schemas,
`writeOnly` fields, revision pointers and reconciliation queries. With MoonBit
and Bun installed, run these commands from the repository root.

```sh
mkdir -p _build/client
moon run --target native examples/issues/cmd/contract_ir -- taskdesk > _build/client/taskdesk.ir.json
bun run tools/webbit-tsgen/cli.ts _build/client/taskdesk.ir.json -o _build/client/taskdesk.ts
```

Replace the `taskdesk` argument with `issues` to export the Issues contract.
The generated module provides types such as `Input<N>`, `Output<N>` and
`FaultCode<N>`. Your client supplies the transport. See
[webbit-tsgen](tools/webbit-tsgen/README.md) and the
[NativeBit TSX guide](https://github.com/z23cc/nativebit/tree/main/tools/nb-tsx).

## Packages

| Module | Version | Targets | Role |
| --- | --- | --- | --- |
| [`z23cc/webbit`](packages/webbit/README.mbt.md) | `0.6.0` | `native`, `js`, `wasm-gc` | Zero-dependency, zero-`extern "js"` core (`@wb` facade for schemas, specs, policies, HTTP, MCP, HTML; separate [`testkit`](packages/webbit/testkit)). |
| [`z23cc/webbit_native`](packages/webbit-native/README.mbt.md) | `0.6.0` | `native` | `moonbitlang/async` HTTP/1.1 & MCP STDIO runtime, [`RuntimeObserver`](packages/webbit-native/README.mbt.md#runtime-observability), [startup checks](packages/webbit-native/README.mbt.md#startup-checks), [timeouts & `serve_graceful`](packages/webbit-native/README.mbt.md#http-time-limits-and-shutdown), and [stock listener guide](packages/webbit-native/README.mbt.md#serve-the-keyed-stock-example). |
| [`z23cc/webbit_browser`](packages/webbit-browser/README.mbt.md) | `0.1.3` | `js` (portable core on all targets) | Experimental `0.x` W3C WebMCP and progressive-enhancement browser bridge, decoupled from the core API freeze. |

The [Issues app](examples/issues) lives as a standalone top-level module
(`z23cc/issues_example`) in this repository. The native archive ships only the
runtime and its tests. Use a checkout to build the example or to copy its
application code. Keep local workspace copies out of registry builds.

## Compatibility in 0.6.x

Use matching versions of `z23cc/webbit` and `z23cc/webbit_native`. Within the
0.6 series, patch releases preserve the documented operation and host APIs,
including `TestHarness`, HTTP and MCP bindings, `RuntimeObserver`, `serve_graceful`,
and custom replay stores. This covers implementations of public traits and
exhaustive matches on `BeginReplay`. A new required trait method or enum case
can break callers under `--deny-warn`. Changes that break these uses belong in
a new minor release with migration guidance. `z23cc/webbit_browser` is an
independent experimental `0.x` module.

Upgrading from `0.5.x` to `0.6.0` is source-compatible, except that the
read-only `OpMeta` and `OpSpec` each gained a field, so an exhaustive pattern
over either written without `..` needs updating. A `Public` operation bound with
`Policy::public_with` or `bind(..., authorize=...)` now publishes
`auth.unauthorized` and `auth.forbidden` in its standard fault catalog, because
both can still turn a caller away; `Policy::public_unit()` alone publishes
neither. The series adds the pure three-target `Contract IR` export
(`render_contract_ir`, `contract_ir_version`), which keeps every registered
operation including MCP-only ones, and the optional `revision_pointer` on
`OpSpec::new`. `App::verify` checks that pointer as
`verify.invalid_revision_pointer`, rejecting one that crosses or names a
`writeOnly` field and one carrying a bare `~`. See the
[0.5 to 0.6 migration guide](packages/webbit/README.mbt.md#migrating-from-05-to-06)
and the [0.4 to 0.5 guide](packages/webbit/README.mbt.md#migrating-from-04-to-05).

The [API baseline](scripts/fixtures/api/README.md) records packaged public
declarations by target and package (`0.6.sha256`, retaining `0.1.sha256`
through `0.5.sha256`). Updating a generated interface alone cannot
change this baseline. Review each difference for compatibility before accepting
new checksums. `z23cc/webbit_browser` is verified separately via its own
`.mbti` snapshots.

When upgrading an app, keep [retained replay keys](packages/webbit/README.mbt.md#upgrading-an-operation-with-retained-keys)
in scope. Even a compatible framework update cannot prevent an application
from changing an operation name, an input digest or a stored result shape.
The [ledger check](examples/ledger/README.md#build-and-verify) exercises
old receipts with the candidate server. If a receipt no longer decodes,
the server reports `internal.output_contract` and leaves the original
write and receipt untouched.

## Verify a checkout

Run these checks from the repository root with the CI toolchain
(`moonc v1.0.0-rc2+ca74ebe6d`), Python 3, Node.js and Bun (CI uses 1.4.5).

```sh
moon build --target native
moon build --target js
python3 scripts/verify_subprocess.py
node scripts/verify_workbench.mjs _build/js/debug/build/z23cc/issues_example/cmd/web/web.js
python3 scripts/verify_packages.py
python3 -B scripts/verify_listener.py
sh examples/ledger/check.sh
bun run tools/webbit-tsgen/verify.ts
```

These checks exercise real HTTP and STDIO subprocesses, a simulated WebMCP
host and isolated consumers of the local archives. The package check compares
the public interfaces on all supported targets, compiles a custom replay
store and builds a JS consumer using both browser bindings. It extracts
the stock example directly from the packaged README, tests it and saves
`_build/stock-example.zip`. The module ZIPs stay in `_build/candidates/`.
The listener check uses those archives to serve the stock example on
loopback HTTP and over STDIO. The ledger check replays existing SQLite receipts
against the candidate archives. The Bun check verifies Contract IR and generated
TypeScript. Nothing is published.

See [AGENTS.md](AGENTS.md) for the full three-target verification loop and
[LICENSE](LICENSE) for the Apache 2.0 terms.
