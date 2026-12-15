#!/usr/bin/env python3
"""End-to-end real OS subprocess verification for examples/issues/cmd/main:
1. CLI hygiene:
   - --http --web-asset <missing> exits cleanly with rc=1 (no SIGABRT).
   - --stdio --web-asset <missing> ignores --web-asset and serves MCP cleanly.
2. --stdio mode:
   - Direct: initialize -> tools/list (7 tools) -> issues_create -> replay -> validation fault.
   - Progressive: discover the Issues call contract -> compare wire sizes -> rename -> replay.
   - Both exit cleanly on EOF.
3. --http --addr 127.0.0.1:0 --web-asset <web.js> mode (ephemeral port + derived loopback Origin):
   - /llms.txt privacy -> /openapi.json (no /ui/* or /assets/* pollution)
   - Anonymous GET / serves public sign-in shell ONLY (zero private issue titles leaked)
   - POST /ui/demo-login with extracted _csrf + real loopback Origin -> 303 + HttpOnly Set-Cookie
   - Authenticated GET / (with multi-cookie `theme=dark; sid=editor-cookie`) -> 200 private/no-store,
     WebMCP attrs, zero raw cookie leaked into HTML, and real _csrf extracted from create form
   - Authenticated GET /?status=closed&limit=0 -> 422 text/html (no silent 200 filter fallback)
   - GET /assets/web.js -> 200 text/javascript; nosniff
   - Zero-JS POST /ui/issues/create with extracted _csrf + real loopback Origin:
     422 HTML inline error + writeOnly no-echo, then 303 PRG + GET / reflects new issue
   - POST /issues JSON -> POST /mcp replay -> forbidden Origin 403
   - POST /exports -> live SSE /exports/{id}/events
   - Select a closed issue explicitly -> native rename form and retries -> PATCH replay.
"""

import json
import pathlib
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable
from html import escape, unescape
from itertools import count

ROOT = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_BIN = (
    ROOT
    / "_build"
    / "native"
    / "debug"
    / "build"
    / "z23cc"
    / "issues_example"
    / "cmd"
    / "main"
    / "main.exe"
)
DEFAULT_WEB_JS = (
    ROOT
    / "_build"
    / "js"
    / "debug"
    / "build"
    / "z23cc"
    / "issues_example"
    / "cmd"
    / "web"
    / "web.js"
)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


NO_REDIRECT_OPENER = urllib.request.build_opener(NoRedirect())


def extract_rename_action(html: str, issue_id: str) -> str:
    """The server mints each rename form's replay key, so read the real action."""
    m = re.search(
        rf'action="(/ui/issues/{re.escape(issue_id)}/rename\?[^"]*)"', html
    )
    assert m, f"missing rename form action for {issue_id}"
    return unescape(m.group(1))


def extract_form_csrf(html: str, action: str) -> str:
    pattern = (
        rf'<form\b[^>]*action="{re.escape(action)}"[^>]*>(.*?)</form>'
    )
    m = re.search(pattern, html, re.DOTALL | re.IGNORECASE)
    assert m, f"missing form with action={action!r} in HTML"
    form_body = m.group(1)
    cm = re.search(
        r'<input\b[^>]*name="_csrf"[^>]*value="([^"]+)"',
        form_body,
        re.IGNORECASE,
    )
    assert cm, f"missing non-empty hidden _csrf inside form action={action!r}"
    return cm.group(1)


