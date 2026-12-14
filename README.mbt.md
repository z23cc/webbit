# Webbit

[![CI](https://github.com/z23cc/webbit/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/z23cc/webbit/actions/workflows/ci.yml)

Webbit is an **agent-first web framework for MoonBit**. Define an operation
once and expose it over HTTP and the Model Context Protocol (MCP). Both entry
points run the same validation, policy and handler.

- **Writing the app?** Use `OpSpec` to describe an operation, `bind` to attach
  its policy and handler, and `verify(strict=true)` to check declarations and
  sample requests before serving.
- **Calling the app?** Discover available tools and retry rules before writing.
  Structured errors tell you which input failed and what to try next.

[Write your first operation](packages/webbit/README.mbt.md#author-one-operation) ·
[Try a keyed write](#try-a-keyed-write) ·
[Persistent Starter Template](https://github.com/z23cc/webbit-starter) ·
[Run the Issues app](#run-the-issues-app) ·
[Coding Agent Skill](skills/webbit/SKILL.md)

## Quick check

Run the commands below from the repository root with the CI toolchain
(`moonc v1.0.0-rc2+ca74ebe6d`).
This [test suite](examples/issues/server/issues_testkit_wbtest.mbt)
uses `TestHarness` to create an issue over HTTP, retry over MCP HTTP and MCP
STDIO, and check that the handler wrote once. It runs in process without
opening a port.

```sh
moon test --target native examples/issues/server/issues_testkit_wbtest.mbt
```

## One operation, two clients

In the [Issues app](examples/issues), these two calls
reach the [same rename handler](examples/issues/server/service.mbt).

| Client | Operation | Input |
| --- | --- | --- |
| HTTP | `PATCH /issues/ISS-2` | `{"title":"Review the release","expected_revision":1}` |
| MCP | `issues_rename` | `{"id":"ISS-2","title":"Review the release","expected_revision":1}` |

Both clients can send the revision they read. A new write with a stale
`expected_revision` returns `409 revision_conflict`. Read the current issue
and review the change before submitting a new edit. Omitting the field
allows an unconditional rename. The workbench supplies it automatically.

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
      { id: "ISS-1", title: "Updated issue title", expected_revision: Some(1), },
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

To start your own app, use Python 3 and `unzip` to unpack the
[stock example](packages/webbit/README.mbt.md#try-a-keyed-write) in a fresh
workspace. Start with five units and deduct two. All three transports report
three units left, and the write counter stays at one.

```sh
moon check --target native
python3 scripts/verify_packages.py
demo=$(mktemp -d)
unzip -q _build/candidates/z23cc-webbit-0.4.0.zip -d "$demo/webbit"
unzip -q _build/stock-example.zip -d "$demo"
(cd "$demo" && moon test --target native stock/server)
echo "$demo/stock"
```

Edit `stock/stock_api_spec/take.mbt` for the contract and `stock/server/app.mbt`
for the handler. In `@wb.record`, declare fields in the order the constructor
takes them. Each field supplies one argument after validation. For mappings
that need named field handles, use `@wb.object`.

The deduction uses `replay=Required`, so an authorized call
without a key fails before any mutation. The Issues demo uses the default
`replay=Optional`, so unkeyed writes execute independently.
[Choosing a write contract](packages/webbit/README.mbt.md#choosing-a-write-contract)
explains how this differs from `idempotent=true`.

### Keep a write across restarts

For a cloneable project template consuming public Mooncakes `0.4.0` with a
NUL-safe atomic SQLite `IdempotencyStore`, pre-replay resource ACL revocation,
`RuntimeObserver`, `serve_graceful`, and `SIGKILL`/`SIGTERM` CI verification,
start from **[`z23cc/webbit-starter`](https://github.com/z23cc/webbit-starter)**.

Inside this repository, the [SQLite ledger](examples/ledger) commits the stock
change and replay receipt together. With the module ZIPs from the previous step
and SQLite development files installed, run `sh examples/ledger/check.sh`. Two
HTTP processes compete for the same deduction. A new MCP STDIO process then
replays the original balance from disk.

## Run the Issues app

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

## Packages

- [`z23cc/webbit`](packages/webbit/README.mbt.md) has **zero third-party
  dependencies** and **zero `extern "js"`**, targeting native, JS and Wasm-GC.
  Import it as `@wb` for schemas, operations, policies, HTTP, MCP and HTML.
  Import [`testkit`](packages/webbit/testkit) separately.
- [`z23cc/webbit_native`](packages/webbit-native/README.mbt.md) uses
  `moonbitlang/async` for HTTP/1.1 and MCP STDIO with optional transport
  [`RuntimeObserver`](packages/webbit-native/README.mbt.md#runtime-observability)
  hooks. See
  the [runnable stock listener](packages/webbit-native/README.mbt.md#serve-the-keyed-stock-example),
  [startup checks](packages/webbit-native/README.mbt.md#startup-checks) and
  [timeouts and shutdown](packages/webbit-native/README.mbt.md#http-time-limits-and-shutdown).
- [`z23cc/webbit_browser`](packages/webbit-browser/README.mbt.md) is the
  separate experimental `0.x` W3C WebMCP and progressive-enhancement browser
  bridge, decoupled from the core API freeze.

The [Issues app](examples/issues) lives as a standalone top-level module
(`z23cc/issues_example`) in this repository. The native archive ships only the
runtime and its tests. Use a checkout to build the example or to copy its
application code.

Install the published modules from Mooncakes with `moon add z23cc/webbit@0.4.0`
in your application module. Add `moon add z23cc/webbit_native@0.4.0` for a
native listener, and optionally `moon add z23cc/webbit_browser@0.1.1` for a JS
browser bundle. For offline local candidates, [build and unpack the archives](#try-a-keyed-write).
Keep local workspace copies out of registry builds.

## Compatibility in 0.4.x

Use matching versions of `z23cc/webbit` and `z23cc/webbit_native`. Within the
0.4 series, patch releases preserve the documented operation and host APIs,
including `TestHarness`, HTTP and MCP bindings, `RuntimeObserver`, `serve_graceful`,
and custom replay stores. This covers implementations of public traits and
exhaustive matches on `BeginReplay`. A new required trait method or enum case
can break callers under `--deny-warn`. Changes that break these uses belong in
a new minor release with migration guidance. `z23cc/webbit_browser` is an
independent experimental `0.x` module.

Upgrading from `0.3.x` to `0.4.0` is source-compatible and adds optional
`TestHarness::new(..., idempotency?=...)` for custom store testing,
`OpSpec::new(..., reconcile_ops=...)` (plus automatic inheritance onto
`idempotency.outcome_unknown` and `idempotency.settle_failed`),
`NativeHttpServer::serve_graceful(on_shutdown?=...)`, and self-documenting
`schema::record` type parameter names. See the
[0.3 to 0.4 migration guide](packages/webbit/README.mbt.md#migrating-from-03-to-04).

The [API baseline](scripts/fixtures/api/README.md) records packaged public
declarations by target and package (`0.4.sha256`, retaining `0.1.sha256`,
`0.2.sha256`, and `0.3.sha256`). Updating a generated interface alone cannot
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

Run these checks from the repository root with MoonBit, Python 3 and Node.js.

```sh
moon build --target native
moon build --target js
python3 scripts/verify_subprocess.py
node scripts/verify_workbench.mjs _build/js/debug/build/z23cc/issues_example/cmd/web/web.js
python3 scripts/verify_packages.py
python3 -B scripts/verify_listener.py
```

These checks exercise real HTTP and STDIO subprocesses, a simulated WebMCP
host and isolated consumers of the local archives. The package check compares
the public interfaces on all supported targets, compiles a custom replay
store and builds a JS consumer using both browser bindings. It extracts
the stock example directly from the packaged README, tests it and saves
`_build/stock-example.zip`. The module ZIPs stay in `_build/candidates/`.
The listener check uses those archives to serve the stock example on
loopback HTTP and over STDIO. Nothing is published.

See [AGENTS.md](AGENTS.md) for the full three-target verification loop and
[LICENSE](LICENSE) for the Apache 2.0 terms.
