#!/usr/bin/env python3
"""Run the packaged stock listener guide against local candidate archives."""

import argparse
import asyncio
from contextlib import asynccontextmanager, closing, suppress
from http.client import HTTPConnection
import json
import re
import shlex
import shutil
import tempfile
from pathlib import Path
from zipfile import ZipFile

from verify_packages import ROOT, moon


TIMEOUT = 10
RECEIPT = {"remaining": 3}


def prepare_workspace(workspace: Path) -> str:
    build = ROOT / "_build"
    for folder, module in (("webbit", "webbit"), ("webbit-native", "webbit_native")):
        archives = list((build / "candidates").glob(f"z23cc-{module}-[0-9]*.zip"))
        if len(archives) != 1:
            raise ValueError(f"Expected one {module} archive. Run scripts/verify_packages.py first.")
        with ZipFile(archives[0]) as archive:
            archive.extractall(workspace / folder)
    with ZipFile(build / "stock-example.zip") as archive:
        archive.extractall(workspace)

    readme = (workspace / "webbit-native/README.mbt.md").read_text()
    guide = readme.split("## Serve the keyed stock example\n", 1)[1].split("\n## ", 1)[0]
    for name in ("moon.work", "stock/moon.mod", "stock/cmd/moon.pkg", "stock/cmd/main.mbt"):
        blocks = re.findall(
            rf"^`{re.escape(name)}`\n\n```[^\n]*\n(.*?)^```$",
            guide,
            re.MULTILINE | re.DOTALL,
        )
        if len(blocks) != 1:
            raise ValueError(f"Expected one listener guide block for {name}")
        path = workspace / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(blocks[0])

    cache = Path(".mooncakes/moonbitlang/async")
    shutil.copytree(ROOT / cache, workspace / cache)
    return guide


def wire_example(guide: str, opening: str) -> str:
    blocks = re.findall(rf"^{re.escape(opening)}\n(.*?)^```$", guide, re.MULTILINE | re.DOTALL)
    if len(blocks) != 1:
        raise ValueError(f"Expected one listener wire example starting with {opening!r}")
    return blocks[0]


@asynccontextmanager
async def listener(executable: Path, *args: str):
    proc = await asyncio.create_subprocess_exec(
        executable,
        *args,
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
    )
    try:
        yield proc
    finally:
        if proc.returncode is None:
            with suppress(ProcessLookupError):
                proc.kill()
            await asyncio.wait_for(proc.communicate(), TIMEOUT)


async def read_line(stream: asyncio.StreamReader, description: str) -> bytes:
    try:
        line = await asyncio.wait_for(stream.readline(), TIMEOUT)
    except asyncio.TimeoutError as error:
        raise AssertionError(f"Timed out waiting for {description}") from error
    assert line.endswith(b"\n"), f"Missing complete {description}: {line!r}"
    return line


def rpc_result(response: dict, request: dict) -> dict:
    assert response.get("jsonrpc") == "2.0" and response.get("id") == request["id"], response
    assert "error" not in response and "result" in response, response
    return response["result"]


def verify_tool_receipt(response: dict, request: dict) -> None:
    result = rpc_result(response, request)
    assert not result.get("isError") and result.get("structuredContent") == RECEIPT, result


def post_example(port: int, command: str) -> tuple[dict, dict]:
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--fail-with-body", action="store_true", required=True)
    parser.add_argument("url")
    parser.add_argument("-H", dest="headers", action="append", default=[])
    parser.add_argument("-d", dest="body", required=True)
    curl, *args = shlex.split(command)
    assert curl == "curl", command
    example = parser.parse_args(args)
    assert example.url.startswith("$base/"), example.url
    path = example.url.removeprefix("$base")
    headers = dict(header.split(": ", 1) for header in example.headers)
    # Connect directly so proxy environment variables cannot affect the loopback requests.
    with closing(HTTPConnection("127.0.0.1", port, timeout=TIMEOUT)) as connection:
        connection.request("POST", path, example.body.encode("utf-8"), headers)
        response = connection.getresponse()
        body = response.read()
        assert response.status == 200, f"{path}: HTTP {response.status}, {body!r}"
    return json.loads(body), json.loads(example.body)


async def verify_http(executable: Path, guide: str) -> None:
    commands = wire_example(guide, "```sh\nbase=http://127.0.0.1:PORT")
    rest, mcp = commands.replace("\\\n", "").splitlines()
    async with listener(executable) as proc:
        assert proc.stderr is not None
        banner = await read_line(proc.stderr, "listener banner on stderr")
        match = re.fullmatch(rb"Listening on http://127\.0\.0\.1:(\d+)\n", banner)
        assert match, f"Unexpected listener banner: {banner!r}"
        port = int(match[1])
        assert 0 < port <= 65535, banner
        receipt, _ = await asyncio.to_thread(post_example, port, rest)
        assert receipt == RECEIPT, receipt
        response, request = await asyncio.to_thread(post_example, port, mcp)
        verify_tool_receipt(response, request)
    print("Stock listener HTTP OK (REST deduction and MCP HTTP replay)")


async def verify_stdio(executable: Path, guide: str) -> None:
    frames = wire_example(guide, "```jsonl").encode("utf-8").splitlines(keepends=True)
    requests = [json.loads(frame) for frame in frames]
    assert [request["method"] for request in requests] == [
        "initialize",
        "notifications/initialized",
        "tools/call",
        "tools/call",
    ], requests
    assert "id" not in requests[1], requests[1]
    async with listener(executable, "--stdio") as proc:
        assert proc.stdin is not None and proc.stdout is not None
        for frame, request in zip(frames, requests):
            proc.stdin.write(frame)
            await asyncio.wait_for(proc.stdin.drain(), TIMEOUT)
            if request["method"] == "notifications/initialized":
                continue
            description = f"STDIO response to {request['method']} id={request['id']}"
            response = json.loads(await read_line(proc.stdout, description))
            if request["method"] == "initialize":
                result = rpc_result(response, request)
                assert result.get("protocolVersion") == request["params"]["protocolVersion"], result
            else:
                verify_tool_receipt(response, request)
        proc.stdin.close()
        stdout, stderr = await asyncio.wait_for(proc.communicate(), TIMEOUT)
        assert proc.returncode == 0, f"STDIO exited {proc.returncode}, stderr={stderr!r}"
        assert not stdout, f"Unexpected trailing STDIO stdout: {stdout!r}"
        assert not stderr, f"Unexpected STDIO stderr: {stderr!r}"
    print("Stock listener STDIO OK (initialize, deduction, replay, clean EOF)")


async def verify_wire(executable: Path, guide: str) -> None:
    await verify_http(executable, guide)
    await verify_stdio(executable, guide)


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="webbit-listener-") as tmp:
        workspace = Path(tmp)
        guide = prepare_workspace(workspace)
        moon(workspace, "check", "--deny-warn", "--frozen", "--target", "native")
        moon(workspace, "build", "--frozen", "--target", "native", "stock/cmd")
        executable = workspace / "_build/native/debug/build/demo/stock/cmd/cmd.exe"
        asyncio.run(verify_wire(executable, guide))


if __name__ == "__main__":
    main()