def verify_cli_errors(bin_path: str) -> None:
    res = subprocess.run(
        [bin_path, "--http", "--addr", "127.0.0.1:0", "--web-asset", "/nonexistent/webbit-missing.js"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=5,
    )
    assert res.returncode == 1, f"expected clean exit code 1 (not SIGABRT), got {res.returncode}, stderr={res.stderr!r}"
    assert "failed to read --web-asset" in res.stderr, res.stderr
    assert "PanicError" not in res.stderr, res.stderr


def create_mcp_replay_params(tools: list[dict], value: str) -> dict:
    create = next(tool for tool in tools if tool["name"] == "issues_create")
    replay = create["_meta"]["webbit_replay"]
    assert replay["required"] is False and replay["available"] is True, replay
    path = replay["key"]
    assert path == "params._meta.idempotencyKey", replay
    assert path in create["description"], create
    _, section, key = path.split(".")
    return {section: {key: value}}


def verify_stdio(bin_path: str, *, progressive: bool = False) -> None:
    # Passing --web-asset pointing to a nonexistent file in --stdio mode MUST be ignored cleanly.
    exposure_args = ["--progressive-threshold", "0"] if progressive else []
    proc = subprocess.Popen(
        [
            bin_path,
            "--stdio",
            "--web-asset",
            "/nonexistent/ignored-in-stdio.js",
            "--subject",
            "agent-cli",
            "--tenant",
            "acme",
            "--scopes",
            "issues:read,issues:write",
            *exposure_args,
        ],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    stdin, stdout = proc.stdin, proc.stdout
    assert stdin is not None and stdout is not None and proc.stderr is not None

    def exchange(obj: dict) -> bytes:
        stdin.write(json.dumps(obj).encode("utf-8") + b"\n")
        stdin.flush()
        if "id" in obj:
            line = stdout.readline()
            assert line, "unexpected EOF on STDIO stdout"
            return line
        return b""

    def rpc(obj: dict) -> dict | None:
        line = exchange(obj)
        return json.loads(line) if line else None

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
    tools = r2["result"]["tools"]
    if progressive:
        verify_stdio_progressive(tools, exchange)
    else:
        verify_stdio_direct(tools, rpc)

    stdin.close()
    trailing_out = stdout.read()
    stderr_data = proc.stderr.read()
    rc = proc.wait(timeout=5)
    assert rc == 0, f"STDIO subprocess exited {rc}, stderr={stderr_data!r}"
    assert trailing_out == b"", f"unexpected trailing stdout: {trailing_out!r}"
    assert stderr_data == b"", f"unexpected stderr in clean STDIO run: {stderr_data!r}"
    mode = "progressive" if progressive else "direct"
    print(f"STDIO subprocess OK ({mode}): tools={len(tools)}")


def verify_stdio_direct(tools: list[dict], rpc: Callable[[dict], dict | None]) -> None:
    tool_names = {t["name"] for t in tools}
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
        **create_mcp_replay_params(tools, "subproc-ci-1"),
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


def verify_stdio_progressive(tools: list[dict], exchange: Callable[[dict], bytes]) -> None:
    tool_by_name = {tool["name"]: tool for tool in tools}
    assert tool_by_name.keys() == {"webbit_list_toolsets", "webbit_describe_op", "webbit_call_op"}
    schema = tool_by_name["webbit_describe_op"]["inputSchema"]
    detail = schema["properties"]["detail"]
    assert detail["type"] == "string" and detail["default"] == "full", detail
    assert set(detail["enum"]) == {"full", "call", "summary"}, detail
    assert "detail" not in schema.get("required", []), schema

    ids = count(3)

    def call(name: str, arguments: dict) -> tuple[dict, int]:
        request = {
            "jsonrpc": "2.0",
            "id": next(ids),
            "method": "tools/call",
            "params": {"name": name, "arguments": arguments},
        }
        line = exchange(request)
        result = json.loads(line)["result"]
        assert result["isError"] is False, result
        return result["structuredContent"], len(line.rstrip(b"\r\n"))

    toolsets, _ = call("webbit_list_toolsets", {})
    assert "issues" in toolsets["toolsets"], toolsets
    scope = {"toolset": "issues"}
    default, default_bytes = call("webbit_describe_op", scope)
    full, _ = call("webbit_describe_op", {**scope, "detail": "full"})
    call_description, call_bytes = call("webbit_describe_op", {**scope, "detail": "call"})
    assert default == full
    assert [op["tool_name"] for op in call_description["operations"]] == [
        op["tool_name"] for op in full["operations"]
    ]
    assert call_bytes * 4 <= default_bytes * 3, (
        f"expected at least 25% smaller describe response, got {call_bytes}/{default_bytes} bytes"
    )

    rename = next(op for op in call_description["operations"] if op["tool_name"] == "issues_rename")
    # An agent cannot omit the revision it read, so it cannot overwrite a
    # concurrent writer by submitting an unconditional rename.
    assert set(rename["input_schema"]["required"]) == {
        "id",
        "title",
        "expected_revision",
    }, rename
    replay = rename["replay"]
    assert replay["available"] is True and replay["key"] == "arguments.idempotency_key", replay
    _, key = replay["key"].split(".", 1)

    edit = {
        "id": "ISS-2",
        "title": "Renamed through progressive STDIO",
        "expected_revision": 1,
    }
    args = {"tool_name": rename["tool_name"], "arguments": edit, key: "subproc-progressive-rename"}
    first, _ = call("webbit_call_op", args)
    retried, _ = call("webbit_call_op", args)
    assert first == retried, (first, retried)
    assert (first["id"], first["title"], first["revision"]) == (edit["id"], edit["title"], 2), first
    issues, _ = call("webbit_call_op", {"tool_name": "issues_list", "arguments": {}})
    persisted = next(issue for issue in issues["items"] if issue["id"] == edit["id"])
    assert persisted == first, (persisted, first)
    print(f"STDIO progressive describe (issues): {call_bytes}/{default_bytes} UTF-8 bytes")


def verify_workbench_rename(base: str, cookie_header: str) -> None:
    cookie = {"Cookie": cookie_header}

    def get_page(path: str) -> str:
        req = urllib.request.Request(f"{base}{path}", headers=cookie)
        with urllib.request.urlopen(req, timeout=5) as resp:
            assert resp.status == 200
            assert "text/html" in resp.headers.get("Content-Type", "")
            return resp.read().decode("utf-8")

    rename_tool = 'toolname="issues_rename"'
    closed = get_page("/?status=closed")
    assert "Closed ticket" in closed
    assert rename_tool not in closed

    selected_path = "/?status=closed&selected=ISS-2"
    selected = get_page(selected_path)
    assert selected.count(rename_tool) == 1
    action = extract_rename_action(selected, "ISS-2")
    assert action.startswith("/ui/issues/ISS-2/rename?revision=1&key=")
    assert action.endswith("&status=closed")
    nonce = urllib.parse.parse_qs(urllib.parse.urlparse(action).query)["key"][0]
    csrf = extract_form_csrf(selected, escape(action))

    title = "Renamed closed ticket"
    same_origin = {**cookie, "Origin": base, "Sec-Fetch-Site": "same-origin"}
    req_rename = urllib.request.Request(
        f"{base}{action}",
        data=urllib.parse.urlencode({"_csrf": csrf, "title": title}).encode("utf-8"),
        headers={**same_origin, "Content-Type": "application/x-www-form-urlencoded"},
        method="POST",
    )
    # Resubmit the original action so every retry of THIS form replays its own key.
    for attempt in range(1, 4):
        try:
            with NO_REDIRECT_OPENER.open(req_rename, timeout=5) as resp:
                raise AssertionError(f"rename attempt {attempt}: expected HTTP 303, got {resp.status}")
        except urllib.error.HTTPError as err:
            with err:
                assert err.code == 303, f"rename attempt {attempt}: expected HTTP 303, got {err.code}"
                assert err.headers.get("Location") == selected_path

    refreshed = get_page(selected_path)
    next_action = extract_rename_action(refreshed, "ISS-2")
    assert next_action.startswith("/ui/issues/ISS-2/rename?revision=2&key=")
    assert next_action.endswith("&status=closed")
    # A reloaded form is a new submission: it never inherits the first key.
    assert next_action != action
    assert f'value="{title}"' in refreshed

    other = get_page("/?selected=ISS-1")
    other_action = extract_rename_action(other, "ISS-1")
    assert other_action.startswith("/ui/issues/ISS-1/rename?revision=1&key=")
    assert 'value="Initial issue"' in other

    req_patch = urllib.request.Request(
        f"{base}/issues/ISS-2",
        # The form action's revision is part of the SSR input digest.
        data=json.dumps({"title": title, "expected_revision": 1}).encode("utf-8"),
        headers={
            **same_origin,
            "Content-Type": "application/json",
            "X-CSRF-Token": csrf,
            "Idempotency-Key": f"issues-rename-{nonce}",
        },
        method="PATCH",
    )
    with urllib.request.urlopen(req_patch, timeout=5) as resp:
        assert resp.status == 200
        replay = json.load(resp)
        assert (replay["id"], replay["title"], replay["revision"]) == ("ISS-2", title, 2)


def verify_http(bin_path: str, web_js_path: str) -> None:
    cmd = [bin_path, "--http", "--addr", "127.0.0.1:0", "--web-asset", web_js_path]
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert proc.stderr is not None
    try:
        banner = proc.stderr.readline()
        match = re.search(r"listening on (http://[^\s]+)", banner)
        assert match, f"missing listen banner on stderr, got: {banner!r}"
        base = match.group(1)

        # 1. Discovery privacy & non-pollution by SSR workbench routes
        with urllib.request.urlopen(f"{base}/llms.txt", timeout=5) as resp:
            llms = resp.read().decode("utf-8")
            assert resp.status == 200 and "POST /mcp" in llms and "issues_create" not in llms

        with urllib.request.urlopen(f"{base}/openapi.json", timeout=5) as resp:
            oa_raw = resp.read().decode("utf-8")
            oa = json.loads(oa_raw)
            assert resp.status == 200 and oa["openapi"].startswith("3.1")
            assert "/ui/issues" not in oa_raw and "/assets/web.js" not in oa_raw

        # 2. Anonymous GET / serves ONLY public shell (zero private issue titles leaked!)
        with urllib.request.urlopen(f"{base}/", timeout=5) as resp:
            assert resp.status == 200
            assert "text/html" in resp.headers.get("Content-Type", "")
            anon_html = resp.read().decode("utf-8")
            assert "Initial issue" not in anon_html
            assert "Closed ticket" not in anon_html
            assert '<script type="module" src="/assets/web.js"></script>' in anon_html
            login_csrf = extract_form_csrf(anon_html, "/ui/demo-login")

        # 3. Demo sign-in using REAL loopback Origin (`base`) -> 303 + HttpOnly session cookie
        req_login = urllib.request.Request(
            f"{base}/ui/demo-login",
            data=urllib.parse.urlencode([("_csrf", login_csrf)]).encode("utf-8"),
            headers={
                "Content-Type": "application/x-www-form-urlencoded",
                "Origin": base,
                "Sec-Fetch-Site": "same-origin",
            },
            method="POST",
        )
        try:
            NO_REDIRECT_OPENER.open(req_login, timeout=5)
            raise AssertionError("expected 303 See Other from /ui/demo-login")
        except urllib.error.HTTPError as err:
            assert err.code == 303
            assert err.headers.get("Location") == "/"
            set_cookie = err.headers.get("Set-Cookie", "")
            assert "sid=editor-cookie" in set_cookie and "HttpOnly" in set_cookie
            session_pair = set_cookie.split(";", 1)[0].strip()

        # Combine with an unrelated cookie to verify semicolon-separated Cookie parsing!
        cookie_header = f"theme=dark; {session_pair}"

        # 4. Authenticated GET / -> 200 private/no-store, WebMCP forms, zero raw cookie leaked into DOM
        req_page = urllib.request.Request(
            f"{base}/",
            headers={"Cookie": cookie_header},
            method="GET",
        )
        with urllib.request.urlopen(req_page, timeout=5) as resp:
            assert resp.status == 200
            assert "text/html" in resp.headers.get("Content-Type", "")
            assert resp.headers.get("Cache-Control") == "private, no-store"
            html = resp.read().decode("utf-8")
            assert 'toolname="issues_list"' in html and "toolautosubmit" in html
            assert 'toolname="issues_rename"' not in html
            assert 'href="/?selected=ISS-1"' in html
            assert 'type="password"' in html
            assert "editor-cookie" not in html, "raw session cookie must never appear in HTML"
            create_csrf = extract_form_csrf(html, "/ui/issues/create")

        # 5. Invalid filter query returns 422 text/html (never silent 200 fallback!)
        req_bad_filter = urllib.request.Request(
            f"{base}/?status=closed&limit=0",
            headers={"Cookie": cookie_header},
            method="GET",
        )
        try:
            NO_REDIRECT_OPENER.open(req_bad_filter, timeout=5)
            raise AssertionError("expected 422 HTML for invalid filter limit=0")
        except urllib.error.HTTPError as err:
            assert err.code == 422
            assert "text/html" in err.headers.get("Content-Type", "")
            bad_filter_html = err.read().decode("utf-8")
            assert 'aria-invalid="true"' in bad_filter_html

        # 6. GET /assets/web.js returns compiled JS bundle with nosniff
        with urllib.request.urlopen(f"{base}/assets/web.js", timeout=5) as resp:
            assert resp.status == 200
            assert "text/javascript" in resp.headers.get("Content-Type", "")
            assert resp.headers.get("X-Content-Type-Options") == "nosniff"
            js_body = resp.read()
            assert len(js_body) > 100

        # 7. Zero-JS POST /ui/issues/create with EXTRACTED _csrf + REAL loopback Origin:
        #    422 HTML inline error + password no-echo
        bad_form = urllib.parse.urlencode(
            [
                ("_csrf", create_csrf),
                ("title", "x"),
                ("audit_token", "top-secret-audit-pw"),
            ]
        ).encode("utf-8")
        req_bad_form = urllib.request.Request(
            f"{base}/ui/issues/create",
            data=bad_form,
            headers={
                "Content-Type": "application/x-www-form-urlencoded",
                "Cookie": cookie_header,
                "Origin": base,
                "Sec-Fetch-Site": "same-origin",
            },
            method="POST",
        )
        try:
            NO_REDIRECT_OPENER.open(req_bad_form, timeout=5)
            raise AssertionError("expected 422 HTML re-render for short title")
        except urllib.error.HTTPError as err:
            assert err.code == 422
            assert "text/html" in err.headers.get("Content-Type", "")
            err_html = err.read().decode("utf-8")
            assert 'aria-invalid="true"' in err_html
            assert "top-secret-audit-pw" not in err_html

        # 8. Zero-JS POST /ui/issues/create with EXTRACTED _csrf + REAL loopback Origin:
        #    303 See Other PRG + GET / reflects new issue
        ok_form = urllib.parse.urlencode(
            [
                ("_csrf", create_csrf),
                ("title", "Zero-JS Workbench Issue"),
                ("tags", "ssr"),
            ]
        ).encode("utf-8")
        req_ok_form = urllib.request.Request(
            f"{base}/ui/issues/create",
            data=ok_form,
            headers={
                "Content-Type": "application/x-www-form-urlencoded",
                "Cookie": cookie_header,
                "Origin": base,
                "Sec-Fetch-Site": "same-origin",
            },
            method="POST",
        )
        try:
            NO_REDIRECT_OPENER.open(req_ok_form, timeout=5)
            raise AssertionError("expected 303 See Other redirect")
        except urllib.error.HTTPError as err:
            assert err.code == 303
            assert err.headers.get("Location") == "/"

        with urllib.request.urlopen(req_page, timeout=5) as resp:
            updated_html = resp.read().decode("utf-8")
            assert "Zero-JS Workbench Issue" in updated_html

        # 9. JSON REST POST /issues + Streamable HTTP POST /mcp idempotency replay
        auth = {"Authorization": "Bearer editor-tok"}
        req_openapi = urllib.request.Request(f"{base}/openapi.json", headers=auth)
        with urllib.request.urlopen(req_openapi, timeout=5) as resp:
            assert resp.status == 200
            create_op = json.load(resp)["paths"]["/issues"]["post"]
        assert create_op["operationId"] == "issues_create", create_op
        replay = create_op["x-webbit-replay"]
        assert replay["required"] is False and replay["available"] is True, replay
        header = replay["key"]
        assert header == "Idempotency-Key", replay
        assert any(
            p["in"] == "header" and p["name"] == header and p["required"] is False
            for p in create_op["parameters"]
        ), create_op

        def mcp_result(verb: str, rpc_id: str, params: dict) -> dict:
            req = urllib.request.Request(
                f"{base}/mcp",
                data=json.dumps(
                    {"jsonrpc": "2.0", "id": rpc_id, "method": verb, "params": params}
                ).encode("utf-8"),
                headers={
                    **auth,
                    "Content-Type": "application/json",
                    "MCP-Protocol-Version": "2025-11-25",
                },
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=5) as resp:
                assert resp.status == 200
                return json.load(resp)["result"]

        replay_key = "subproc-http-ci-1"
        tools = mcp_result("tools/list", "http-tools", {})["tools"]
        arguments = {"title": "CI HTTP issue", "tags": ["http"]}
        req_create = urllib.request.Request(
            f"{base}/issues",
            data=json.dumps(arguments).encode("utf-8"),
            headers={
                **auth,
                "Content-Type": "application/json",
                header: replay_key,
            },
            method="POST",
        )
        with urllib.request.urlopen(req_create, timeout=5) as resp:
            assert resp.status == 201
            created_http = json.loads(resp.read().decode("utf-8"))
            assert created_http["id"] == "ISS-4"

        mcp_res = mcp_result(
            "tools/call",
            "http-replay",
            {
                "name": "issues_create",
                "arguments": arguments,
                **create_mcp_replay_params(tools, replay_key),
            },
        )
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

        verify_workbench_rename(base, cookie_header)

        print(
            f"HTTP subprocess OK: {base}, ssr_workbench=ok, web_js=True, "
            f"replayed={created_http['id']}, sse={exp_id}"
        )
    finally:
        proc.terminate()
        proc.wait(timeout=5)


def verify_http_ipv6_noncanonical(bin_path: str) -> None:
    cmd = [bin_path, "--http", "--addr", "[0:0:0:0:0:0:0:1]:0"]
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert proc.stderr is not None
    try:
        banner = proc.stderr.readline()
        match = re.search(r"listening on (http://\[::1\]:\d+)", banner)
        assert match, f"expected canonical IPv6 banner for [0:0:0:0:0:0:0:1]:0, got: {banner!r}"
        base = match.group(1)

        with urllib.request.urlopen(f"{base}/", timeout=5) as resp:
            assert resp.status == 200
            anon_html = resp.read().decode("utf-8")
            login_csrf = extract_form_csrf(anon_html, "/ui/demo-login")

        req_login = urllib.request.Request(
            f"{base}/ui/demo-login",
            data=urllib.parse.urlencode([("_csrf", login_csrf)]).encode("utf-8"),
            headers={
                "Content-Type": "application/x-www-form-urlencoded",
                "Origin": base,
                "Sec-Fetch-Site": "same-origin",
            },
            method="POST",
        )
        try:
            NO_REDIRECT_OPENER.open(req_login, timeout=5)
            raise AssertionError("expected 303 See Other from IPv6 /ui/demo-login")
        except urllib.error.HTTPError as err:
            assert err.code == 303, f"expected 303 for canonical IPv6 Origin {base}, got {err.code}"
            assert "sid=editor-cookie" in err.headers.get("Set-Cookie", "")
        print(f"HTTP IPv6 canonical subprocess OK: {base}")
    finally:
        proc.terminate()
        proc.wait(timeout=5)


def main() -> None:
    bin_path = sys.argv[1] if len(sys.argv) > 1 else str(DEFAULT_BIN)
    web_js_path = sys.argv[2] if len(sys.argv) > 2 else (str(DEFAULT_WEB_JS) if DEFAULT_WEB_JS.is_file() else None)
    if not pathlib.Path(bin_path).is_file():
        print(f"Binary not found: {bin_path} (run `moon build --target native` first)", file=sys.stderr)
        sys.exit(1)
    if web_js_path is None or not pathlib.Path(web_js_path).is_file():
        print(f"Web JS bundle not found: {DEFAULT_WEB_JS} (run `moon build --target js` first)", file=sys.stderr)
        sys.exit(1)
    verify_cli_errors(bin_path)
    verify_stdio(bin_path)
    verify_stdio(bin_path, progressive=True)
    verify_http(bin_path, web_js_path)
    verify_http_ipv6_noncanonical(bin_path)


if __name__ == "__main__":
    main()
