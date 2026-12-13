#!/bin/sh
# Build against the two archives produced by scripts/verify_packages.py.
set -eu
cd "$(dirname "$0")/../.."
root=$PWD
work=$(mktemp -d "$root/_build/ledger.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
unzip -q _build/candidates/z23cc-webbit-[0-9]*.zip -d "$work/webbit"
unzip -q _build/candidates/z23cc-webbit_native-[0-9]*.zip -d "$work/webbit-native"
mkdir "$work/ledger"
cp -R examples/ledger/moon.mod examples/ledger/ledger_api_spec examples/ledger/server examples/ledger/verify.py "$work/ledger/"

cd "$work"
echo 'members = ["./ledger", "./webbit", "./webbit-native"]' > moon.work
moon check --deny-warn --target native ledger/server
for target in js wasm-gc; do
  moon check --frozen --deny-warn --target "$target" ledger/ledger_api_spec
done
moon fmt --check ledger/server ledger/ledger_api_spec
moon build --frozen --target native ledger/server
binary=_build/native/debug/build/z23cc/ledger/server/server.exe
python3 ledger/verify.py "$binary"
if [ "$(uname -s)" = Darwin ]; then
  python3 -B "$root/examples/ledger/verify_guard.py" "$binary"
fi
mv "$binary" "$root/_build/ledger.exe"
