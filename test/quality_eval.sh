#!/usr/bin/env bash
#
# quality_eval.sh — rate/quality sweep for choosing compression settings.
#
# Encodes the SAME source content with several codec settings and reports, for each:
# file size, bits-per-pixel, and quality (SSIM + PSNR) measured against the source.
# Use it to compare formats *at matched quality* instead of guessing at Q/rate values.
#
# By default it works on a centre CROP (fast, representative). Use --full for the whole
# image (slow; real file sizes). Quality is measured on luminance.
#
# Usage:
#   ./quality_eval.sh [options] <source-image>
#
# Options:
#   --crop "X Y W H"   Evaluate this crop (default: centre 1024x1024).
#   --full             Evaluate the whole image instead of a crop.
#   --webp "75 85 90"  WebP quality values (default: 75 80 85 90 95).
#   --jp2  "1.0 2.5 3"  JP2 (Kakadu) rates in bpp (default: 0.75 1.0 1.5 2.0 2.5 3.0).
#   --grok "9.6 6 4"   JP2 (Grok) compression ratios (default: 9.6 6 4 3). Uses the
#                      reversible 5-3 path: Grok's irreversible (-I) 9-7 lossy path is
#                      broken on 20.3.6 (hard ~36 dB ceiling), so it is NOT used here.
#   --jpeg "90"        JPEG qualities, 4:4:4 (default: 85 90).
#   -o, --output FILE  Also write results as CSV.
#   -h, --help         Show this help.
#
# Requires: vips, python3+numpy (ssim.py, shipped alongside). JP2 needs kdu_compress +
# grk_decompress. Quality is luma SSIM via an 8x8 window (see ssim.py).

set -euo pipefail
export VIPS_WARNING=1   # silence libvips' benign TIFF-tag warnings

script_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
SSIM="$script_dir/ssim.py"

CROP=""; FULL=0; OUTPUT=""
WEBP_Q="75 80 85 90 95"
JP2_R="0.75 1.0 1.5 2.0 2.5 3.0"
JPEG_Q="85 90"
GROK_R="9.6 6 4 3"   # Grok compression ratios (reversible path; see note below)

usage() { grep '^#' "$0" | grep -v '!/usr/bin/env' | sed 's/^# \{0,1\}//'; }

while [ "$#" -gt 0 ]; do
    case "$1" in
        --crop)   CROP="${2:?}"; shift 2;;
        --full)   FULL=1; shift;;
        --webp)   WEBP_Q="${2:?}"; shift 2;;
        --jp2)    JP2_R="${2:?}"; shift 2;;
        --grok)   GROK_R="${2:?}"; shift 2;;
        --jpeg)   JPEG_Q="${2:?}"; shift 2;;
        -o|--output) OUTPUT="${2:?}"; shift 2;;
        -h|--help) usage; exit 0;;
        -*) echo "Error: unknown option '$1'" >&2; usage >&2; exit 1;;
        *) SRC="${1}"; shift;;
    esac
done

: "${SRC:?Error: source image required}"
[ -f "$SRC" ] || { echo "Error: source not found: $SRC" >&2; exit 1; }
command -v vips >/dev/null || { echo "Error: vips required." >&2; exit 1; }
[ -f "$SSIM" ] || { echo "Error: ssim.py not found next to this script." >&2; exit 1; }

d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT

# Build the uncompressed reference (crop or full) that everything is encoded from and
# compared against.
if [ "$FULL" -eq 1 ]; then
    vips copy "$SRC" "$d/ref.tif[compression=none]"
else
    if [ -z "$CROP" ]; then
        sw="$(vipsheader -f width "$SRC")"; sh="$(vipsheader -f height "$SRC")"
        cw=1024; ch=1024
        [ "$cw" -gt "$sw" ] && cw="$sw"; [ "$ch" -gt "$sh" ] && ch="$sh"
        CROP="$(( (sw-cw)/2 )) $(( (sh-ch)/2 )) $cw $ch"
    fi
    # shellcheck disable=SC2086
    set -- $CROP
    vips crop "$SRC" "$d/ref.tif[compression=none]" "$1" "$2" "$3" "$4"
