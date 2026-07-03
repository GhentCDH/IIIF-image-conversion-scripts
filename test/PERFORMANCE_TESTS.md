# IIIF performance tests

Tooling to compare how the different stored image formats (`vips`, `jp2`, `jph`,
`grokjp2`) perform when served as IIIF tiles by the image server
(`https://iiif.ghentcdh.ugent.be/iiif/images`, iipsrv).

The idea: build **one** randomized set of tile requests, then replay that exact set per
target — filling in any `<…>` placeholders the requests carry (storage path, output format,
…) — so the comparison is apples-to-apples, and summarize the per-request latencies.

## Scripts

| Script | Role |
|--------|------|
| `gen_perf_requests.py` | Build a randomized list of valid tile requests from a list of images. Fetches each image's `info.json` once to respect its real dimensions / tile grid. Preserves any identifier placeholders and appends the delivery format (default `jpg`). |
| `run_perf_requests.sh` | Replay a request list: substitute any `<KEY>` placeholders (`--replace`), fire them over one **HTTP/2 connection (reused, multiplexed — browser-like)**, write a per-request CSV + print a summary. |
| `compare_perf_results.py` | Read one or more result CSVs and print a per-label table (latency p50/p95/p99, errors, average tile size, cache hit-rate). |

Requirements: `python3` and `curl` (with HTTP/2 support — curl ≥ 7.66 for `--parallel`).
Run the commands from the repo root so the `test/...` paths resolve.

## Input

