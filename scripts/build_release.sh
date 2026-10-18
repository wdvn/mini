#!/bin/sh
set -e

# Ensure script runs from project root directory
cd "$(dirname "$0")/.."

echo "Starting release build..."
mkdir -p releases
rm -rf releases/*

# Default to Linux x86_64 (AMD64)
# To build all targets, set ALL_TARGETS=1 or pass 'all'
if [ "$ALL_TARGETS" = "1" ] || [ "$1" = "all" ]; then
    TARGET_LIST="x86_64-linux-gnu:mini-agent-linux-x86_64 aarch64-linux-gnu:mini-agent-linux-aarch64 x86_64-macos:mini-agent-macos-x86_64 aarch64-macos:mini-agent-macos-aarch64 x86_64-windows:mini-agent-windows-x86_64"
elif [ -n "$1" ]; then
    TARGET_LIST="$1"
else
    TARGET_LIST="x86_64-linux-gnu:mini-agent-linux-x86_64"
fi

for target_info in $TARGET_LIST; do
    TARGET="${target_info%%:*}"
    OUT_NAME="${target_info##*:}"
    
    echo "Building for $TARGET ($OUT_NAME)..."
    zig build -Dtarget=$TARGET -Doptimize=ReleaseSafe
    
    # Copy and package
    case "$TARGET" in
        *windows*)
        mv zig-out/bin/mini.exe releases/${OUT_NAME}.exe
        cd releases
        if command -v zip >/dev/null 2>&1; then
            zip -q ${OUT_NAME}.zip ${OUT_NAME}.exe
        elif command -v python3 >/dev/null 2>&1; then
            python3 -m zipfile -c ${OUT_NAME}.zip ${OUT_NAME}.exe
        else
            tar -czf ${OUT_NAME}.tar.gz ${OUT_NAME}.exe
        fi
        rm -f ${OUT_NAME}.exe
        cd ..
        ;;
        *)
        mv zig-out/bin/mini releases/${OUT_NAME}
        cd releases
        chmod +x ${OUT_NAME}
        tar -czf ${OUT_NAME}.tar.gz ${OUT_NAME}
        rm -f ${OUT_NAME}
        cd ..
        ;;
    esac
    echo "Completed ${OUT_NAME}"
done

# Generate SHA256 checksums
cd releases
if command -v sha256sum >/dev/null 2>&1; then
    sha256sum *.tar.gz *.zip > SHA256SUMS.txt 2>/dev/null || true
fi
cd ..

echo "Release build ready in releases/ directory:"
ls -lh releases/
