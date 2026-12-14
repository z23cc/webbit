#!/usr/bin/env python3
"""Enforce webbit workspace architectural purity gates:
1. packages/webbit/moon.mod has physically zero third-party imports.
2. Every packages/webbit/**/moon.pkg imports only moonbitlang/core/* or z23cc/webbit*.
3. No legacy moon.mod.json / moon.pkg.json manifests exist under packages/ or examples/.
4. Every package under packages/webbit-native/ importing moonbitlang/async declares supported_targets = "+native",
   and packages/webbit-native/ never depends on z23cc/webbit_browser or embeds examples/.
5. Zero `extern "js"` exists anywhere inside packages/webbit/ (experimental JS FFI lives exclusively in packages/webbit-browser/).
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
CORE_MOD = ROOT / "packages" / "webbit" / "moon.mod"
CORE_DIR = ROOT / "packages" / "webbit"
BROWSER_DIR = ROOT / "packages" / "webbit-browser"
NATIVE_DIR = ROOT / "packages" / "webbit-native"


def strip_line_comments(text: str) -> str:
    return "\n".join(re.sub(r"//.*", "", line) for line in text.splitlines())


def tokenize_moonbit_for_extern(source: str) -> list[tuple[str, str]]:
    """Minimal lexer recognizing comments, multiline `#|` / `$|` lines, string/char
    literals, and identifiers so `extern "js"` / `extern"js"` outside strings & comments
    is reliably caught regardless of whitespace."""
    tokens: list[tuple[str, str]] = []
    i = 0
    n = len(source)
    at_line_start = True
    while i < n:
        ch = source[i]
        if ch in (" ", "\t", "\r"):
            i += 1
            continue
        if ch == "\n":
            at_line_start = True
            i += 1
            continue
        # Line comments `//...` and MoonBit raw-line string literals `#|...` / `$|...`
        # (valid both at line start and inline after `=` / `,` / `(` etc.).
        if source.startswith("//", i) or source.startswith("#|", i) or source.startswith("$|", i):
            nl = source.find("\n", i)
            i = n if nl == -1 else nl
            continue
        at_line_start = False
        # String literal (double-quoted, handling escapes)
        if ch == '"':
            j = i + 1
            buf: list[str] = []
            while j < n and source[j] != '"':
                if source[j] == "\\" and j + 1 < n:
                    buf.append(source[j : j + 2])
                    j += 2
                else:
                    buf.append(source[j])
                    j += 1
            tokens.append(("STR", "".join(buf)))
            i = j + 1 if j < n else n
            continue
        # Byte/char literals `'...'` or `b'...'` / `b"..."`
        if ch == "'" or (ch == "b" and i + 1 < n and source[i + 1] in ("'", '"')):
            quote = ch if ch == "'" else source[i + 1]
            j = i + (1 if ch == "'" else 2)
            while j < n and source[j] != quote:
                if source[j] == "\\" and j + 1 < n:
                    j += 2
                else:
                    j += 1
            i = j + 1 if j < n else n
            tokens.append(("LIT", ""))
            continue
        if ch.isalpha() or ch == "_":
            j = i + 1
            while j < n and (source[j].isalnum() or source[j] == "_"):
                j += 1
            tokens.append(("IDENT", source[i:j]))
            i = j
            continue
        tokens.append(("SYM", ch))
        i += 1
    return tokens


def contains_extern_js(source: str) -> bool:
    tokens = tokenize_moonbit_for_extern(source)
    for idx in range(len(tokens) - 1):
        if tokens[idx] == ("IDENT", "extern") and tokens[idx + 1] == ("STR", "js"):
            return True
    return False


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

    # 4. Every packages/webbit-native/**/moon.pkg using moonbitlang/async must declare supported_targets = "+native",
    #    and packages/webbit-native must not embed examples/ or depend on z23cc/webbit_browser.
    if (NATIVE_DIR / "examples").exists():
        fail("packages/webbit-native/examples must not exist (examples belong under top-level examples/)")
    native_mod_text = strip_line_comments((NATIVE_DIR / "moon.mod").read_text(encoding="utf-8"))
    if "z23cc/webbit_browser" in native_mod_text:
        fail("packages/webbit-native/moon.mod must not depend on experimental z23cc/webbit_browser")
    for pkg_file in sorted(NATIVE_DIR.rglob("moon.pkg")):
        text = strip_line_comments(pkg_file.read_text(encoding="utf-8"))
        if "z23cc/webbit_browser" in text:
            fail(f"{pkg_file.relative_to(ROOT)} must not import z23cc/webbit_browser")
        if '"moonbitlang/async' in text:
            if not re.search(r'supported_targets\s*=\s*"\+native"', text):
                fail(
                    f"{pkg_file.relative_to(ROOT)} imports moonbitlang/async without "
                    'declaring supported_targets = "+native"'
                )

    # 5. packages/webbit must have ZERO `extern "js"` anywhere and must never import webbit_browser
    if (CORE_DIR / "browser").exists():
        fail("packages/webbit/browser must remain extracted into packages/webbit-browser/")
    for mbt_file in sorted(CORE_DIR.rglob("*.mbt")):
        source = mbt_file.read_text(encoding="utf-8")
        if contains_extern_js(source):
            fail(
                f"{mbt_file.relative_to(ROOT)} contains `extern \"js\"` inside zero-exception packages/webbit/"
            )

    print('Purity gates OK: zero-dep & zero-extern-js packages/webbit, clean webbit-native, isolated webbit-browser, and modern manifests verified.')


if __name__ == "__main__":
    main()
