#!/bin/sh
# Print an SDKROOT fallback when the default macOS SDK normally can't build
# this app, or print nothing when the default SDK is fine.
#
# macOS 27's SwiftUICore declares SwiftUI's property wrappers (@State,
# @Animatable, @Entry) as macros implemented by libSwiftUIMacros.dylib. That
# plugin ships with a full Xcode install; stand-alone Command Line Tools don't
# include it, so builds fail with:
#
#   external macro implementation type 'SwiftUIMacros.StateMacro' could not be
#   found for macro 'State()'; plugin for module 'SwiftUIMacros' not found
#
# In that situation, fall back to the newest installed SDK that still defines
# @State as a plain property wrapper. Compiling against an older SDK keeps the
# deployment target (and the source) unchanged.
set -eu

# An explicit SDK choice always wins.
if [ -n "${SDKROOT:-}" ]; then
    exit 0
fi

dev_dir="$(xcode-select -p 2>/dev/null || true)"
if [ -z "$dev_dir" ]; then
    exit 0
fi

# Only macOS 27+ switched SwiftUI's property wrappers to macros.
sdk_version="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || echo 0)"
major_version="${sdk_version%%.*}"
if [ "$major_version" -lt 27 ]; then
    exit 0
fi

# A toolchain that ships the SwiftUI macro plugin (i.e. full Xcode) needs no
# fallback. Command Line Tools only carry ObservationMacros and SwiftMacros.
for plugins_dir in \
    "$dev_dir/usr/lib/swift/host/plugins" \
    "$dev_dir/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins"; do
    if [ -f "$plugins_dir/libSwiftUIMacros.dylib" ]; then
        exit 0
    fi
done

# Newest SDK first, skipping symlinks so each version is considered once.
for sdk in $(find "$dev_dir/SDKs" -maxdepth 1 -name 'MacOSX*.sdk' ! -type l 2>/dev/null | sort -rV); do
    interface_dir="$sdk/System/Library/Frameworks/SwiftUICore.framework/Versions/A/Modules/SwiftUICore.swiftmodule"
    if [ ! -d "$interface_dir" ]; then
        continue
    fi
    # A binary-only SDK has no .swiftinterface to inspect.
    if ! ls "$interface_dir"/*.swiftinterface >/dev/null 2>&1; then
        continue
    fi
    if ! grep -q 'public macro State' "$interface_dir"/*.swiftinterface 2>/dev/null; then
        printf '%s\n' "$sdk"
        exit 0
    fi
done
