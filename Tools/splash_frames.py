#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Turn one SVG into the frames of a jump, for `make SPLASH_FRAMES=<dir>`.

    Tools/splash_frames.py ~/Desktop/Daemon-phk.svg ~/art/jump [--lift 40] [--frames 8]
    Tools/splash_frames.py ~/Desktop/daemon-jump.svg ~/art/jump --in-place --lift 52

Writes 00.svg .. NN.svg into the directory: the artwork nested inside a
canvas tall enough for the lift, squashed on the crouch and the landing and
translated up through the arc. Frame 0 is the still, at rest, so a build with
these frames looks exactly like one with the bare SVG until the boot starts
printing. Prints the SPLASH_W / SPLASH_H to pass to make — the canvas grows
by the lift, and the size check in the Makefile refuses anything else.

`--in-place` is for artwork whose canvas already leaves room above it (the
design tool's export does: the daemon sits at translate(0,52) on a 268-high
canvas): nothing grows, the figure just rises into the room. An element with
class="shadow" stays on the ground and shrinks and fades with the height.
A `<metadata>` block (the export carries an 8 KB content-credentials
manifest) is dropped; the rasteriser has no use for it.

Nothing here is specific to the daemon: any SVG with a viewBox works. Frames
drawn by hand (or exported one pose at a time from a design tool) go into the
same directory under the same names and need none of this.
"""
import argparse, os, re, sys

ap = argparse.ArgumentParser()
ap.add_argument("svg")
ap.add_argument("outdir")
ap.add_argument("--lift", type=float, default=40.0, help="height of the jump, in the SVG's units")
ap.add_argument("--frames", type=int, default=8)
ap.add_argument("--in-place", action="store_true", help="the canvas already has room above; do not grow it")
a = ap.parse_args()

src = open(a.svg, encoding="utf-8").read()
src = re.sub(r"<\?xml[^>]*\?>\s*", "", src)
src = re.sub(r"<metadata>.*?</metadata>", "", src, flags=re.S)
m = re.search(r'viewBox="([^"]+)"', src)
if not m:
    sys.exit(f"{a.svg}: no viewBox; add one so the frames know the artwork's size")
vx, vy, vw, vh = (float(v) for v in m.group(1).replace(",", " ").split())
W, H = int(round(vw)), int(round(vh if a.in_place else vh + a.lift))

# A ground shadow stays put; it is lifted out of the artwork and drawn first.
shadow = ""
m = re.search(r"<(\w+)[^>]*class=\"shadow\"[^>]*?(?:/>|>.*?</\1>)", src, flags=re.S)
if m:
    shadow, src = m.group(0), src[:m.start()] + src[m.end():]

# (rise as a fraction of the lift, x scale, y scale) — anchored at the feet.
n = a.frames
poses = {
    8: [(0.00, 1.00, 1.00), (0.00, 1.08, 0.88), (0.20, 0.94, 1.08), (0.75, 0.97, 1.03),
        (1.00, 1.00, 1.00), (0.55, 0.97, 1.03), (0.00, 1.10, 0.85), (0.00, 0.97, 1.03)],
}
if n not in poses:
    import math
    poses[n] = [(math.sin(math.pi * i / n) if i else 0.0, 1.0, 1.0) for i in range(n)]

os.makedirs(a.outdir, exist_ok=True)
for i, (rise, sx, sy) in enumerate(poses[n]):
    cx, feet = vw / 2, vh          # squash about the bottom centre of the artwork
    ty = (0 if a.in_place else a.lift) - rise * a.lift
    ground = ""
    if shadow:
        ground = (f'  <g transform="translate({cx:.3f} {feet:.3f}) scale({1 - 0.4 * rise:.3f} 1) '
                  f'translate({-cx:.3f} {-feet:.3f}) translate({-vx} {-vy})" opacity="{1 - 0.5 * rise:.3f}">\n'
                  f'{shadow}\n  </g>\n')
    frame = (f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}">\n'
             f'{ground}'
             f'  <g transform="translate(0 {ty:.3f}) translate({cx:.3f} {feet:.3f}) scale({sx} {sy}) '
             f'translate({-cx:.3f} {-feet:.3f}) translate({-vx} {-vy})">\n'
             f'{src.strip()}\n  </g>\n</svg>\n')
    with open(os.path.join(a.outdir, f"{i:02d}.svg"), "w", encoding="utf-8") as f:
        f.write(frame)
print(f"{n} frames in {a.outdir}: make SPLASH_FRAMES={a.outdir} SPLASH_W={W} SPLASH_H={H}")
