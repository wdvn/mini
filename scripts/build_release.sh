#!/bin/sh
set -e

# Ensure script runs from project root directory
cd "$(dirname "$0")/.."

echo "Starting release build..."
mkdir -p releases

for target_info in \
    "x86_64-linux-gnu:mini-agent-linux-x86_64" \
    "aarch64-linux-gnu:mini-agent-linux-aarch64" \
    "x86_64-macos:mini-agent-macos-x86_64" \
    "aarch64-macos:mini-agent-macos-aarch64" \
    "x86_64-windows:mini-agent-windows-x86_64"; do
    TARGET="${target_info%%:*}"
    OUT_NAME="${target_info##*:}"
    
    echo "Building for $TARGET..."
    zig build -Dtarget=$TARGET -Doptimize=ReleaseSafe
    
    # Copy and package
    case "$TARGET" in
        *windows*)
        mv zig-out/bin/mini.exe releases/${OUT_NAME}.exe
        cd releases
        if command -v zip &>/dev/null; then
            zip -q ${OUT_NAME}.zip ${OUT_NAME}.exe
        elif command -v python3 &>/dev/null; then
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
if command -v sha256sum &>/dev/null; then
    sha256sum *.tar.gz *.zip > SHA256SUMS.txt 2>/dev/null || true
fi
cd ..

echo "All release builds ready in releases/ directory:"
ls -lh releases/
