#!/usr/bin/env bash
#
# run_perf_requests.sh — replay a generated IIIF request list against the image
# server, substituting placeholders, and measure per-request timing.
#
# Requests are sent with a single curl using HTTP/2, connection reuse and stream
# multiplexing (browser-like), so timings reflect a warm session rather than a fresh
# TCP+TLS handshake per tile. --concurrency sets the max concurrent transfers.
#
# Request lines (from gen_perf_requests.py) may contain <KEY> placeholders (optional and
# user-defined — e.g. <prefix> for a storage/identifier path, <format> for the IIIF
# delivery format). Each --replace KEY=VALUE substitutes every <KEY>; any placeholder left
# unreplaced is an error. --prefix P and --format F are convenience shorthands (see below).
# A fully concrete request list needs no replacements at all.
#
# Usage:
#   ./run_perf_requests.sh --prefix tests:vips --format webp [options] [request-file]
#   ./run_perf_requests.sh --replace prefix=tests:jp2 --replace format=jpg [options] [file]
#
# Options:
#   --replace KEY=VALUE  Replace every <KEY> with VALUE (repeatable).
#   --prefix <p>         Shorthand for --replace prefix=<p> (substituted literally).
#   --format <f>         Shorthand for --replace format=<f> (IIIF delivery format).
#   --label <s>          Run label (CSV column + summary + default filename).
#                        Default: the joined key=value replacements.
#   --base <url>         IIIF base URL. Default: https://iiif.ghentcdh.ugent.be/iiif/images
#   -c, --concurrency N  Max concurrent transfers (curl --parallel-max). Default: 1.
#                        Browsers effectively use ~6; 1 gives clean sequential-but-reused.
#   -o, --output <csv>   Per-request CSV path. Default: test/perf-results-<label>-<ts>.csv
#   --limit N            Only run the first N requests (handy for smoke tests).
#   -h, --help           Show this help.
#
# Positional: request-file (default: test/performance-requests.txt)
#
# Output: a per-request CSV (label,http_code,ttfb_s,total_s,bytes,cache,url) plus a printed
# summary (count, errors, p50/p95/p99 latency, bytes, average tile size, cache-status
# breakdown, wall time, throughput). NOTE: the server caches tiles, so back-to-back reruns
# of the same target are cache-warm.

set -euo pipefail

# Resolve defaults relative to this script's real location, so it works regardless of
# the current working directory (e.g. run from the repo root or from inside test/).
SELF_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

BASE="https://iiif.ghentcdh.ugent.be/iiif/images"
CONCURRENCY=1
OUTPUT=""
LIMIT=0
LABEL=""
REQ_FILE="$SELF_DIR/performance-requests.txt"
declare -A REPL=()

usage() { grep '^#' "$0" | grep -v '!/usr/bin/env' | sed 's/^# \{0,1\}//'; }

while [ "$#" -gt 0 ]; do
    case "$1" in
        --replace)
            kv="${2:?--replace needs KEY=VALUE}"
            [[ "$kv" == *=* ]] || { echo "Error: --replace expects KEY=VALUE, got '$kv'." >&2; exit 1; }
            REPL["${kv%%=*}"]="${kv#*=}"; shift 2;;
        --prefix)          REPL[prefix]="${2:?--prefix needs a value}"; shift 2;;
        --format)          REPL[format]="${2:?--format needs a value}"; shift 2;;
        --label)           LABEL="${2:?--label needs a value}"; shift 2;;
        --base)            BASE="${2:?--base needs a value}"; shift 2;;
        -c|--concurrency)  CONCURRENCY="${2:?--concurrency needs a value}"; shift 2;;
        -o|--output)       OUTPUT="${2:?--output needs a value}"; shift 2;;
        --limit)           LIMIT="${2:?--limit needs a value}"; shift 2;;
        -h|--help)         usage; exit 0;;
        -*)                echo "Error: unknown option '$1'." >&2; usage >&2; exit 1;;
        *)                 REQ_FILE="$1"; shift;;
    esac
done

[ -f "$REQ_FILE" ] || { echo "Error: request file not found: $REQ_FILE" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "Error: curl not found." >&2; exit 1; }
CONCURRENCY=$(( CONCURRENCY < 1 ? 1 : CONCURRENCY ))

# Label defaults to the replacements, e.g. "format=vips+output=webp".
if [ -z "$LABEL" ]; then
    for k in $(printf '%s\n' "${!REPL[@]}" | sort); do LABEL+="${LABEL:++}$k=${REPL[$k]}"; done
    [ -z "$LABEL" ] && LABEL="run"
fi
# The label is CSV field 1 (unquoted), so it must not contain the delimiter.
LABEL="${LABEL//,/+}"
if [ -z "$OUTPUT" ]; then
    safe="${LABEL//[^A-Za-z0-9._=-]/-}"
    OUTPUT="$SELF_DIR/perf-results-${safe}-$(date '+%Y%m%d-%H%M%S').csv"
