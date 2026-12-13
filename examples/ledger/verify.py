#!/usr/bin/env python3
"""Verify the ledger over real subprocess transports. Usage: verify.py BINARY."""

import concurrent.futures
from contextlib import closing, contextmanager, ExitStack
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import re
import select
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Barrier
from time import monotonic

TIMEOUT = 10
ITEM = "/items/bolts"
VERSION = "2025-11-25"


def read_line(pipe, label):
    deadline = monotonic() + TIMEOUT
    line = bytearray()
    while not line.endswith(b"\n"):
        remaining = deadline - monotonic()
        if remaining <= 0 or not select.select([pipe], [], [], remaining)[0]:
            raise TimeoutError(f"timed out reading {label}: {line!r}")
        chunk = os.read(pipe.fileno(), 1)
        assert chunk, f"unexpected EOF reading {label}: {line!r}"
        line.extend(chunk)
    return bytes(line)


@contextmanager
def serve(binary, mode, db):
    stdio = mode == "--stdio"
    with subprocess.Popen(
        [binary, mode, db], stdin=subprocess.PIPE if stdio else subprocess.DEVNULL,
        stdout=subprocess.PIPE if stdio else subprocess.DEVNULL,
        stderr=None if stdio else subprocess.PIPE,
    ) as process:
        try:
            if stdio:
                assert process.stdin is not None
                os.set_blocking(process.stdin.fileno(), False)
                yield process
                process.stdin.close()
                assert process.wait(timeout=TIMEOUT) == 0, process.returncode
            else:
                banner = read_line(process.stderr, "HTTP listen banner")
                match = re.fullmatch(rb"http://127\.0\.0\.1:([0-9]+)\s*", banner)
                assert match, f"unexpected HTTP listen banner: {banner!r}"
                yield int(match[1])
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=TIMEOUT)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=TIMEOUT)


def http(port, path, who="alice", *, body=None, headers=None, status=200):
    headers = dict(headers or {})
    if who is not None:
        headers["Authorization"] = f"Bearer {who}"
    verb = "GET" if body is None else "POST"
    if body is not None:
        headers["Content-Type"] = "application/json"
    with closing(HTTPConnection("127.0.0.1", port, timeout=TIMEOUT)) as conn:
        conn.request(verb, path, None if body is None else json.dumps(body), headers)
        with conn.getresponse() as response:
            wire = response.read()
            assert response.status == status, (who, verb, path, status, response.status, wire)
            return json.loads(wire)


def take(port, qty=2, *, who="alice", key="race", status=200):
    headers = {} if key is None else {"Idempotency-Key": key}
    return http(port, ITEM + "/take", who, body={"qty": qty}, headers=headers, status=status)


def write_stdio(process, *requests):
    wire = "".join(json.dumps(request) + "\n" for request in requests).encode()
    methods = [request["method"] for request in requests]
    if not select.select([], [process.stdin], [], TIMEOUT)[1]:
        raise TimeoutError(f"timed out writing STDIO {methods}")
    assert os.write(process.stdin.fileno(), wire) == len(wire), methods


def rpc(target, method, params=None, *, who="alice"):
    request = {"jsonrpc": "2.0", "method": method}
    notification = method.startswith("notifications/")
    if not notification:
        request["id"] = 1
    if params is not None:
        request["params"] = params
    if isinstance(target, int):
        response = http(target, "/mcp", who, body=request, headers={
            "MCP-Protocol-Version": VERSION, "Accept": "application/json, text/event-stream",
        })
    else:
        write_stdio(target, request)
        if notification:
            return None
        response = json.loads(read_line(target.stdout, f"STDIO {method}"))
    assert response.get("id") == request["id"] and "result" in response, (method, response)
    return response["result"]


def tool(target, name, *, item="bolts", qty=None, key=None, fault=None):
    params = {"name": name, "arguments": {"id": item}}
    if qty is not None:
        params["arguments"]["qty"] = qty
    if key is not None:
        params["_meta"] = {"idempotencyKey": key}
    result = rpc(target, "tools/call", params)
    if fault is None:
        assert result["isError"] is False, result
        return result["structuredContent"]["remaining"]
    problem = result.get("_meta", {}).get("webbit_fault", {})
    assert result["isError"] is True and (problem.get("status"), problem.get("code")) == fault, result


def initialize(stdio):
    init = rpc(stdio, "initialize", {
        "protocolVersion": VERSION, "capabilities": {},
        "clientInfo": {"name": "ledger-verify", "version": "1"},
    })
    assert init["protocolVersion"] == VERSION, init
    rpc(stdio, "notifications/initialized")


