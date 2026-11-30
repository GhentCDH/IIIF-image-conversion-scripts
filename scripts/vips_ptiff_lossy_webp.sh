#!/usr/bin/env bash
set -euo pipefail

TOOL="vips"
DESCRIPTION="Convert an image to a lossy pyramidal TIFF (WEBP Q85) using vips."
ALLOWED_EXTS="tiff tif ptif"

run_conversion() {
    local input="$1" output="$2"
    # Silence libvips warnings (e.g. truncated TIFF metadata) unless verbose.
    if [ "$VERBOSE" -ne 1 ]; then export VIPS_WARNING=1; fi
    # libtiff's WebP codec only accepts 8-bit RGB/RGBA ("WEBP driver doesn't
    # support 1 bands"), so grayscale, grey+alpha, 16-bit and CMYK inputs would
    # fail (or, for CMYK, be written with wrong colours). Convert to 8-bit sRGB
    # and save in one vips call; for inputs that already are sRGB this is a no-op.
    vips colourspace "$input" \
        "$output[tile,pyramid,compression=webp,Q=90,tile-width=256,tile-height=256]" srgb
}

# Locate the sibling helper independent of CWD (and symlink-safe).
script_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$script_dir/common.sh"
convert_main "$@"
