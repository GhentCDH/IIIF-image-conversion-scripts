# Quality & compression considerations

Working notes on choosing compression settings for the tiled pyramid TIFF / JPEG 2000
derivatives served through the IIIF image server (iipsrv). Not yet acted on — captured
here so the reasoning isn't lost.

As of 2026-07, the `vips_ptiff_lossy_jpeg` profile uses
JPEG **Q90**; everything below is about whether/how to refine that per material type.

Rule of thumb throughout: **measure, don't guess** — encode a representative sample per
material type, compare size + SSIM against a lossless master, and eyeball text/line edges.

## 1. The key framing: source vs delivered image

The tiled TIFF is a **server-side master**, not the final image. Historically iipsrv
**decodes** a requested region and **re-encodes** it to the output format (JPEG/WebP). That
double compression meant the master should be *higher* quality than delivery (hence Q90
master, ~Q75 delivery) to avoid compounding artifacts.

## 2. iipsrv 1.3 "low-latency pass-through" changes this

iipsrv ≥ 1.3 (enabled by default, `CODEC_PASSTHROUGH=1`) ships a stored tile **as-is,
byte-for-byte**, with no decode/re-encode, **when all of these hold**:

- source is a **tiled pyramid TIFF** compressed with **JPEG or WebP** (not Zstandard);
- the request hits an **existing tile exactly** (tile-aligned, native size — what pan/zoom
  viewers do);
- the **requested output format/compression matches the source** (WebP source ⇒ `.webp`
  request; JPEG source ⇒ `.jpg` request);
- the IIIF **size uses the width-only form `w,`** — verified 2026-07: iipsrv routes an
  explicit `w,h` to the CVT (resize) handler and decode+re-encodes even a 1:1 full-res
  tile, but `w,` goes to the JTL handler and passes through. So viewers/clients must emit
  `w,` to benefit (the perf generator was fixed to do this).

Resized/rotated/`full/…` requests, or a format mismatch, fall back to the old
decode/re-encode path.

**Consequence:** for the common tile case there is no re-encode, so **the source quality
*is* the delivered quality**. The double-compression argument for keeping Q90 no longer
applies to those requests — pick the source quality as the final quality you want to serve.

## 3. JPEG quality

- Under pass-through you can reasonably drop from Q90 toward **Q80–85** and accept that as
  the delivered quality (this is where the common "Q75–85 is fine" advice applies).
- **The Q90 threshold in `vips tiffsave` (important):** for colour images, JPEG-in-TIFF
  switches mode at Q90 (verified with vips 8.18, `tiffinfo`):
  - **Q ≥ 90 → RGB-mode JPEG** (`Photometric: RGB`): R, G and B are each compressed as a
    full-resolution channel. Full chroma, but **~3× the size** of normal JPEG.
  - **Q < 90 → YCbCr 4:2:0** (`Photometric: YCbCr`, default 2×2 subsampling).
  - There is **no 4:4:4 YCbCr option**: `--subsample-mode` exists only in the standalone
    `jpegsave`, not in `tiffsave`. Grayscale sources are unaffected (one channel, no
    chroma) and stay single-channel.

  Since a passed-through tile is shown verbatim, the choice is permanent: either full
  chroma at ~3× the size (Q ≥ 90), or 4:2:0 (Q < 90, same chroma as lossy WebP, §6).
- **Re-encoding JPEG sources: match the source quality.** Measured on 12 Insight Out
  images (all JPEG Q80; colour ones already 4:2:0), size relative to the source and
  luminance fidelity vs the source:

  | Profile | Size vs source | SSIM | PSNR |
  |---|---|---|---|
  | `vips_ptiff_lossy_jpeg_q80` | 141–152% | 0.9997–0.9999 | 59–66 dB |
  | `vips_ptiff_lossy_webp` (Q90) | 161–207% | 0.983–0.992 | 43–45 dB |
  | `vips_ptiff_lossy_jpeg` (Q90), grayscale | 197–211% | ≈0.999 | 54–57 dB |
  | `vips_ptiff_lossy_jpeg` (Q90), colour | 581–605% | ≈0.999 | 54–55 dB |

  Re-encoding at the source's own quality (same quantisation tables, same 8×8 grid) is
  nearly idempotent, so Q80 is both the smallest and the most faithful here; Q90 spends
  bits preserving the source's compression artifacts (and, for colour, RGB mode triples
  that). Check a source's quality with `identify -format '%Q' file.jpg`. This is specific
  to JPEG sources — for TIFF masters, compare WebP and JPEG on the material itself.

