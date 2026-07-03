#!/usr/bin/env python3
"""Generate a randomized set of IIIF tile requests for performance testing.

Reads a list of image identifiers (one per line, slash-separated, containing a
literal ``<prefix>`` placeholder — see test/performance-dataset.txt), fetches each
image's info.json once to learn its real dimensions / tile size / scale factors,
then emits N random tile requests that a deep-zoom viewer could actually make
(valid tile positions at valid zoom levels).

The image geometry is identical across the stored formats (vips/jp2/jph/grokjp2),
Identifiers may be fully concrete or contain ``<KEY>`` placeholders (for parts that differ
between environments, e.g. a path prefix). Placeholders are optional; when present, supply
``--replace KEY=VALUE`` so a concrete identifier can be built to fetch info.json — the
emitted request lines keep the placeholders so they can be varied at run time. The delivery
format is appended by ``--output-format`` (default ``jpg``; pass a ``<placeholder>`` to
defer it to run time).

Each output line is a request path relative to the IIIF base, identifier colon-encoded
(slashes -> colons), e.g. (concrete, or with a kept ``<prefix>`` placeholder):

    tests:vips:550_0001_000_06747_000:550_0001_000_06747_000_0_0002/2560,1536,2560,2560/256,/0/default.jpg
"""

import argparse
import json
import math
import random
import re
import sys
import urllib.request
from urllib.error import URLError, HTTPError

DEFAULT_BASE = "https://iiif.ghentcdh.ugent.be/iiif/images"


def clean_ident(ident):
    """Return the identifier template verbatim (whitespace-trimmed).

    Identifiers are used as-is — they are IIIF identifiers already (colon-encode any
    slashes yourself, as the dataset does). Placeholder values are substituted literally,
    so include whatever separators the template expects.
    """
    return ident.strip()


