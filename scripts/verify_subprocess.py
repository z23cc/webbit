#!/usr/bin/env python3
"""End-to-end real OS subprocess verification for examples/issues/cmd/main:
1. --stdio mode: initialize -> tools/list (7 tools) -> issues_create -> replay -> validation fault -> EOF exit 0.
2. --http --addr 127.0.0.1:0 mode: /llms.txt privacy -> /openapi.json -> POST /issues -> POST /mcp replay ->
   forbidden Origin 403 -> POST /exports -> live SSE /exports/{id}/events.
"""

import json
import pathlib
import re
import subprocess
import sys
import urllib.error
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_BIN = (
    ROOT
    / "_build"
    / "native"
    / "debug"
    / "build"
    / "z23cc"
    / "webbit_native"
    / "examples"
    / "issues"
    / "cmd"
    / "main"
    / "main.exe"
)


def verify_stdio(bin_path: str) -> None:
    proc = subprocess.Popen(
        [
            bin_path,
            "--stdio",
            "--subject",
            "agent-cli",
            "--tenant",
            "acme",
            "--scopes",
            "issues:read,issues:write",
        ],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert proc.stdin is not None and proc.stdout is not None and proc.stderr is not None

    def rpc(obj: dict) -> dict | None:
        proc.stdin.write(json.dumps(obj) + "\n")
        proc.stdin.flush()
        if "id" in obj:
            line = proc.stdout.readline()
            assert line, "unexpected EOF on STDIO stdout"
            return json.loads(line)
        return None

    r1 = rpc(
        {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": "2025-11-25",
                "capabilities": {},
                "clientInfo": {"name": "ci-stdio-verifier", "version": "1.0"},
            },
        }
    )
    assert r1 is not None and r1["result"]["protocolVersion"] == "2025-11-25", r1

    rpc({"jsonrpc": "2.0", "method": "notifications/initialized"})

    r2 = rpc({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
    assert r2 is not None
    tool_names = {t["name"] for t in r2["result"]["tools"]}
    expected_tools = {
        "system_ping",
        "issues_list",
        "issues_create",
        "issues_rename",
        "issues_export_submit",
        "issues_export_status",
        "issues_export_cancel",
    }
    assert tool_names == expected_tools, f"tool mismatch: {tool_names}"

    create_params = {
        "name": "issues_create",
        "arguments": {"title": "Subprocess issue", "tags": ["ci"]},
        "_meta": {"idempotencyKey": "subproc-ci-1"},
    }
    r3 = rpc({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": create_params})
    r4 = rpc({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": create_params})
    assert r3 is not None and r4 is not None
    c1 = r3["result"]["structuredContent"]
    c2 = r4["result"]["structuredContent"]
    assert c1 == c2 and c1["id"] == "ISS-3", f"STDIO replay mismatch: {c1} vs {c2}"

    r5 = rpc(
        {
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": {"name": "issues_create", "arguments": {"title": "x", "tags": []}},
        }
    )
    assert r5 is not None
    assert r5["result"]["isError"] is True
    assert r5["result"]["_meta"]["webbit_fault"]["code"] == "input.invalid"

    proc.stdin.close()
    trailing_out = proc.stdout.read()
    stderr_text = proc.stderr.read()
    rc = proc.wait(timeout=5)
    assert rc == 0, f"STDIO subprocess exited {rc}, stderr={stderr_text!r}"
    assert trailing_out == "", f"unexpected trailing stdout: {trailing_out!r}"
    assert stderr_text == "", f"unexpected stderr in clean STDIO run: {stderr_text!r}"
    print(f"STDIO subprocess OK: {c1['id']}, tools={len(tool_names)}")


def verify_http(bin_path: str) -> None:
    proc = subprocess.Popen(
        [bin_path, "--http", "--addr", "127.0.0.1:0"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert proc.stderr is not None
    try:
        banner = proc.stderr.readline()
        match = re.search(r"http://127\.0\.0\.1:(\d+)", banner)
        assert match, f"missing listen banner on stderr, got: {banner!r}"
        base = f"http://127.0.0.1:{match.group(1)}"

        with urllib.request.urlopen(f"{base}/llms.txt", timeout=5) as resp:
            llms = resp.read().decode("utf-8")
            assert resp.status == 200 and "POST /mcp" in llms and "issues_create" not in llms

        with urllib.request.urlopen(f"{base}/openapi.json", timeout=5) as resp:
            oa = json.loads(resp.read().decode("utf-8"))
            assert resp.status == 200 and oa["openapi"].startswith("3.1")

        req_create = urllib.request.Request(
            f"{base}/issues",
            data=json.dumps({"title": "CI HTTP issue", "tags": ["http"]}).encode("utf-8"),
            headers={
                "Content-Type": "application/json",
                "Authorization": "Bearer editor-tok",
                "Idempotency-Key": "subproc-http-ci-1",
            },
            method="POST",
        )
        with urllib.request.urlopen(req_create, timeout=5) as resp:
            assert resp.status == 201
            created_http = json.loads(resp.read().decode("utf-8"))
            assert created_http["id"] == "ISS-3"

        mcp_body = json.dumps(
            {
                "jsonrpc": "2.0",
                "id": "http-replay",
                "method": "tools/call",
                "params": {
                    "name": "issues_create",
                    "arguments": {"title": "CI HTTP issue", "tags": ["http"]},
                    "_meta": {"idempotencyKey": "subproc-http-ci-1"},
                },
            }
        ).encode("utf-8")
        req_mcp = urllib.request.Request(
            f"{base}/mcp",
            data=mcp_body,
            headers={
                "Content-Type": "application/json",
                "Authorization": "Bearer editor-tok",
                "MCP-Protocol-Version": "2025-11-25",
            },
            method="POST",
        )
        with urllib.request.urlopen(req_mcp, timeout=5) as resp:
            assert resp.status == 200
            mcp_res = json.loads(resp.read().decode("utf-8"))["result"]
            assert mcp_res["isError"] is False
            assert mcp_res["structuredContent"] == created_http

        req_evil = urllib.request.Request(
            f"{base}/mcp",
            data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": "ping"}).encode("utf-8"),
            headers={
                "Content-Type": "application/json",
                "Origin": "https://evil.example.com",
            },
            method="POST",
        )
        try:
            urllib.request.urlopen(req_evil, timeout=5)
            raise AssertionError("expected HTTP 403 for disallowed Origin")
        except urllib.error.HTTPError as err:
            assert err.code == 403
            assert "mcp.origin_forbidden" in err.read().decode("utf-8")

        req_exp = urllib.request.Request(
            f"{base}/exports",
            data=b"{}",
            headers={
                "Content-Type": "application/json",
                "Authorization": "Bearer editor-tok",
            },
            method="POST",
        )
        with urllib.request.urlopen(req_exp, timeout=5) as resp:
            assert resp.status == 202
            exp_id = json.loads(resp.read().decode("utf-8"))["export_id"]

        req_sse = urllib.request.Request(
            f"{base}/exports/{exp_id}/events",
            headers={"Authorization": "Bearer reader-tok"},
            method="GET",
        )
        with urllib.request.urlopen(req_sse, timeout=5) as resp:
            assert resp.status == 200
            assert "text/event-stream" in resp.headers.get("Content-Type", "")
            sse_wire = resp.read().decode("utf-8")
            assert "event: progress" in sse_wire
            assert exp_id in sse_wire
            assert ": keep-alive" in sse_wire

        print(f"HTTP subprocess OK: {base}, replayed={created_http['id']}, sse={exp_id}")
    finally:
        proc.terminate()
        proc.wait(timeout=5)


def main() -> None:
    bin_path = sys.argv[1] if len(sys.argv) > 1 else str(DEFAULT_BIN)
    if not pathlib.Path(bin_path).is_file():
        print(f"Binary not found: {bin_path} (run `moon build --target native` first)", file=sys.stderr)
        sys.exit(1)
    verify_stdio(bin_path)
    verify_http(bin_path)


if __name__ == "__main__":
    main()
