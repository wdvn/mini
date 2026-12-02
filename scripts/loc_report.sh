#!/bin/sh
# loc_report.sh — measure the Zig LOC surface of mini-agent.
#
# Reports raw, code-only (comments/blank stripped), and per-directory counts so
# LOC-reduction work can be tracked objectively across PRs. Generated caches
# (.zig-cache, zig-pkg, zig-out) are excluded.
#
# Usage:
#   scripts/loc_report.sh            # human-readable table
#   scripts/loc_report.sh --total    # single number (for CI diffs)
set -eu
cd "$(dirname "$0")/.."

count_files() {
    find "$@" -name '*.zig' -not -path './.zig-cache/*' -not -path './zig-pkg/*' \
        -not -path './zig-out/*' 2>/dev/null
}

raw_total=0
code_total=0
for f in $(count_files src testcases) build.zig; do
    [ -f "$f" ] || continue
    raw_total=$((raw_total + $(wc -l < "$f")))
    # Strip blank lines and comment-only lines (//, //!, ///).
    code=$(grep -cvE '^[[:space:]]*(//.*)?$' "$f" || true)
    code_total=$((code_total + code))
done

if [ "${1:-}" = "--total" ]; then
    echo "$raw_total"
    exit 0
fi

printf '%-16s %8s\n' AREA RAW
for area in src testcases build.zig; do
    n=0
    for f in $(count_files "$area"); do n=$((n + $(wc -l < "$f"))); done
    printf '%-16s %8s\n' "$area" "$n"
done
echo '------------------------'
printf '%-16s %8s\n' TOTAL "$raw_total"
printf '%-16s %8s\n' CODE_ONLY "$code_total"