fi
vips colourspace "$d/ref.tif" "$d/ref.pgm" b-w
W="$(vipsheader -f width "$d/ref.tif")"; H="$(vipsheader -f height "$d/ref.tif")"
PX="$(( W * H ))"

echo "# Source : $SRC"
echo "# Sample : ${W}x${H} ($([ "$FULL" -eq 1 ] && echo 'full image' || echo "crop $CROP"))"
printf '%-16s %10s %8s %8s %8s\n' "SETTING" "BYTES" "BPP" "SSIM" "PSNR"
if [ -n "$OUTPUT" ]; then echo "setting,bytes,bpp,ssim,psnr" > "$OUTPUT"; fi

emit() { # label bytes ssim psnr
    local bpp; bpp="$(awk "BEGIN{printf \"%.3f\", $2*8/$PX}")"
    printf '%-16s %10s %8s %8s %8s\n' "$1" "$2" "$bpp" "$3" "$4"
    if [ -n "$OUTPUT" ]; then echo "$1,$2,$bpp,$3,$4" >> "$OUTPUT"; fi
    return 0
}

measure() { python3 "$SSIM" "$d/ref.pgm" "$1"; }   # -> "ssim psnr"

for q in $WEBP_Q; do
    vips webpsave "$d/ref.tif" "$d/o.webp" --Q "$q" 2>/dev/null
    vips colourspace "$d/o.webp" "$d/o.pgm" b-w 2>/dev/null
    read -r s p < <(measure "$d/o.pgm"); emit "webp Q$q" "$(stat -c%s "$d/o.webp")" "$s" "$p"
done

for q in $JPEG_Q; do
    vips jpegsave "$d/ref.tif" "$d/o.jpg" --Q "$q" --subsample-mode off 2>/dev/null
    vips colourspace "$d/o.jpg" "$d/o.pgm" b-w 2>/dev/null
    read -r s p < <(measure "$d/o.pgm"); emit "jpeg Q$q(444)" "$(stat -c%s "$d/o.jpg")" "$s" "$p"
done

if command -v kdu_compress >/dev/null && command -v grk_decompress >/dev/null; then
    for r in $JP2_R; do
        kdu_compress -i "$d/ref.tif" -o "$d/o.jp2" -rate "$r" -quiet 2>/dev/null
        grk_decompress -i "$d/o.jp2" -o "$d/o_dec.tif" >/dev/null 2>&1
        vips colourspace "$d/o_dec.tif" "$d/o.pgm" b-w 2>/dev/null
        read -r s p < <(measure "$d/o.pgm"); emit "jp2 rate$r" "$(stat -c%s "$d/o.jp2")" "$s" "$p"
    done
else
    echo "# (skipping JP2/Kakadu: kdu_compress/grk_decompress not both present)"
fi

if command -v grk_compress >/dev/null && command -v grk_decompress >/dev/null; then
    # Reversible path only: Grok's -I (irreversible 9-7) lossy path is broken on 20.3.6
    # (hard ~36 dB PSNR ceiling regardless of bitrate), so we do NOT pass -I here.
    for r in $GROK_R; do
        grk_compress -i "$d/ref.tif" -o "$d/o.jp2" -r "$r" >/dev/null 2>&1
        grk_decompress -i "$d/o.jp2" -o "$d/o_dec.tif" >/dev/null 2>&1
        vips colourspace "$d/o_dec.tif" "$d/o.pgm" b-w 2>/dev/null
        read -r s p < <(measure "$d/o.pgm"); emit "grok r$r" "$(stat -c%s "$d/o.jp2")" "$s" "$p"
    done
else
    echo "# (skipping JP2/Grok: grk_compress/grk_decompress not both present)"
fi
