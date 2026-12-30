#!/bin/bash
# Fails unless each image carries every floored package it has at or above its floor (card 1414).
#   bash scripts/stock-image-floors.sh <image>…
set -uo pipefail

# Cards 1263's and 2055's floors, which tests/Unit/Standards/AppImagePackagesAreCurrentTest holds for the app image.
FLOORS=(libxml2=2.13.9-r5 brotli-libs=1.2.1-r0 curl=8.23.0-r0 libcurl=8.23.0-r0 busybox=1.37.0-r35 zlib=1.4-r0)

if [ $# -eq 0 ]; then
    printf 'usage: stock-image-floors.sh <image>…\n' >&2
    exit 2
fi
check="$(cd -- "$(dirname -- "$0")" && pwd -P)/lib/gate/apk-floors.sh"

failed=0
for image in "$@"; do
    rc=0
    listing=$(docker run --rm --pull never --network none --entrypoint apk "$image" list -I) || rc=$?
    if [ "$rc" -ne 0 ]; then
        printf 'STOCK FLOORS FAILED: %s: apk list -I exited %s, so nothing was judged\n' "$image" "$rc"
        failed=1
        continue
    fi
    rc=0
    report=$(bash -- "$check" "${FLOORS[@]}" <<<"$listing") || rc=$?
    printf '%s\n' "$report" | sed "s|^|$image: |"
    if [ "$rc" -ne 0 ]; then
        printf 'STOCK FLOORS FAILED: %s\n' "$image"
        failed=1
    fi
done

if [ "$failed" -ne 0 ]; then
    exit 1
fi
printf 'stock image floors: %s image(s), every floored package at or above its floor\n' "$#"
