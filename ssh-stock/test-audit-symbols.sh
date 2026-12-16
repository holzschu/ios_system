#!/bin/bash
set -euo pipefail

recipe=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/verified-frameworks"
printf 'int fixture(void) { return 0; }\n' > "$work/fixture.c"
sdk=iphonesimulator
arch=arm64
binary="$work/SSHStock"
xcrun --sdk "$sdk" clang -target arm64-apple-ios14.0-simulator -dynamiclib \
    -Wl,-headerpad_max_install_names -install_name @rpath/SSHStock.framework/SSHStock \
    "$work/fixture.c" -o "$binary"
audit() { bash "$recipe/audit-symbols.sh" "$sdk" "$arch" "$1" "$work/verified-frameworks"; }
reject() {
    local output
    if output=$(audit "$1" 2>&1); then
        printf 'Unexpected audit success: %s\n' "$1" >&2
        exit 1
    fi
    printf '%s\n' "$output"
    [[ "$output" == *"$2"* ]]
}
audit "$binary"
cp "$binary" "$work/renamed.dylib"
audit "$work/renamed.dylib"
cp "$binary" "$work/unexpected-dependency.dylib"
xcrun install_name_tool -change /usr/lib/libSystem.B.dylib @rpath/Unverified.dylib "$work/unexpected-dependency.dylib"
reject "$work/unexpected-dependency.dylib" 'unexpected dependency: @rpath/Unverified.dylib'
cp "$binary" "$work/unexpected-id.dylib"
xcrun install_name_tool -id @rpath/Unverified.dylib "$work/unexpected-id.dylib"
reject "$work/unexpected-id.dylib" 'unexpected Stock install name: @rpath/Unverified.dylib'
