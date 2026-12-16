# A stock ledger that survives restarts

Two Webbit processes can serve the same local SQLite file. Each tenant
starts with five bolts. Deduct two, then retry on a different transport
after restarting. The original result is three even if another customer
has since taken the last three.

## Build and verify

From the Webbit repository root, use MoonBit, Python 3 with SQLite,
`unzip` and the system SQLite development files (`libsqlite3-dev` on Ubuntu).
The first build needs access to Mooncakes for this example's dependencies.

```sh
moon check --target native
python3 scripts/verify_packages.py
sh examples/ledger/check.sh
```

The [build script](check.sh) extracts both local module ZIPs into a
temporary workspace, checks the spec on all three targets and builds the
native server. Only this example imports `KKKIIO/sqlite`. Its native
binding declares both SQLite connection and statement handles as
`#external`, so MoonBit leaves their lifetime to SQLite. The example
selects `moonbitlang/x@0.5.10` because the driver's older dependency
uses a legacy manifest.

[The integration test](verify.py) runs two HTTP servers against a temporary
database and starts an MCP STDIO process after they exit. It checks the
HTTP responses, MCP results, inventory and stored receipts, including
rollback when a SQLite trigger rejects a receipt. On macOS the script
also runs a [Guard Malloc check](verify_guard.py) to catch invalid
handle access during startup, reads, writes and replay. The verified
executable stays at `_build/ledger.exe`.

The upgrade check starts with two receipts captured from commit `fa244af`.
HTTP and MCP STDIO must replay both historical balances (three and two)
while the live balance stays at two. Reusing the second key with a different
quantity must return 409. Two additional fixtures cover a saved contract
violation and a result missing the current required field. Both must return
`internal.output_contract` without changing either table. Keep these fixtures
fixed during upgrades. A failure calls for a migration review.

A separate STDIO check sends a deduction and cancellation together before the
worker runs. Only the following ping gets a reply. The database must still
contain five bolts and zero receipts for that run.

## Try it

Start a loopback server in a terminal. Use a fresh database file for the demo.

```sh
_build/ledger.exe --http _build/bolts.db
```

Copy the printed URL into another terminal. Run the same request twice,
or restart the server with the same file and update the URL between calls.

```sh
base=http://127.0.0.1:PORT
curl -sS "$base/items/bolts/take" \
  -H 'Authorization: Bearer alice' -H 'Content-Type: application/json' \
  -H 'Idempotency-Key: order-1' -d '{"qty":2}'
curl -sS "$base/items/bolts" -H 'Authorization: Bearer reader'
```

For MCP over HTTP use `$base/mcp` with the same authorization. For STDIO
launch `_build/ledger.exe --stdio _build/bolts.db` from the same directory.
After initialization, call `tools/list` to see the available tools and
replay contract. These `tools/call` params replay the HTTP deduction.

```json
{
  "name": "stock_take",
  "arguments": {"id": "bolts", "qty": 2},
  "_meta": {"idempotencyKey": "order-1"}
}
```

The demo uses fixed identities. STDIO runs as Alice in `north`. HTTP tokens
`alice` and `bob` can read and write in `north`. The `reader` token can only
read there. The `south` token selects Alice in a different tenant. Changing
the subject or tenant starts a separate replay scope. Keep this example
local and use real authentication before sharing a service.

## Transaction boundary

1. The [spec](ledger_api_spec/stock.mbt) requires a replay key. The
   [application](server/main.mbt) checks the caller's scope. Webbit
   validates the input and computes a digest before calling the store.
2. [Ledger.begin](server/replay.mbt) opens a dedicated connection and
   starts `BEGIN IMMEDIATE` before looking up the tenant, subject, operation
   and key. Competing writers wait up to one second. A matching receipt
   returns the historical result. Changed arguments return
   `409 idempotency.digest_mismatch`.
3. For a new key the [handler](server/stock.mbt) checks the balance and
   updates it on that connection. The store checks the lease and digest,
   writes the terminal outcome and commits both changes together.
   A business error rolls back. A failed receipt insert closes the
   uncommitted connection and rolls back the deduction.
4. A process exit before commit leaves neither change. After commit, the
   receipt survives a lost reply. Call `stock_get` for the current balance.
   On `idempotency.settle_failed`, stop automatic retries and check the
   receipt for that scope. Keep the original key and arguments.

This deliberately small example uses one synchronous writer per process.
Keep the handler local and free of suspension points. Blocking SQLite calls
can delay other requests. Use a dedicated database worker for longer tasks.
The transaction covers only this SQLite file. It cannot roll back calls to
other services. Receipts are retained indefinitely (`replay_ttl_ms=0`),
so plan storage and retention before using this pattern at scale.

For a standalone, cloneable application template consuming public Mooncakes
`0.6.0` with a NUL-safe `libsqlite3` binding, `abandon(lease)` rollback,
pre-replay `authorize(C, I)` ACL revocation, `RuntimeObserver`, and
`serve_graceful` `SIGTERM` draining, see
[`z23cc/webbit-starter`](https://github.com/z23cc/webbit-starter).