`test/performance-dataset.txt` — one **IIIF identifier** per line (colon-encoded already —
IIIF identifiers can't contain slashes). Identifiers may be **fully concrete** or contain
optional **`<KEY>` placeholders** for parts that differ between environments (e.g. a path
prefix):

```
<prefix>550_0001_000_06747_000:550_0001_000_06747_000_0_0002      # placeholder form
tests:vips:550_0001_000_06747_000:550_0001_000_06747_000_0_0002   # concrete form
```

Placeholders are **substituted literally** — nothing is auto-encoded — so include whatever
separators the template expects (above, `<prefix>` stands for `tests:vips:`, trailing colon
included). Placeholder names are your choice; nothing is required. If you use placeholders,
supply values at generation (to fetch info.json) and at run time (`--replace`); concrete
identifiers need neither.

## Workflow

```sh
# 1. Generate a reusable request set (here: 5 images, 400 requests). The dataset uses a
#    <prefix> placeholder, so pass a literal --replace prefix=... (note the trailing colon)
#    so info.json can be fetched. (A concrete dataset needs no --replace. Delivery format
#    defaults to jpg.)
head -5 test/performance-dataset.txt > /tmp/perf5.txt
python3 test/gen_perf_requests.py -i /tmp/perf5.txt -o test/perf.requests.txt \
    -n 400 --seed 20260702 --replace prefix=tests/jp2/

# 2. Replay the SAME set per target, filling any placeholders the lines still carry
#    (substituted literally). --prefix P -> --replace prefix=P; --format F -> format=F.
#    (If a request line has no placeholders, no --replace is needed.)
./test/run_perf_requests.sh --prefix tests/tiffwebp/ -c 4 \
    -o test/perf-vips.csv test/perf.requests.txt
./test/run_perf_requests.sh --prefix tests/jp2/  -c 4 \
    -o test/perf-jp2.csv  test/perf.requests.txt

# 3. Compare.
python3 test/compare_perf_results.py test/perf-vips.csv test/perf-jp2.csv
```

Example comparison output (the LABEL is the joined replacements):

```
LABEL                    N    ERR       p50       p95       p99       max      mean    ttfb50        MB
                                       (ms)      (ms)      (ms)      (ms)      (ms)      (ms)
------------------  ------  -----  --------  --------  --------  --------  --------  --------  --------
prefix=tests/vips/     400      0     149.1     176.6     195.1     220.6     150.1     142.9      4.25
prefix=tests/tiffwebp/     400      0     326.0     534.0     606.6     800.4     300.9     321.7      4.28
```

## `gen_perf_requests.py` options

```
-i, --input FILE      Identifier list (default: test/performance-dataset.txt). Identifiers
                      may be concrete or contain optional <KEY> placeholders.
-o, --output FILE     Output request list (default: test/performance-requests.txt)
-n, --count N         Number of requests to generate (default: 1000)
--base URL            IIIF base URL
--replace KEY=VALUE   Value to fill a <KEY> placeholder when fetching info.json (repeatable;
                      only needed if the input has placeholders). Emitted lines keep the
                      placeholders. If any placeholder is left unfilled, the generator errors
                      (it can't fetch info.json without a concrete identifier).
--sampling MODE       uniform | weighted | with-thumb (default: uniform)
                        uniform     random zoom level, then random tile (balanced)
                        weighted    sample all tiles of all levels (zoom-in heavy)
                        with-thumb  uniform tiles + occasional full-image views
--rotation / --quality           IIIF params (default: 0 / default)
--output-format F     IIIF delivery extension, e.g. jpg/webp/png, OR a <placeholder> to
                      defer to run time (default: jpg)
--seed N              RNG seed for reproducible sets
-v, --verbose         Print each info.json request (URL + resulting geometry)
```

Each output line is a request path (identifier colon-encoded), with any identifier
placeholders preserved and the delivery format appended, e.g.:

```
tests:vips:550_0001_000_06747_000:550_0001_000_06747_000_0_0002/2560,1280,1024,1024/512,/0/default.jpg
<prefix>550_0001_000_06747_000:550_0001_000_06747_000_0_0002/2560,1280,1024,1024/512,/0/default.<format>
```

## `run_perf_requests.sh` options

```
--replace KEY=VALUE  Replace every <KEY> with VALUE (repeatable). Placeholders left
                     unreplaced are an error.
--prefix <p>         Shorthand for --replace prefix=<p> (substituted literally).
--format <f>         Shorthand for --replace format=<f> (IIIF delivery format).
--label <s>          Run label (CSV column + summary + default filename). Default: the
                     joined replacements, e.g. prefix=tests/tiffwebp/.
--base <url>         IIIF base URL
-c, --concurrency N  Max concurrent transfers / HTTP/2 streams (curl --parallel-max,
                     default: 1). Browsers effectively use ~6.
-o, --output <csv>   Per-request CSV (default: test/perf-results-<label>-<timestamp>.csv)
--limit N            Only run the first N requests (smoke tests)
<request-file>       Default: test/performance-requests.txt
```

CSV columns: `label,http_code,ttfb_s,total_s,bytes,cache,url` (the `url` is quoted — it
contains commas; `label` and `cache` are comma-free). `cache` is the nginx
`x-cache-status` response header (`HIT`/`MISS`/`BYPASS`/…, or empty if the server doesn't
send it). The printed summary reports count, errors, p50/p95/p99 latency, total bytes,
**average tile size**, a **cache-status breakdown** (e.g. `HIT=8  MISS=2`), wall time and
throughput.

## `compare_perf_results.py` options

```
compare_perf_results.py <results.csv> [more.csv ...]   (globs allowed)
--sort p50|p95|p99|mean|label   (default: p50, fastest first)
```

Groups rows by the `label` column (falls back to `format` for older CSVs). Columns include
`avgKB` (average tile size) and `cacheHIT` (share of 200s with `x-cache-status: HIT`, or
`n/a` if the server sent no cache header).

Latency stats are computed over **HTTP 200** responses only; errors are counted
separately. Throughput/wall-time is not shown (it depends on the concurrency used at run
time and isn't stored per request — per-request p50/p95 is the fairer intrinsic metric).

## Notes & caveats

- **Transport is browser-like.** Requests go through one `curl --http2 --parallel` call, so
  the connection is reused and streams are multiplexed (no fresh TCP+TLS handshake per
  tile). Latency therefore reflects a warm session — like a viewer panning/zooming — not
  per-request connection overhead. `-c` sets the max concurrent streams.
- **Same request set across formats.** Generate once, replay per format. A fixed `--seed`
  makes the set reproducible.
- **Server tile caching.** iipsrv caches tiles, so back-to-back reruns of the same format
  are cache-warm and look faster. Both formats get the identical request set under the
  same conditions, so the *relative* comparison holds, but treat absolute numbers with
  care. For a strict cold comparison, coordinate a cache flush / first-touch ordering.
- **Scale up** by increasing `-n` (a few thousand) and using more images (`head -N` or the
  full dataset).
- **Pass-through & the size syntax.** iipsrv only takes the codec pass-through path (JTL
  handler, "Returning pre-encoded tile") when the tile size is the canonical **width-only**
  form (`w,`). An explicit `w,h` is treated as a resize → decode + re-encode (CVT handler),
  even for a 1:1 full-resolution tile. The generator therefore emits `w,` — do **not** switch
  it back to `w,h` or the pass-through benefit vanishes from the measurements.
- **Output format (`<format>`).** Vary the delivery format with `--format jpg|webp|png`
  (or `--replace format=…`). For a fair pass-through test, the output format must match the
  source codec (e.g. a WebP tiled-TIFF source with `--format webp`). As of 2026-07 this
  server answers only `.jpg` (200); `.webp`/`.png`/`.tif` return **404 from nginx** —
  webp/png output must be enabled in iipsrv (and allowed by nginx routing) before it can be
  benchmarked.
- **JPH is currently broken for tiles.** On this server (iipsrv + OpenJPEG) `jph` region /
  tile requests return **blank** JPEGs (`full/` requests are fine). The `.jph` files
  themselves are OK — `kdu_expand`/`grk_decompress` region-decode them correctly — so the
  fault is server-side (OpenJPEG HTJ2K region decode). Don't benchmark `jph` until fixed;
  its numbers would be meaningless (fast because empty).
- **Sanity tip.** A format serving blank tiles looks *fast*. Before trusting a run, spot-
  check that a tile actually has content, e.g.:
  ```sh
  curl -s "<base>/<id>/2560,1280,1024,1024/512,/0/default.jpg" -o /tmp/t.jpg
  vips deviate /tmp/t.jpg      # standard deviation; ~0 => blank tile
  ```
```