def verify(binary, db):
    def stock():
        return dict(sql.execute("SELECT tenant, remaining FROM stock WHERE item = 'bolts'"))

    def receipts():
        return sql.execute("SELECT * FROM receipts ORDER BY tenant, subject, op, key").fetchall()

    with ExitStack() as resources:
        with serve(binary, "--http", db) as first, serve(binary, "--http", db) as second:
            sql = resources.enter_context(closing(sqlite3.connect(db, timeout=TIMEOUT, isolation_level=None)))
            assert first != second
            assert http(first, ITEM)["remaining"] == 5
            for who, key, qty, status in [(None, "anon", 2, 401), ("reader", "read", 2, 403),
                                          ("alice", None, 2, 422), ("alice", "bad", 0, 422)]:
                problem = take(first, qty, who=who, key=key, status=status)
                if key is None:
                    assert problem["code"] == "idempotency.key_required", problem
                assert stock() == {"north": 5, "south": 5} and receipts() == []

            for who, expected in [("reader", {"stock_get"}), ("alice", {"stock_get", "stock_take"})]:
                tools = {entry["name"]: entry for entry in rpc(first, "tools/list", who=who)["tools"]}
                assert tools.keys() == expected, (who, tools)
                assert "webbit_replay" not in tools["stock_get"].get("_meta", {}), tools["stock_get"]
                if who == "alice":
                    replay = tools["stock_take"]["_meta"]["webbit_replay"]
                    assert replay["required"] is True and replay["available"] is True, replay
                    assert replay["ttl_ms"] is None and replay["key"] == "params._meta.idempotencyKey", replay

            gate = Barrier(2, timeout=TIMEOUT)
            def compete(port):
                gate.wait()
                return take(port)
            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                calls = [pool.submit(compete, port) for port in (first, second)]
                assert [call.result(timeout=TIMEOUT * 2) for call in calls] == [{"remaining": 3}] * 2
            assert stock() == {"north": 3, "south": 5} and len(receipts()) == 1
            assert tool(second, "stock_get") == 3
            tool(second, "stock_take", qty=1, key="race", fault=(409, "idempotency.digest_mismatch"))
            assert stock() == {"north": 3, "south": 5} and len(receipts()) == 1
            assert take(second, who="bob") == {"remaining": 1}
            assert take(first, who="south") == {"remaining": 3}
            assert stock() == {"north": 1, "south": 3} and len(receipts()) == 3

        saved = receipts()
        with serve(binary, "--stdio", db) as stdio:
            initialize(stdio)
            assert tool(stdio, "stock_take", qty=2, key="race") == 3
            assert tool(stdio, "stock_get") == 1
        assert stock() == {"north": 1, "south": 3} and receipts() == saved

        with serve(binary, "--http", db) as port:
            assert take(port, key="overdraw", status=409)["code"] == "stock.insufficient"
            assert stock() == {"north": 1, "south": 3}
            saved = receipts()
            sql.execute("BEGIN IMMEDIATE")
            try:
                started = monotonic()
                problem = take(port, 1, key="rollback", status=503)
                elapsed = monotonic() - started
                assert problem["code"] == "idempotency.store_unavailable", problem
                assert 0.9 <= elapsed < 3, f"expected ~1s SQLite busy timeout, got {elapsed:.3f}s"
            finally:
                sql.execute("ROLLBACK")
            assert stock() == {"north": 1, "south": 3} and receipts() == saved

            sql.execute("CREATE TRIGGER reject_receipt BEFORE INSERT ON receipts "
                        "BEGIN SELECT RAISE(ABORT, 'verify settlement rollback'); END")
            try:
                problem = take(port, 1, key="rollback", status=500)
                assert problem["code"] == "idempotency.settle_failed", problem
                assert stock() == {"north": 1, "south": 3} and receipts() == saved
            finally:
                sql.execute("DROP TRIGGER reject_receipt")
            assert take(port, 1, key="rollback") == {"remaining": 0}
            assert stock() == {"north": 0, "south": 3} and len(receipts()) == len(saved) + 1


def ledger_snapshot(sql):
    return (sql.execute("SELECT * FROM stock ORDER BY tenant, item").fetchall(),
            sql.execute("SELECT * FROM receipts ORDER BY tenant, subject, op, key").fetchall())