## 4. Chroma subsampling by material type

4:2:0 discards colour resolution (keeps luma); invisible on smooth content, but causes
colour fringing on sharp colour edges.

| Material | 4:2:0 acceptable? | Profile (pyramidal TIFF) |
|---|---|---|
| Photographs / natural images / paintings | Yes — negligible | 4:2:0: `vips_ptiff_lossy_jpeg_q80` or `vips_ptiff_lossy_webp` |
| Maps, plans, line art, coloured text/labels | No — fringing on thin lines/text | full chroma: `vips_ptiff_lossy_jpeg` (Q90, RGB mode) or WebP lossless |
| Scanned text (RGB, any colour/ink/stamps) | No — fringing at edges | full chroma, as above |
| Scanned text that is truly grayscale | Irrelevant (no chroma) | see §5 |

With `vips tiffsave` there is no "Q80 at 4:4:4" (§3), so full chroma costs roughly 3×
the size of a 4:2:0 encode. Two coherent policies:
- **One safe default:** full chroma for everything (`vips_ptiff_lossy_jpeg`, Q90). Never
  degrades colour edges; the cost is ~3× larger colour files.
- **Per-type:** a 4:2:0 profile for photos + a full-chroma profile for graphics/text/maps,
  routed by material type. Saves a lot of storage on photos at the cost of classification.

## 5. Grayscale text scans: the bigger lever

For neutral black-on-white document scans, the real win isn't the subsampling knob — it's
**not storing them as RGB**. A grayscale (single-channel) encode drops ~2/3 of the data
and removes the chroma question entirely. Pipelines often emit RGB even for gray docs;
detect and keep those grayscale. (Bitonal/colour-annotated docs: keep RGB + 4:4:4.)

This applies to **JPEG** (and JPEG 2000 / lossless TIFF) only: WebP has no grayscale mode,
so `vips_ptiff_lossy_webp` stores gray scans as 3-channel RGB (see §6). Grayscale WebP
compresses reasonably anyway, since the colour channels are flat.

## 6. WebP

- WebP is more efficient than JPEG per unit quality; **WebP Q80–85 ≈ JPEG Q90** perceptually
  at smaller size. The iipsrv docs' own example uses `--Q 75`.
- **Pass-through removes WebP's decode-speed penalty** (~30% slower to decode than JPEG):
  for tile-aligned WebP requests the tile isn't decoded at all. So WebP → smaller storage
  **and** near-static serving. This makes WebP the most interesting option to test.
- **Lossy WebP is always 4:2:0** — the format has no 4:4:4 lossy mode, and raising Q
  doesn't change it. Measured on 1-px red/blue stripes (worst case): WebP lossy Q90 and
  even **Q100** blur them to purple (mean error ≈ 90/255), JPEG Q90 4:4:4 keeps them
  (mean error 0.2), WebP lossless is exact. On photos this is invisible; on thin coloured
  lines and coloured text it is not.
- So for maps, plans and colour-annotated text, prefer **JPEG Q90 4:4:4**
  (`vips_ptiff_lossy_jpeg`) or **WebP lossless** (`--lossless`; exact but much larger on
  photographic content). WebP lossy is the choice for photos and other smooth material.
- WebP-in-TIFF via `vips tiffsave` only exposes `--Q` and `--lossless`. libwebp's
  `near_lossless` and `smart_subsample` exist only in vips's standalone `webpsave`, not
  in `tiffsave`, so the TIFF profiles can't use them (likewise `--subsample-mode`, §3).
