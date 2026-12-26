#!/bin/bash
# Link a standalone app check to WalletKit and its C dependencies.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$1
shift
swift build --target WalletKit
obj=$(swift build --show-bin-path)

for module in CWalletTransport SeedBridge; do
    printf 'module %s { umbrella "%s/Sources/%s/include" export * }\n' "$module" "$PWD" "$module" >> "$scratch/module.modulemap"
done

objects=()
for module in SeedBridge WalletKit CWalletTransport; do
    # Swift Build emits a single object. Native SwiftPM emits one per
    # source file, preserving nested C paths such as polyseed/src.
    if [[ -f "$obj/$module.o" ]]; then
        objects+=("$obj/$module.o")
    else
        before=${#objects[@]}
        while IFS= read -r -d '' file; do
            objects+=("$file")
        done < <(find "$obj/$module.build" -type f -name '*.o' -print0)
        if [[ ${#objects[@]} == "$before" ]]; then
            echo "No SwiftPM objects found for $module in $obj" >&2
            exit 1
        fi
    fi
done
swiftc -swift-version 5 -parse-as-library -I "$obj" -I "$obj/Modules" -I "$scratch" \
    "$@" "${objects[@]}" -lcurl -lz -o "$scratch/check"
