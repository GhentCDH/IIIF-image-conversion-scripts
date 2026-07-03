#!/usr/bin/env python3
"""Compute windowed SSIM and PSNR between two 8-bit grayscale PGM (P5) images.

Prints "<ssim> <psnr>" on one line. Kept dependency-light (numpy only): callers
convert their images to single-band PGM first (e.g. `vips colourspace in out.pgm b-w`).

SSIM uses an 8x8 uniform window (fast integral-image box filter); good enough for
comparing codec settings on the same content.
"""

import numpy as np
import sys


def read_pgm(path):
    with open(path, "rb") as f:
        assert f.readline().strip() == b"P5", f"{path}: not a P5 PGM"
        line = f.readline()
        while line.startswith(b"#"):
            line = f.readline()
        w, h = map(int, line.split())
        int(f.readline())  # maxval
        buf = np.frombuffer(f.read(w * h), dtype=np.uint8)
    return buf.reshape(h, w).astype(np.float64)


def _boxsum(a, w):
    integ = np.zeros((a.shape[0] + 1, a.shape[1] + 1))
    integ[1:, 1:] = np.cumsum(np.cumsum(a, 0), 1)
    return integ[w:, w:] - integ[:-w, w:] - integ[w:, :-w] + integ[:-w, :-w]


def ssim(a, b, w=8):
    n = w * w
    c1 = (0.01 * 255) ** 2
    c2 = (0.03 * 255) ** 2
    mua = _boxsum(a, w) / n
    mub = _boxsum(b, w) / n
    vaa = _boxsum(a * a, w) / n - mua * mua
    vbb = _boxsum(b * b, w) / n - mub * mub
    vab = _boxsum(a * b, w) / n - mua * mub
    num = (2 * mua * mub + c1) * (2 * vab + c2)
    den = (mua * mua + mub * mub + c1) * (vaa + vbb + c2)
    return float((num / den).mean())


def psnr(a, b):
    mse = ((a - b) ** 2).mean()
    return 99.0 if mse == 0 else float(10 * np.log10(255 * 255 / mse))


if __name__ == "__main__":
    a = read_pgm(sys.argv[1])
    b = read_pgm(sys.argv[2])
    print(f"{ssim(a, b):.4f} {psnr(a, b):.2f}")