def verify_saved_receipt(binary, db):
    # Captured from fa244af using stock_take for 2 units, then another key for 1.
    # The first receipt's historical balance is 3 while the live balance is 2.
    take_one_digest = "a567d9a08d9cd0616247a62ab76dc37d646ede2fc6f92ae66182a7f1c7660b91"
    with closing(sqlite3.connect(db, timeout=TIMEOUT)) as sql:
        sql.executescript("""
            CREATE TABLE stock(
              tenant TEXT NOT NULL, item TEXT NOT NULL,
              remaining INTEGER NOT NULL CHECK(remaining >= 0), PRIMARY KEY(tenant, item)
            );
            CREATE TABLE receipts(
              tenant TEXT NOT NULL, subject TEXT NOT NULL, op TEXT NOT NULL,
              key BLOB NOT NULL, digest TEXT NOT NULL, outcome TEXT NOT NULL,
              PRIMARY KEY(tenant, subject, op, key)
            );
            INSERT INTO stock VALUES ('north','bolts',2), ('south','bolts',5);
        """)
        sql.executemany("INSERT INTO receipts VALUES ('north','alice','stock_take',?,?,?)", [
            (b"legacy-take", "1fc6167444bdc4fc353f40ccf2bfcd1582fd4c55ba52871257944787e5b4f9a1",
             '{"ok":{"remaining":3}}'),
            (b"later-take", take_one_digest, '{"ok":{"remaining":2}}'),
            # Model the old violation marker and a success predating the current DTO.
            (b"legacy-violation", take_one_digest, '{"violation":true}'),
            (b"legacy-output", take_one_digest, '{"ok":{"balance":2}}'),
        ])
        sql.commit()

        saved = ledger_snapshot(sql)
        replays = (("legacy-take", 2, 3), ("later-take", 1, 2))
        with serve(binary, "--http", db) as port:
            for key, qty, remaining in replays:
                replayed = take(port, qty, key=key)
                assert replayed == {"remaining": remaining}, (key, replayed)
            problem = take(port, 2, key="later-take", status=409)
            assert problem["code"] == "idempotency.digest_mismatch", problem
            post = http(port, "/openapi.json")["paths"]["/items/{id}/take"]["post"]
            http_schema = post["responses"]["200"]["content"]["application/json"]["schema"]
        assert ledger_snapshot(sql) == saved, "HTTP replay changed the saved ledger"

        with serve(binary, "--stdio", db) as stdio:
            initialize(stdio)
            tools = {entry["name"]: entry for entry in rpc(stdio, "tools/list")["tools"]}
            mcp_schema = tools["stock_take"]["outputSchema"]
            for key, qty, remaining in replays:
                replayed = rpc(stdio, "tools/call", {
                    "name": "stock_take", "arguments": {"id": "bolts", "qty": qty},
                    "_meta": {"idempotencyKey": key},
                })
                assert replayed["isError"] is False, (key, replayed)
                assert replayed["structuredContent"] == {"remaining": remaining}, (key, replayed)
            tool(stdio, "stock_take", qty=2, key="later-take",
                 fault=(409, "idempotency.digest_mismatch"))
        assert ledger_snapshot(sql) == saved, "STDIO replay changed the saved ledger"

        for transport, schema in (("OpenAPI", http_schema), ("MCP", mcp_schema)):
            assert schema["type"] == "object" and schema["required"] == ["remaining"], (transport, schema)
            field = schema["properties"].get("remaining", {})
            assert field.get("type") == "integer", (transport, schema)
            for _, _, remaining in replays:
                assert field.get("minimum", remaining) <= remaining <= field.get("maximum", remaining), (
                    transport, schema,
                )


def verify_saved_faults(binary, db, mode):
    code = "internal.output_contract"
    with closing(sqlite3.connect(db, timeout=TIMEOUT)) as sql, serve(binary, mode, db) as target:
        saved = ledger_snapshot(sql)
        if mode == "--stdio":
            initialize(target)
        for key in ("legacy-violation", "legacy-output"):
            if mode == "--http":
                problem = take(target, 1, key=key, status=500)
                assert problem["code"] == code, (key, problem)
            else:
                tool(target, "stock_take", qty=1, key=key, fault=(500, code))
            assert ledger_snapshot(sql) == saved, (mode, key, "fault replay changed the saved ledger")


def verify_stdio_cancellation(binary, db):
    with serve(binary, "--stdio", db) as stdio:
        initialize(stdio)
        assert rpc(stdio, "ping") == {}
        # Queue the cancellation directly behind the call in one pipe write.
        write_stdio(
            stdio,
            {"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {
                "name": "stock_take", "arguments": {"id": "bolts", "qty": 2},
                "_meta": {"idempotencyKey": "cancelled-take"},
            }},
            {"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 8}},
            {"jsonrpc": "2.0", "id": 9, "method": "ping"},
        )
        reply = json.loads(read_line(stdio.stdout, "STDIO ping after cancellation"))
        assert reply == {"jsonrpc": "2.0", "id": 9, "result": {}}, reply
        trailing, _ = stdio.communicate(timeout=TIMEOUT)
        assert not trailing, trailing
    with closing(sqlite3.connect(db, timeout=TIMEOUT)) as sql:
        saved = ledger_snapshot(sql)
        assert saved == ([("north", "bolts", 5), ("south", "bolts", 5)], []), saved


if __name__ == "__main__":
    if len(sys.argv) != 2 or not __debug__:
        sys.exit(f"usage: {sys.argv[0]} BINARY")
    binary = Path(sys.argv[1]).resolve()
    with TemporaryDirectory(prefix="ledger-verify-") as temp:
        saved_db = Path(temp) / "saved.db"
        verify_saved_receipt(binary, saved_db)
        for mode in ("--http", "--stdio"):
            verify_saved_faults(binary, saved_db, mode)
        verify_stdio_cancellation(binary, Path(temp) / "cancelled.db")
        verify(binary, Path(temp) / "ledger.db")
        with serve(binary, "--http", Path(temp) / "nul.db") as port:
            tool(port, "stock_get", item="bolts\0tail", fault=(404, "stock.not_found"))
            tool(port, "stock_take", item="bolts\0tail", qty=1, key="bad-id", fault=(404, "stock.not_found"))
            assert tool(port, "stock_get") == 5
            assert tool(port, "stock_take", qty=1, key="prefix") == 4
            assert tool(port, "stock_take", qty=1, key="prefix\0tail") == 3
            assert tool(port, "stock_get") == 3
    print("Ledger verification passed")