- WebP only stores 8-bit RGB/RGBA: no grayscale, 16-bit or CMYK. `vips_ptiff_lossy_webp`
  converts every source to 8-bit sRGB first (grayscale and 16-bit would fail; CMYK would
  silently be written as RGBA with wrong colours).
- Clients must request `.webp` to trigger pass-through (a `.jpg` request against a WebP
  source re-encodes: slow + lossy). Confirm the iipsrv build actually supports
  WebP-compressed TIFF and `CODEC_PASSTHROUGH`.

## 7. Lossless master vs pass-through speed (a real fork)

- **Lossless Zstandard** tiled TIFF (`vips_ptiff_lossless`): no generational loss, safest
  quality — but **cannot pass through** (a `.jpg`/`.webp` request always re-encodes), so
  slower to serve and larger to store.
- **Lossy JPEG/WebP** tiled TIFF: enables pass-through (near-static serving) but the lossy
  source quality is what's delivered.

Choose per goal: archival-grade fidelity ⇒ lossless master; fastest dynamic serving ⇒
lossy JPEG/WebP master with a carefully chosen quality (§3/§6).

## 8. How to decide with data

- **Quality:** encode a sample per material type at candidate settings; compute SSIM/PSNR
  vs the lossless master (vips/ImageMagick); pick the lowest quality staying above ~0.98–
  0.99 SSIM; eyeball text/line edges.
- **Size:** compare output bytes.
- **Serve speed / pass-through:** use the perf tooling (`test/PERFORMANCE_TESTS.md`).
  Requests are already tile-aligned; generate with `--iiif-format webp` to benchmark WebP
  pass-through, and compare against JPEG and JP2. (JP2 can never pass through.)

## 9. Measured findings (2026-07)

Rate–distortion measured with `test/quality_eval.sh` (luma SSIM, 8×8 window) on a
**detailed 1024×1024 crop of a map** (`Audenarde(1852).tif`). One crop / one image /
one material type — indicative, not the last word; re-run per material type.

| setting | bpp | SSIM | notes |
|---|--:|--:|---|
| webp Q75 | 0.47 | 0.922 | |
| webp Q80 | 0.62 | 0.931 | |
| webp Q85 | 0.93 | 0.947 | ≈ jp2 rate 1.0 quality, ≈ same size |
| webp Q90 | 1.50 | 0.963 | ≈ jp2 rate 2.0 quality at ~25% fewer bits |
| webp Q95 | 2.64 | 0.980 | size ~doubles vs Q90 for +0.017 SSIM |
| jpeg Q90 4:4:4 | 2.67 | 0.963 | same quality as webp Q90 but **1.8× the size** |
| jp2 rate 1.0 | 1.00 | 0.947 | |
| jp2 rate 1.5 | 1.48 | 0.954 | |
| jp2 rate 2.0 | 1.99 | 0.962 | |
| jp2 rate 2.5 | 2.48 | 0.969 | |
| jp2 rate 3.0 | 2.95 | 0.979 | |

Conclusions:
- **At matched quality, WebP ≈ JP2** (WebP marginally better, ~10–25% fewer bits), and
  **both beat JPEG ~1.8×**. The "WebP is half the size of our JP2" observation is a
  *quality-point* difference, not a 2× efficiency win: WebP Q85 (SSIM 0.947) simply targets
  lower quality than JP2 rate 3.0 (SSIM 0.979); JP2 dialed to rate 1.0 matches WebP Q85 in
  both size and quality.
- The **JPEG-Q90 tiled TIFF is the outlier** — biggest file *and* lower quality than JP2.
- **WebP's real edge is pass-through** (§2), not raw compression: at equal quality it's about
  the same size as JP2 but serves without a decode cycle.

### JPH region decode = OpenJPEG bug (confirmed 2026-07)

