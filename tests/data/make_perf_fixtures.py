#!/usr/bin/env python
"""Writes the large height maps tests/perf_bench.gd imports into build/perf/ (git-ignored):

    height_8k.png   8192 x 8192 16-bit grey PNG, rows Paeth-filtered (as exporters' adaptive
                    filtering mostly picks), so the decoder's filter work is the realistic worst case
    height_8k.r16   the same samples as raw little-endian 16-bit (World Machine / Unity R16)

    python tests/data/make_perf_fixtures.py [--size 8192]
"""
from __future__ import annotations

import argparse
import struct
import zlib
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[2]


def _chunk(kind: bytes, body: bytes) -> bytes:
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)


def heights(n: int) -> np.ndarray:
    y, x = np.mgrid[0:n, 0:n].astype(np.float64)
    h = 0.5 + 0.2 * np.sin(x / 97.0) * np.cos(y / 131.0) + 0.1 * np.sin((x + 2 * y) / 13.0)
    rng = np.random.default_rng(3)
    h += rng.normal(0.0, 0.01, (n, n))
    return np.clip(np.round(h * 65535.0), 0, 65535).astype(np.uint16)


def paeth_rows(raw: np.ndarray, bpp: int) -> np.ndarray:
    """Every row Paeth-filtered (filter type 4) against the raw bytes: vectorised, since encoding
    only reads unfiltered neighbours."""
    a = np.zeros_like(raw, dtype=np.int16)
    a[:, bpp:] = raw[:, :-bpp]
    b = np.zeros_like(raw, dtype=np.int16)
    b[1:, :] = raw[:-1, :]
    c = np.zeros_like(raw, dtype=np.int16)
    c[1:, bpp:] = raw[:-1, :-bpp]
    p = a + b - c
    pa, pb, pc = np.abs(p - a), np.abs(p - b), np.abs(p - c)
    pred = np.where((pa <= pb) & (pa <= pc), a, np.where(pb <= pc, b, c))
    return ((raw.astype(np.int16) - pred) & 0xFF).astype(np.uint8)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--size", type=int, default=8192)
    n = parser.parse_args().size
    out = ROOT / "build" / "perf"
    out.mkdir(parents=True, exist_ok=True)
    h = heights(n)
    (out / f"height_{n // 1024}k.r16").write_bytes(h.astype("<u2").tobytes())
    raw = np.frombuffer(h.astype(">u2").tobytes(), dtype=np.uint8).reshape(n, 2 * n)
    filtered = paeth_rows(raw, 2)
    rows = np.concatenate([np.full((n, 1), 4, dtype=np.uint8), filtered], axis=1)
    ihdr = struct.pack(">IIBBBBB", n, n, 16, 0, 0, 0, 0)
    png = b"\x89PNG\r\n\x1a\n" + _chunk(b"IHDR", ihdr) + _chunk(b"IDAT", zlib.compress(rows.tobytes(), 6)) + _chunk(b"IEND", b"")
    (out / f"height_{n // 1024}k.png").write_bytes(png)
    print(f"wrote {out}/height_{n // 1024}k.png and .r16; texel (1234, 4321) = {h[4321, 1234] / 65535.0:.6f}")


if __name__ == "__main__":
    main()
