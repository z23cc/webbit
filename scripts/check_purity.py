#!/usr/bin/env python3
"""Enforce webbit workspace architectural purity gates:
1. packages/webbit/moon.mod has physically zero third-party imports.
2. Every packages/webbit/**/moon.pkg imports only moonbitlang/core/* or z23cc/webbit*.
3. No legacy moon.mod.json / moon.pkg.json manifests exist under packages/.
4. Every package under packages/webbit-native/ importing moonbitlang/async declares supported_targets = "+native".
5. packages/webbit/facade.mbt and packages/webbit/moon.pkg never import z23cc/webbit/browser.
6. Under packages/webbit/, `extern "js"` is permitted ONLY inside packages/webbit/browser/.
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
CORE_MOD = ROOT / "packages" / "webbit" / "moon.mod"
CORE_DIR = ROOT / "packages" / "webbit"
BROWSER_DIR = CORE_DIR / "browser"
NATIVE_DIR = ROOT / "packages" / "webbit-native"


def strip_line_comments(text: str) -> str:
    return "\n".join(re.sub(r"//.*", "", line) for line in text.splitlines())


def fail(msg: str) -> None:
    print(f"PURITY CHECK FAILED: {msg}", file=sys.stderr)
    sys.exit(1)


def main() -> None:
    # 1. No legacy JSON manifests
    for legacy_name in ("moon.mod.json", "moon.pkg.json"):
        found = list((ROOT / "packages").rglob(legacy_name))
        if found:
            fail(f"legacy manifest(s) found: {[str(p.relative_to(ROOT)) for p in found]}")

    # 2. packages/webbit/moon.mod must have NO import block
    if not CORE_MOD.is_file():
        fail(f"missing {CORE_MOD.relative_to(ROOT)}")
    core_mod_text = strip_line_comments(CORE_MOD.read_text(encoding="utf-8"))
    if re.search(r"\bimport\s*\{", core_mod_text):
        fail("packages/webbit/moon.mod must not declare any external import block")

    # 3. Every packages/webbit/**/moon.pkg may only import moonbitlang/core/* or z23cc/webbit*
    for pkg_file in sorted(CORE_DIR.rglob("moon.pkg")):
        text = strip_line_comments(pkg_file.read_text(encoding="utf-8"))
        for block in re.finditer(r"\bimport\s*\{([^}]*)\}", text, re.DOTALL):
            for dep in re.findall(r'"([^"]+)"', block.group(1)):
                if not (dep == "z23cc/webbit" or dep.startswith("z23cc/webbit/") or dep.startswith("moonbitlang/core/")):
                    fail(
                        f"{pkg_file.relative_to(ROOT)} imports disallowed package '{dep}' "
                        "(packages/webbit must remain zero third-party dependencies)"
                    )

    # 4. Every packages/webbit-native/**/moon.pkg using moonbitlang/async must declare supported_targets = "+native"
    for pkg_file in sorted(NATIVE_DIR.rglob("moon.pkg")):
        text = strip_line_comments(pkg_file.read_text(encoding="utf-8"))
        if '"moonbitlang/async' in text:
            if not re.search(r'supported_targets\s*=\s*"\+native"', text):
                fail(
                    f"{pkg_file.relative_to(ROOT)} imports moonbitlang/async without "
                    'declaring supported_targets = "+native"'
                )

    # 5. packages/webbit root facade must never import z23cc/webbit/browser
    root_pkg_text = strip_line_comments((CORE_DIR / "moon.pkg").read_text(encoding="utf-8"))
    if "z23cc/webbit/browser" in root_pkg_text:
        fail("packages/webbit/moon.pkg must not import z23cc/webbit/browser")
    facade_text = strip_line_comments((CORE_DIR / "facade.mbt").read_text(encoding="utf-8"))
    if "@browser" in facade_text:
        fail("packages/webbit/facade.mbt must not re-export z23cc/webbit/browser")

    # 6. `extern "js"` under packages/webbit/ is permitted ONLY inside packages/webbit/browser/
    for mbt_file in sorted(CORE_DIR.rglob("*.mbt")):
        if BROWSER_DIR in mbt_file.parents:
            continue
        text = strip_line_comments(mbt_file.read_text(encoding="utf-8"))
        if re.search(r'\bextern\s+"js"', text):
            fail(
                f"{mbt_file.relative_to(ROOT)} contains `extern \"js\"` outside packages/webbit/browser/"
            )

    print("Purity gates OK: zero-dep packages/webbit, modern manifests, +native guards, and browser extern \"js\" boundary verified.")


if __name__ == "__main__":
    main()
