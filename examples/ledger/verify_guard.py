#!/usr/bin/env python3
"""Exercise the STDIO ledger under macOS Guard Malloc."""

import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

from verify import TIMEOUT, VERSION, read_line, rpc, tool


def verify_guard(binary):
    env = dict(os.environ, DYLD_INSERT_LIBRARIES="/usr/lib/libgmalloc.dylib", MallocProtectBefore="1")
    with TemporaryDirectory(prefix="ledger-guard-") as temp, subprocess.Popen(
        [binary, "--stdio", Path(temp) / "ledger.db"], env=env,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    ) as process:
        try:
            banner = read_line(process.stderr, "Guard Malloc startup")
            assert banner.startswith(b"GuardMalloc["), banner
            assert process.stdin is not None
            os.set_blocking(process.stdin.fileno(), False)
            init = rpc(process, "initialize", {
                "protocolVersion": VERSION, "capabilities": {},
                "clientInfo": {"name": "ledger-guard", "version": "1"},
            })
            assert init["protocolVersion"] == VERSION, init
            rpc(process, "notifications/initialized")
            assert tool(process, "stock_get") == 5
            assert tool(process, "stock_take", qty=2, key="guard") == 3
            assert tool(process, "stock_take", qty=2, key="guard") == 3
            assert tool(process, "stock_get") == 3
            process.stdin.close()
            assert process.wait(timeout=TIMEOUT) == 0, process.returncode
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=TIMEOUT)


if __name__ == "__main__":
    if len(sys.argv) != 2 or not __debug__:
        sys.exit(f"usage: python3 {sys.argv[0]} BINARY")
    verify_guard(Path(sys.argv[1]).resolve())
    print("Ledger Guard Malloc verification passed")
