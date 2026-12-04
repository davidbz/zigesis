#!/bin/bash
# Fails if any tracked file is a Genesis ROM image, by content rather than by
# extension (.md is both a ROM and a markdown extension): "SEGA" at $100 in a
# plain image, or the AA BB copier magic at byte 8 of an .smd dump.
set -euo pipefail
found=0
while IFS= read -r -d '' f; do
    [ -f "$f" ] || continue
    [ "$(wc -c <"$f")" -ge 512 ] || continue
    if [ "$(dd if="$f" bs=1 skip=256 count=4 2>/dev/null | tr -d '\0')" = "SEGA" ] ||
        [ "$(dd if="$f" bs=1 skip=8 count=2 2>/dev/null | od -An -tx1 | tr -d ' ')" = "aabb" ]; then
        echo "ROM image tracked: $f" >&2
        found=1
    fi
done < <(git ls-files -z)
exit "$found"