fi
# Ensure the output directory exists (also covers a user-supplied --output path).
mkdir -p "$(dirname "$OUTPUT")" 2>/dev/null || true

# Read requests, apply --limit, expand placeholders to final URLs (once, in the
# main shell — simpler than passing the replacement map to parallel workers).
mapfile -t lines < "$REQ_FILE"
if [ "$LIMIT" -gt 0 ] && [ "$LIMIT" -lt "${#lines[@]}" ]; then
    lines=("${lines[@]:0:$LIMIT}")
fi
urls=()
for line in "${lines[@]}"; do
    [ -n "$line" ] || continue
    for k in "${!REPL[@]}"; do line="${line//<$k>/${REPL[$k]}}"; done
    if [[ "$line" == *"<"*">"* ]]; then
        echo "Error: unreplaced placeholder in request: $line" >&2
        echo "Provide it with --replace KEY=VALUE." >&2
        exit 1
    fi
    urls+=("$BASE/$line")
done
total="${#urls[@]}"
[ "$total" -gt 0 ] || { echo "Error: no requests to run." >&2; exit 1; }

echo "# Label       : $LABEL"
echo "# Base        : $BASE"
echo "# Requests    : $total  (HTTP/2, connection reuse; up to $CONCURRENCY concurrent)"
echo "# Output CSV  : $OUTPUT"

echo "label,http_code,ttfb_s,total_s,bytes,cache,url" > "$OUTPUT"

# One curl invocation: HTTP/2 with connection reuse + stream multiplexing (browser-like),
# up to --parallel-max concurrent transfers. All URLs go in a config file (scales past
# ARG_MAX). Each transfer's -w line is one CSV row:
#   label,http_code,ttfb,total,bytes,cache,"url"
# %header{x-cache-status} is the nginx cache status (HIT/MISS/BYPASS/…, empty if absent).
cfg="$(mktemp)"
for u in "${urls[@]}"; do
    printf 'url = "%s"\noutput = "/dev/null"\n' "$u"
done > "$cfg"

wall_start="$(date +%s.%N)"
curl --http2 --parallel --parallel-max "$CONCURRENCY" -s -K "$cfg" \
     -w "$LABEL,%{http_code},%{time_starttransfer},%{time_total},%{size_download},%header{x-cache-status},\"%{url_effective}\"\n" \
     >> "$OUTPUT" || true
wall_end="$(date +%s.%N)"
rm -f "$cfg"

# Summary from the CSV (skip header). Columns: 1 label,2 code,3 ttfb,4 total,5 bytes,
# 6 cache,7.. url (url is quoted and may contain commas, but cols 1-6 are comma-free).
awk -F',' -v wall="$(awk "BEGIN{print $wall_end-$wall_start}")" '
    NR==1 { next }
    {
        n++; tot=$4+0; times[n]=tot; bytes+=$5+0; if ($2!="200") err++;
        c=$6; if (c=="") c="(no header)"; cache[c]++;
    }
    END {
        if (n==0) { print "no requests"; exit }
        for (i=1;i<=n;i++) for (j=i+1;j<=n;j++) if (times[j]<times[i]) { t=times[i]; times[i]=times[j]; times[j]=t }
        p50=times[int((n-1)*0.50)+1]; p95=times[int((n-1)*0.95)+1]; p99=times[int((n-1)*0.99)+1];
        printf "\n# Summary (%s)\n", LBL;
        printf "  requests   : %d  (errors: %d)\n", n, err+0;
        printf "  latency    : p50 %.3fs  p95 %.3fs  p99 %.3fs  min %.3fs  max %.3fs\n", p50, p95, p99, times[1], times[n];
        if (bytes >= 1048576) printf "  downloaded : %.2f MB\n", bytes/1048576;
        else                  printf "  downloaded : %.1f KB\n", bytes/1024;
        printf "  avg tile   : %.1f KB\n", bytes/n/1024;
        # Cache breakdown: common statuses first, then any others.
        line=""; split("HIT MISS BYPASS EXPIRED STALE UPDATING REVALIDATED", ord, " ");
        for (i=1;i<=length(ord);i++) if (ord[i] in cache) { line=line sprintf("%s%s=%d", (line==""?"":"  "), ord[i], cache[ord[i]]); seen[ord[i]]=1 }
        for (k in cache) if (!(k in seen)) line=line sprintf("%s%s=%d", (line==""?"":"  "), k, cache[k]);
        printf "  cache      : %s\n", line;
        printf "  wall time  : %.2fs   throughput: %.1f req/s\n", wall, (wall>0? n/wall : 0);
    }
' LBL="$LABEL" "$OUTPUT"
