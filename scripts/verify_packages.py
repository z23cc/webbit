#!/usr/bin/env python3
"""Build local candidates and consume their contents from a temporary workspace."""

import hashlib
import re
import shutil
import subprocess
import tempfile
from difflib import unified_diff
from pathlib import Path
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "scripts/fixtures/consumer"
API_FIXTURE = ROOT / "scripts/fixtures/api"
# https://www.apache.org/licenses/LICENSE-2.0.txt with whitespace collapsed.
APACHE_2_SHA256 = "0ffddef9e48f8a09aed5caf2d44f7ba1c1be2d9b8e0a6f693b1635b2d5566645"


def moon(cwd: Path, *args: str) -> None:
    print("+ moon", *args, flush=True)
    subprocess.run(["moon", *args], cwd=cwd, check=True)


def module_id(path: Path) -> str:
    manifest = (path / "moon.mod").read_text()
    fields = dict(
        re.findall(r'^(name|version)\s*=\s*"([^"]+)"', manifest, re.MULTILINE)
    )
    return f"{fields['name']}@{fields['version']}"


def package(folder: str, workspace: Path) -> Path:
    source = ROOT / "packages" / folder
    target = workspace.parent / f"build-{folder}"
    moon(source, "package", "--frozen", "--target-dir", str(target))
    (archive,) = (target / "publish").glob("*.zip")
    with ZipFile(archive) as bundle:
        if folder == "webbit-native" and any(
            name.startswith("examples/") for name in bundle.namelist()
        ):
            raise ValueError(f"{archive.name}: Issues belongs in the repository only")
        for name in ("LICENSE", "README.mbt.md", "moon.mod"):
            expected = ROOT / name if name == "LICENSE" else source / name
            if bundle.read(name) != expected.read_bytes():
                raise ValueError(f"{archive.name}: unexpected {name}")
        bundle.extractall(workspace / folder)
    return archive


def verify_interfaces(workspace: Path) -> None:
    # moon info writes only the canonical target back into each source package.
    targets = ("native", "js", "wasm-gc")
    moon(workspace, "info", "--frozen", "--target", ",".join(targets))
    core = ("", "schema", "spec", "core", "http", "mcp", "html", "testkit")
    checksums = {}
    for folder, packages, backends, freeze in (
        ("webbit", core, targets, True),
        ("webbit-native", ("runtime",), ("native",), True),
        ("webbit-browser", ("",), targets, False),
    ):
        source = ROOT / "packages" / folder
        module = module_id(source).split("@")[0]
        for rel in packages:
            package = Path(module) / rel
            for target in backends:
                expected = source / rel / "pkg.generated.mbti"
                if folder == "webbit-browser" and target != "js":
                    expected = API_FIXTURE / "browser.portable.mbti"
                build = workspace / "_build" / target / "debug/check" / package
                actual = build / f"{package.name}.mbti"
                before, after = expected.read_text(), actual.read_text()
                if before != after:
                    diff = unified_diff(
                        before.splitlines(keepends=True),
                        after.splitlines(keepends=True),
                        fromfile=str(expected.relative_to(ROOT)),
                        tofile=f"{target}/{package}",
                    )
                    raise ValueError("Review the public interface change:\n" + "".join(diff))
                if freeze:
                    declarations = "\n".join(
                        line.strip()
                        for line in after.splitlines()
                        if line.strip() and not line.lstrip().startswith("//")
                    )
                    digest = hashlib.sha256(declarations.encode("utf-8")).hexdigest()
                    checksums[f"{target}/{package.as_posix()}"] = digest

    version = module_id(workspace / "webbit").split("@")[1]
    series = ".".join(version.split(".")[:2])
    baseline = API_FIXTURE / f"{series}.sha256"
    recorded = baseline.read_text().splitlines(keepends=True) if baseline.exists() else []
    current = [f"{digest}  {name}\n" for name, digest in sorted(checksums.items())]
    if recorded != current:
        diff = unified_diff(
            recorded,
            current,
            fromfile=baseline.relative_to(ROOT).as_posix(),
            tofile=f"{version} release candidate",
        )
        raise ValueError(
            f"Public API freeze for {series}.x changed or is missing. "
            "Review the public .mbti diff before updating the checksums. "
            "Breaking changes require a new minor release with migration guidance. "
            "See scripts/fixtures/api/README.md.\n" + "".join(diff)
        )


def verify_tests(workspace: Path, package: str, *names: str) -> None:
    # moon can exit successfully when a test is skipped or no JS entry is built.
    command = [
        "moon",
        "test",
        "--verbose",
        "--deny-warn",
        "--frozen",
        "--target",
        "native",
        package,
    ]
    print("+", *command, flush=True)
    result = subprocess.run(
        command, check=False, cwd=workspace, stdout=subprocess.PIPE, text=True
    )
    print(result.stdout, end="", flush=True)
    result.check_returncode()
    for name in names:
        if f'("{name}") ok' not in result.stdout:
            raise ValueError(f"Missing successful consumer test for {name}")