Reproduced locally with `opj_decompress` (the codec iipimage uses): **region/area decode of
`.jph` returns blank** (`stddev 0`) for both Kakadu- and Grok-produced files, at full res and
reduced, while full-image decode and JP2 region decode work. `kdu_expand`/`grk_decompress`
region-decode the same `.jph` fine. So the server's blank JPH tiles are an **OpenJPEG HTJ2K
region-decode bug**, not the files. Don't serve JPH via OpenJPEG-based iipsrv until fixed.

### Grok lossy JP2: irreversible (`-I`) path is broken (grok 20.3.6)

Investigated 2026-07 when Grok appeared to need ~2.4× Kakadu's bitrate for equal quality.
Root cause: **Grok's irreversible (`-I`, 9-7 + ICT) lossy path has a hard PSNR ceiling of
~36.5 dB regardless of bitrate** (verified up to 11 bpp, even `-q 0`); all three decoders
(grk/opj/kdu) agree, so it's an encode bug (likely quantization-step). Grok *lossless*
(reversible) roundtrips perfectly, and Grok's *reversible + rate-cap* lossy path works but
is inherently much less efficient than 9-7. Net effect on a detailed map crop:

| encoder | bpp | SSIM | PSNR |
|---|--:|--:|--:|
| kakadu -rate 2.5 | 2.5 | 0.969 | 42.8 |
| grok -r 9.6 (reversible, = 2.5 bpp) | 2.5 | 0.944 | 40.1 |
| grok -r 4 (reversible) | 6.0 | 0.970 | 42.9 |
| grok -r ... -I (any bitrate) | — | ≤0.986 | **capped ~36.5** |

**Consequence:** on this build there is no Grok setting that matches Kakadu's lossy quality
at a reasonable size — the efficient path is broken, the working path needs ~2.4× the bits.
**Use Kakadu for lossy JP2; use Grok only for lossless JP2** (where it's perfect). Revisit
if a newer Grok/OpenJPEG fixes the irreversible quantization. The `grok_j2k_lossy` profile
(which uses `-I`) should be treated as unreliable until then. See `test/quality_eval.sh
--grok` to re-check.

### Recommended settings for a research / cultural-heritage delivery server (not an archive)

- **JP2: rate ~2.0–2.5 is plenty.** Dropping rate 3.0 → 2.5 loses ~0.01 SSIM (0.979 → 0.969,
  both well into "visually good") for ~16% smaller files — imperceptible in normal pan/zoom
  viewing. 2.5 is a safe high setting; 2.0 is defensible if storage matters.
- **WebP: Q90 is a good sweet spot.** Q85→Q90 is a small, mostly-unnoticeable bump that buys
  margin for fine detail (maps/text); Q90→Q95 nearly doubles size for little gain — not worth
  it for delivery. So "will anyone notice Q90?" — essentially no, and it's the sensible stop.
- Match by **quality target** (e.g. SSIM ≈ 0.96–0.97), not by copying Q/rate across codecs.
- **Per material type:** these numbers are for a map. Re-run `quality_eval.sh` on
  representative photos and (hand)written-text scans; text/line-art edges show artifacts
  sooner, so may warrant higher quality and 4:4:4 (§4), while photos tolerate more.

## 10. Possible follow-up work

- Add material-specific profiles. **Done:** `vips_ptiff_lossy_jpeg_q80` (4:2:0 for colour,
  grayscale stays 1-channel); `vips_ptiff_lossy_jpeg` (Q90, RGB mode) already gives full
  chroma for graphics (§3). Still open: `vips_ptiff_lossy_webp` tuned for pass-through.
- **Done:** `test/quality_eval.sh` (+ `test/ssim.py`) — rate/quality sweep printing
  bpp + SSIM/PSNR vs the source. See `test/PERFORMANCE_TESTS.md` context.
- Verify pass-through is actually triggering (source compression = jpeg/webp, matching
  request format) — and confirm how the existing `tests:vips` derivatives were compressed,
  since that determines whether the earlier vips-vs-jp2 result already reflected pass-through.
