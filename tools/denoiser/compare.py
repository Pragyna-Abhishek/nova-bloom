"""
Compares two renders (off = classic, on = learned denoiser) of the same burst at 100%.

  python3 tools/denoiser/compare.py OFF.png ON.png name [--share devdata/runs/share]

Convert the tone-mapped HEICs first:  sips -s format png run/stack.heic --out /tmp/x.png
Picks automatically: a flat patch (lowest high-pass energy with usable brightness), an edge/detail patch
(highest gradient) and a dark-shadow patch; reports luma / chroma residual noise (std after removing a
sigma-2 blur) and a detail measure (mean gradient magnitude) for each, and writes side-by-side crops
(left classic, right learned, 2x nearest) to <share>/ml_<name>_<patch>.jpg.
"""
import sys, os, numpy as np
from PIL import Image
from scipy import ndimage as ndi

off_p, on_p, name = sys.argv[1:4]
share = sys.argv[sys.argv.index("--share") + 1] if "--share" in sys.argv else "devdata/runs/share"
os.makedirs(share, exist_ok=True)
A = np.asarray(Image.open(off_p).convert("RGB")).astype(np.float32) / 255
B = np.asarray(Image.open(on_p).convert("RGB")).astype(np.float32) / 255
def luma(x): return 0.299 * x[..., 0] + 0.587 * x[..., 1] + 0.114 * x[..., 2]
def chroma(x): return np.stack([x[..., 0] - luma(x), x[..., 2] - luma(x)], -1)
def hp_std(p): return float(np.std(p - ndi.gaussian_filter(p, 2)))
def grad(p): gy, gx = np.gradient(p); return float(np.mean(np.hypot(gx, gy)))

S = 256
H, W = A.shape[:2]
la = luma(A)
cands = []
for y in range(0, H - S, S // 2):
    for x in range(0, W - S, S // 2):
        p = la[y:y + S, x:x + S]
        cands.append((y, x, float(p.mean()), hp_std(p), grad(p)))
cands = np.array(cands)
ok = cands[(cands[:, 2] > 0.12) & (cands[:, 2] < 0.7)]
flat = ok[np.argsort(ok[:, 3])[len(ok) // 20]]       # 5th percentile of high-pass energy (very flat, not degenerate)
edge = ok[np.argsort(-ok[:, 4])[0]]
dark = cands[np.argsort(np.abs(cands[:, 2] - 0.06))[0]] if (cands[:, 2] < 0.1).any() else ok[np.argsort(ok[:, 2])[0]]
dark = cands[(cands[:, 2] < 0.12)][np.argsort(cands[(cands[:, 2] < 0.12)][:, 3])[len(cands[(cands[:, 2] < 0.12)]) // 2]] if (cands[:, 2] < 0.12).any() else dark
print(f"{name}: image mean luma {la.mean():.3f}")
print(f"{'patch':8s} {'(y,x)':>12s}  {'luma hp std off/on':>22s}  {'chroma hp std off/on':>24s}  {'gradient off/on':>18s}")
for tag, c in (("flat", flat), ("edge", edge), ("shadow", dark)):
    y, x = int(c[0]), int(c[1])
    a, b = A[y:y + S, x:x + S], B[y:y + S, x:x + S]
    ca, cb = chroma(a), chroma(b)
    print(f"{tag:8s} {str((y, x)):>12s}  {hp_std(luma(a)):10.5f} {hp_std(luma(b)):10.5f}  "
          f"{np.mean([hp_std(ca[..., i]) for i in range(2)]):11.5f} {np.mean([hp_std(cb[..., i]) for i in range(2)]):11.5f}  "
          f"{grad(luma(a)):8.5f} {grad(luma(b)):8.5f}")
    pair = np.concatenate([a, b], 1)
    im = Image.fromarray((np.clip(pair, 0, 1) * 255).astype(np.uint8)).resize((S * 4, S * 2), Image.NEAREST)
    im.save(f"{share}/ml_{name}_{tag}.jpg", quality=92)
# whole image: mean high-pass energy and gradient
print(f"whole    hp std off/on {hp_std(la):.5f} {hp_std(luma(B)):.5f}   gradient {grad(la):.5f} {grad(luma(B)):.5f}")