def verify_stock(workspace: Path, guide: str) -> Path:
    # Only copy the named snippets, exactly as a reader would, from the packed README.
    archive = workspace.parent / "stock-example.zip"
    with ZipFile(archive, "w") as bundle:
        for name in (
            "moon.work",
            "stock/moon.mod",
            "stock/stock_api_spec/moon.pkg",
            "stock/stock_api_spec/take.mbt",
            "stock/server/moon.pkg",
            "stock/server/app.mbt",
            "stock/server/take_wbtest.mbt",
        ):
            blocks = re.findall(
                rf"^`{re.escape(name)}`\n\n```[^\n]*\n(.*?)^```$",
                guide,
                re.MULTILINE | re.DOTALL,
            )
            if len(blocks) != 1:
                raise ValueError(f"Expected one README block for {name}")
            bundle.writestr(name, blocks[0])
    with ZipFile(archive) as bundle:
        bundle.extractall(workspace)
    moon(workspace, "check", "--deny-warn", "--frozen", "--target", "native")
    verify_tests(
        workspace, "stock/server", "stock replays one deduction across transports"
    )
    return archive


def verify_consumer(workspace: Path) -> None:
    for target in ("native", "js", "wasm-gc"):
        moon(workspace, "check", "--deny-warn", "--frozen", "--target", target)

    verify_tests(
        workspace,
        "consumer/native",
        "consumer catalog over loopback HTTP",
        "consumer catalog over MCP STDIO",
        "consumer custom replay store through root facade",
    )

    moon(workspace, "build", "--frozen", "--target", "js", "consumer/web")
    name = module_id(workspace / "consumer").split("@")[0]
    bundle = workspace / "_build/js/debug/build" / name / "web/web.js"
    if not bundle.is_file() or not bundle.stat().st_size:
        raise ValueError(f"Missing or empty JS executable: {bundle}")


def main() -> None:
    output = ROOT / "_build/candidates"
    (output.parent / "stock-example.zip").unlink(missing_ok=True)
    for module in ("z23cc-webbit", "z23cc-webbit_native", "z23cc-webbit_browser"):
        for old in output.glob(f"{module}-[0-9]*.zip"):
            old.unlink()
    license_text = b" ".join((ROOT / "LICENSE").read_bytes().split())
    if hashlib.sha256(license_text).hexdigest() != APACHE_2_SHA256:
        raise ValueError("LICENSE differs from the Apache-2.0 text")
    moon(ROOT, "version", "--all")
    with tempfile.TemporaryDirectory(prefix="webbit-candidates-") as tmp:
        workspace = Path(tmp) / "trial"
        workspace.mkdir()
        archives = [
            package(folder, workspace)
            for folder in ("webbit", "webbit-native", "webbit-browser")
        ]
        shutil.copytree(
            FIXTURE,
            workspace / "consumer",
            ignore=shutil.ignore_patterns("_build", ".mooncakes"),
        )
        guide = (workspace / "webbit/README.mbt.md").read_text()
        browser_guide = (workspace / "webbit-browser/README.mbt.md").read_text()
        # moon fmt can annotate the Markdown fences with "nocheck".
        spec = (FIXTURE / "catalog_api_spec/catalog.mbt").read_text()
        tests = (FIXTURE / "native/catalog_test.mbt").read_text()
        handler, marker, _ = tests.partition("///|\nasync test")
        if not marker or spec.strip() not in guide or handler.strip() not in guide:
            raise ValueError("Packaged guide differs from the tested catalog example")
        web = (FIXTURE / "web/main.mbt").read_text()
        form_call = re.search(r"@browser\.attach_declarative_form\(([^()]+)\)", web)
        if not form_call:
            raise ValueError("Missing declarative form call in JS consumer")
        args = [arg.strip() for arg in form_call[1].split(",") if arg.strip()]
        example = f"attach_declarative_form({', '.join(args)})"
        if f"`{example}`" not in browser_guide:
            raise ValueError(
                f"Packaged browser guide must show the tested call: {example}"
            )
        # Only the explicit async dependency comes from the original cache.
        cache = Path(".mooncakes/moonbitlang/async")
        shutil.copytree(ROOT / cache, workspace / cache)
        core = module_id(workspace / "webbit")
        native = module_id(workspace / "webbit-native")
        browser = module_id(workspace / "webbit-browser")
        if core.split("@")[1] != native.split("@")[1]:
            raise ValueError(f"Release versions must match: {core}, {native}")
        runtime = module_id(workspace / cache)
        stock = verify_stock(workspace, guide)
        for folder, deps in (
            ("stock", [core, runtime]),
            ("consumer", [core, native, browser, runtime]),
            ("webbit-native", [core, runtime]),
            ("webbit-browser", [core]),
        ):
            manifest = (workspace / folder / "moon.mod").read_text()
            imports = re.findall(r'^\s*"([^"]+@[^"]+)"', manifest, re.MULTILINE)
            for dep in deps:
                if dep not in imports:
                    raise ValueError(f"{folder}/moon.mod must import {dep}")
        print(f"Local workspace: {core}, {native}, {browser}, {runtime}", flush=True)
        (workspace / "moon.work").write_text(
            'members = ["./webbit", "./webbit-native", "./webbit-browser", "./consumer", "./stock"]\n'
        )
        verify_interfaces(workspace)
        verify_consumer(workspace)
        output.mkdir(parents=True, exist_ok=True)
        for archive in archives:
            print("Verified", shutil.copy2(archive, output))
        print("Verified", shutil.copy2(stock, output.parent))


if __name__ == "__main__":
    main()