def fetch_info(base, colon_ident_probe, timeout):
    url = f"{base}/{colon_ident_probe}/info.json"
    req = urllib.request.Request(url, headers={"User-Agent": "iiif-perf-gen/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.load(resp)


def tiles_for(width, height, tw, th, scale_factors):
    """Return dict s -> (cols, rows) of the tile grid at each scale factor."""
    grid = {}
    for s in scale_factors:
        cols = max(1, math.ceil(width / (tw * s)))
        rows = max(1, math.ceil(height / (th * s)))
        grid[s] = (cols, rows)
    return grid


def tile_request(width, height, tw, th, s, col, row, rotation, quality, ifmt):
    """Build the IIIF params for one tile: {region}/{size}/{rot}/{quality}.{fmt}.

    The size uses the canonical width-only form ("w,"), not "w,h": iipsrv treats an
    explicit "w,h" as a resize (decode + re-encode) but "w," as a native-tile request,
    which is what enables codec pass-through for a tiled pyramid TIFF.
    """
    x = col * tw * s
    y = row * th * s
    w = min(tw * s, width - x)
    h = min(th * s, height - y)
    sw = math.ceil(w / s)
    return f"{x},{y},{w},{h}/{sw},/{rotation}/{quality}.{ifmt}"


def full_request(size_w, size_h, rotation, quality, ifmt):
    """A full-image request at a listed reduced size (viewer's initial view)."""
    return f"full/{size_w},{size_h}/{rotation}/{quality}.{ifmt}"


def main():
    ap = argparse.ArgumentParser(description="Generate randomized IIIF tile requests.")
    ap.add_argument("-i", "--input", default="test/performance-dataset.txt",
                    help="Identifier list with <prefix> placeholder (default: %(default)s).")
    ap.add_argument("-o", "--output", default="test/performance-requests.txt",
                    help="Where to write the request list (default: %(default)s).")
    ap.add_argument("-n", "--count", type=int, default=1000,
                    help="Number of requests to generate (default: %(default)s).")
    ap.add_argument("--base", default=DEFAULT_BASE, help="IIIF image base URL.")
    ap.add_argument("--replace", action="append", default=[], metavar="KEY=VALUE",
                    help="Literal value to substitute for a <KEY> placeholder when fetching "
                         "info.json (repeatable). Only needed if the input identifiers "
                         "contain placeholders. Include any separators the template expects "
                         "(identifiers are colon-encoded), e.g. --replace prefix=tests:jph:")
    ap.add_argument("--sampling", choices=["uniform", "weighted", "with-thumb"],
                    default="uniform",
                    help="uniform: random zoom level then random tile (balanced). "
                         "weighted: sample all tiles of all levels (pan/zoom-in heavy). "
                         "with-thumb: uniform tiles + occasional full-image views. "
                         "(default: %(default)s)")
    ap.add_argument("--thumb-frac", type=float, default=0.15,
                    help="Fraction of full-image requests for --sampling with-thumb.")
    ap.add_argument("--rotation", default="0")
    ap.add_argument("--quality", default="default")
    ap.add_argument("--output-format", "--iiif-format", dest="output_format", default="jpg",
                    help="IIIF delivery format extension, e.g. jpg/webp/png, or a "
                         "<placeholder> to defer to run time (default: jpg).")
    ap.add_argument("--seed", type=int, default=None, help="RNG seed for reproducibility.")
    ap.add_argument("--timeout", type=float, default=20.0, help="info.json fetch timeout (s).")
    ap.add_argument("-v", "--verbose", action="store_true",
                    help="Print each info.json request (URL and resulting geometry).")
    args = ap.parse_args()

    rng = random.Random(args.seed)

    # Read identifiers.
    try:
        with open(args.input) as fh:
            raw = [ln.strip() for ln in fh if ln.strip() and not ln.lstrip().startswith("#")]
    except OSError as e:
        sys.exit(f"Error: cannot read input {args.input}: {e}")
    if not raw:
        sys.exit(f"Error: no identifiers in {args.input}")

    # Parse --replace KEY=VALUE. These values are used only to fill placeholders when
    # building the info.json probe URL; the emitted request lines keep the placeholders.
    replaces = {}
    for item in args.replace:
        if "=" not in item:
            sys.exit(f"Error: --replace expects KEY=VALUE, got '{item}'")
        k, v = item.split("=", 1)
        replaces[k.strip()] = v          # substituted literally into the identifier

    def probe_id(tpl):
        for k, v in replaces.items():
            tpl = tpl.replace(f"<{k}>", v)
        return tpl

    # Unique identifier templates (colon form), in first-seen order.
    templates, seen = [], set()
    for line in raw:
        tpl = clean_ident(line)                  # verbatim identifier template
        if tpl not in seen:
            seen.add(tpl)
            templates.append(tpl)

    # Placeholders are optional, but any that remain after --replace mean we can't build a
    # concrete identifier to fetch info.json — fail fast with guidance.
    unfilled = set()
    for tpl in templates:
        unfilled.update(re.findall(r"<[^<>]+>", probe_id(tpl)))
    if unfilled:
        names = ", ".join(sorted(unfilled))
        hint = " ".join(f"--replace {p.strip('<>')}=VALUE" for p in sorted(unfilled))
        sys.exit(f"Error: test set contains unfilled placeholder(s): {names}. Provide "
                 f"values so info.json can be fetched (the Image API response can't be "
                 f"inspected otherwise), e.g. {hint}")

    # Fetch info.json once per unique identifier.
    images = []  # list of dicts: colon_template, width, height, tw, th, grid, sizes
    for colon_tpl in templates:
        probe = probe_id(colon_tpl)
        if args.verbose:
            print(f"  GET {args.base}/{probe}/info.json", file=sys.stderr)
        try:
            info = fetch_info(args.base, probe, args.timeout)
        except (URLError, HTTPError, ValueError, TimeoutError) as e:
            print(f"  [skip] {probe}: info.json fetch failed ({e})", file=sys.stderr)
            continue
        try:
            W, H = int(info["width"]), int(info["height"])
            t = info["tiles"][0]
            tw, th = int(t["width"]), int(t.get("height", t["width"]))
            sfs = [int(s) for s in t["scaleFactors"]]
            sizes = [(int(s["width"]), int(s["height"])) for s in info.get("sizes", [])]
        except (KeyError, IndexError, ValueError, TypeError) as e:
            print(f"  [skip] {probe}: unexpected info.json ({e})", file=sys.stderr)
            continue
        if args.verbose:
            print(f"      -> {W}x{H}, tile {tw}, {len(sfs)} scale factor(s)", file=sys.stderr)
        images.append({
            "tpl": colon_tpl, "W": W, "H": H, "tw": tw, "th": th,
            "grid": tiles_for(W, H, tw, th, sfs), "sfs": sfs, "sizes": sizes,
        })

    if not images:
        sys.exit("Error: no usable images (all info.json fetches failed).")
    print(f"# Probed {len(images)} image(s); generating {args.count} request(s).",
          file=sys.stderr)

    lines = []
    for _ in range(args.count):
        img = rng.choice(images)

        if args.sampling == "with-thumb" and img["sizes"] and rng.random() < args.thumb_frac:
            sw, sh = rng.choice(img["sizes"])
            params = full_request(sw, sh, args.rotation, args.quality, args.output_format)
        else:
            if args.sampling == "weighted":
                # Weight each level by its tile count -> zoomed-in levels dominate.
                levels = img["sfs"]
                weights = [img["grid"][s][0] * img["grid"][s][1] for s in levels]
                s = rng.choices(levels, weights=weights, k=1)[0]
            else:
                s = rng.choice(img["sfs"])
            cols, rows = img["grid"][s]
            col = rng.randrange(cols)
            row = rng.randrange(rows)
            params = tile_request(img["W"], img["H"], img["tw"], img["th"],
                                  s, col, row, args.rotation, args.quality, args.output_format)

        lines.append(f"{img['tpl']}/{params}")

    # Randomize order (draws are already independent, but shuffle to be safe).
    rng.shuffle(lines)

    try:
        with open(args.output, "w") as fh:
            fh.write("\n".join(lines) + "\n")
    except OSError as e:
        sys.exit(f"Error: cannot write {args.output}: {e}")
    print(f"# Wrote {len(lines)} request(s) to {args.output}", file=sys.stderr)


if __name__ == "__main__":
    main()
