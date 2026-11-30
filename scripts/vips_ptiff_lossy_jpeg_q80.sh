#!/usr/bin/env bash
set -euo pipefail

TOOL="vips"
DESCRIPTION="Convert an image to a lossy pyramidal TIFF (JPEG Q80) using vips."
ALLOWED_EXTS="tiff tif ptif"

run_conversion() {
    local input="$1" output="$2"
    # Silence libvips warnings (e.g. truncated TIFF metadata) unless verbose.
    if [ "$VERBOSE" -ne 1 ]; then export VIPS_WARNING=1; fi
    # Below Q90, vips tiffsave writes colour JPEG tiles as YCbCr with 4:2:0 chroma
    # (like WebP); at Q>=90 it switches to RGB-mode JPEG (full chroma, ~3x larger).
    # tiffsave has no option for 4:4:4 YCbCr. Grayscale sources stay 1-channel.
    vips tiffsave "$input" "$output" --tile --pyramid --compression jpeg --Q 80 \
        --tile-width 256 --tile-height 256
}

# Locate the sibling helper independent of CWD (and symlink-safe).
script_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$script_dir/common.sh"
convert_main "$@"
