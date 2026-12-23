#!/bin/bash
# Run from the repository root with the Simulator slice of ios_system.
set -euo pipefail
sid=${SIMULATOR_UDID:?select a booted simulator}
framework=${1:?pass the directory containing ios_system.framework}
dir=$(mktemp -d)
trap 'rm -r "$dir"' EXIT
mkdir -p "$dir/Frameworks"
for name in Source Target dash; do
  mkdir -p "$dir/Frameworks/$name.framework"
  xcrun --sdk iphonesimulator clang -target arm64-apple-ios16.0-simulator -Wall -Wextra -Werror -dynamiclib tests/exec-image.c -install_name "@rpath/$name.framework/$name" -o "$dir/Frameworks/$name.framework/$name"
done
plutil -create xml1 "$dir/commandDictionary.plist"
plutil -insert dash -json '["@rpath/dash.framework/dash","image_entry","","none"]' "$dir/commandDictionary.plist"
plutil -insert image-source -json '["@rpath/Source.framework/Source","image_entry","","none"]' "$dir/commandDictionary.plist"
plutil -insert image-hold -json '["@rpath/Source.framework/Source","image_entry","","none"]' "$dir/commandDictionary.plist"
plutil -insert image-target -json '["Target.framework/Target","image_entry","","none"]' "$dir/commandDictionary.plist"
xcrun --sdk iphonesimulator clang -target arm64-apple-ios16.0-simulator -Wall -Wextra -Werror -fobjc-arc -Wl,-export_dynamic -I . -I ios_system -F "$framework" -framework ios_system -framework Foundation -Wl,-rpath,"$framework" -Wl,-rpath,@executable_path/Frameworks tests/registered-worker-exec.m -o "$dir/probe"
xcrun simctl spawn "$sid" "$dir/probe"
for mode in command main framework shared sibling overlap dash dash-native dash-handoff dash-staged; do
  xcrun simctl spawn "$sid" "$dir/probe" "$mode"
  echo "$mode passed"
done
xcrun --sdk iphonesimulator clang -target arm64-apple-ios16.0-simulator -Wall -Wextra -Werror -dynamiclib tests/exec-contention-hook.c -o "$dir/contention.dylib"
# Load the interposer as a dependency so the catalog still sees the main executable first.
xcrun --sdk iphonesimulator clang -target arm64-apple-ios16.0-simulator -Wall -Wextra -Werror -fobjc-arc -Wl,-export_dynamic -I . -I ios_system -F "$framework" -framework ios_system -framework Foundation -Wl,-rpath,"$framework" -Wl,-rpath,@executable_path/Frameworks tests/registered-worker-exec.m -Wl,-needed_library,"$dir/contention.dylib" -o "$dir/contended"
for mode in dash-late dash-busy; do
  xcrun simctl spawn "$sid" "$dir/contended" "$mode"
  echo "$mode passed"
done
