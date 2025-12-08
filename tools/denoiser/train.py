"""
Trains the Nova Bloom learned denoiser on synthetic Poisson-Gaussian noise (see common.py).

Clean-ish sources (all local / bundled with scikit-image, no downloads):
  * devdata/runs/*/stack_linear.tiff  merged real bursts (linear Display P3, 16-bit), box-downsampled 3-4x so
    the residual noise is 9-16x lower (one run per burst, duplicates by content are skipped)
  * scikit-image sample photos (sRGB -> linear), a few synthetic textures (edges, text, stripes, gradients)
A held-out subset (last scene of each family + 2 real bursts) is used for validation.

  python3 tools/denoiser/train.py --steps 6000 --out tools/denoiser/runs/v1
  python3 tools/denoiser/train.py --eval-only --out tools/denoiser/runs/v1     (dumps eval tensors for Swift)

Outputs in --out: model.pt, eval/{clean,noisy,alpha}_*.f32 (+ meta.json) for the Swift comparison tool.
"""
import argparse, glob, json, math, os, random, time
import numpy as np
import torch
import torch.nn.functional as F
from PIL import Image, ImageDraw, ImageFont

from common import Net, denoise, simulate, sample_noise_params, smooth_field, normalise

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
dev = torch.device("mps" if torch.backends.mps.is_available() else "cpu")


def srgb_to_linear(x):
    return np.where(x <= 0.04045, x / 12.92, ((x + 0.055) / 1.055) ** 2.4)


def box_down(a, k):
    h, w = a.shape[0] // k * k, a.shape[1] // k * k
    return a[:h, :w].reshape(h // k, k, w // k, k, -1).mean((1, 3))


def synthetic(n, rng, size=512):
    """Textures with sharp edges, thin lines, text, gradients, colour blobs."""
    out = []
    font = None
    for fp in ["/System/Library/Fonts/Helvetica.ttc", "/System/Library/Fonts/Supplemental/Arial.ttf"]:
        if os.path.exists(fp):
            font = fp; break
    for _ in range(n):
        base = np.array([rng.uniform(0.05, 0.9) for _ in range(3)])
        yy, xx = np.mgrid[0:size, 0:size] / size
        ang = rng.uniform(0, 6.28)
        grad = (np.cos(ang) * xx + np.sin(ang) * yy)
        img = base[None, None] * (0.4 + 0.6 * grad[..., None])
        im = Image.fromarray((np.clip(img, 0, 1) * 255).astype(np.uint8))
        d = ImageDraw.Draw(im)
        for _ in range(rng.randint(8, 30)):
            col = tuple(int(255 * rng.uniform(0, 1) ** 1.5) for _ in range(3))
            x0, y0 = rng.randint(0, size), rng.randint(0, size)
            k = rng.random()
            if k < 0.3:
                d.rectangle([x0, y0, x0 + rng.randint(5, 200), y0 + rng.randint(5, 200)], fill=col)
            elif k < 0.5:
                d.ellipse([x0, y0, x0 + rng.randint(5, 150), y0 + rng.randint(5, 150)], fill=col)
            elif k < 0.75:
                d.line([x0, y0, rng.randint(0, size), rng.randint(0, size)], fill=col, width=rng.randint(1, 4))
            elif font:
                f = ImageFont.truetype(font, rng.randint(8, 40))
                d.text((x0, y0), "".join(rng.choice("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefg") for _ in range(rng.randint(3, 14))),
                       fill=col, font=f)
        a = srgb_to_linear(np.asarray(im).astype(np.float32) / 255)
        if rng.random() < 0.5:   # stripes / fine detail layer
            f = rng.uniform(0.05, 0.4)
            a = a * (0.75 + 0.25 * np.sin(2 * math.pi * f * (xx * size) * 1.0)[..., None]) if rng.random() < 0.5 else a
        out.append(a.astype(np.float32))
    return out


def load_sources(seed=0):
    rng = random.Random(seed)
    train, val = [], []
    seen = set()
    # one run per distinct scene: 4 training bursts (train-*), 2 held-out bursts (e99-v4, n992d)
    runs = sorted(glob.glob(os.path.join(ROOT, "devdata/runs/train-*/stack_linear.tiff"))
                  + [os.path.join(ROOT, f"devdata/runs/{r}/stack_linear.tiff") for r in ("e99-v4", "n992d")])
    import tifffile
    real = []
    for p in runs:
        st = os.stat(p)
        a = tifffile.imread(p)
        key = (a[::97, ::89].astype(np.float64).sum())
        if key in seen: continue
        seen.add(key)
        k = 4
        real.append((p, box_down(a.astype(np.float32) / 65535.0, k)))
    print(f"real bursts: {len(real)} unique")
    # validation: hold out the two reference bursts used in the harness comparisons (E99 + 992) if present
    for p, im in real:
        tag = os.path.basename(os.path.dirname(p))
        (val if tag in ("e99-v4", "n992d") else train).append(("real:" + tag, im))
    import skimage.data as sd
    sk = []
    for n in ["astronaut", "chelsea", "coffee", "rocket", "cat", "hubble_deep_field", "immunohistochemistry", "colorwheel", "retina"]:
        a = getattr(sd, n)().astype(np.float32) / 255
        if n == "retina": a = box_down(a, 2)
        sk.append((n, srgb_to_linear(a)))
    for n in ["camera", "coins", "page", "text", "brick", "grass", "gravel", "moon"]:
        a = getattr(sd, n)().astype(np.float32) / 255
        sk.append((n, srgb_to_linear(np.repeat(a[..., None], 3, 2))))
    for n, a in sk:
        (val if n in ("astronaut", "page", "gravel") else train).append(("sk:" + n, a))
    syn = synthetic(40, rng)
    for i, a in enumerate(syn):
        (val if i >= 36 else train).append((f"syn{i}", a))
    return train, val


def random_patch(src, size, rng, tgt_mean=None):
    h, w = src.shape[:2]
    # random scale (2x down / none / up) for resolution variety, handled with torch interpolate
    s = size
    if h < s + 4 or w < s + 4:
        t = torch.from_numpy(src).permute(2, 0, 1)[None]
        t = F.interpolate(t, scale_factor=max(1.0, (s + 4) / min(h, w)) * 1.01, mode="bicubic")
        src = t[0].permute(1, 2, 0).clamp(0, 1).numpy(); h, w = src.shape[:2]
    y, x = rng.randint(0, h - s), rng.randint(0, w - s)
    p = src[y:y + s, x:x + s].copy()
    if rng.random() < 0.5: p = p[:, ::-1]
    if rng.random() < 0.5: p = p[::-1]
    if rng.random() < 0.5: p = p.transpose(1, 0, 2)
    return np.ascontiguousarray(p)


def make_clean_batch(pool, B, size, rng):
    out = []
    for _ in range(B):
        name, src = pool[rng.randrange(len(pool))]
        p = random_patch(src, size, rng)
        t = torch.from_numpy(p).permute(2, 0, 1)
        if rng.random() < 0.5:     # slight optical softness (full-res detail is softer than 4x-downsampled)
            sg = rng.uniform(0.3, 1.0); k = int(2 * math.ceil(2 * sg) + 1)
            ax = torch.arange(k) - k // 2
            g = torch.exp(-ax.float() ** 2 / (2 * sg * sg)); g = g / g.sum()
            t = F.conv2d(F.pad(t[None], (k // 2,) * 4, mode="reflect"), (g[:, None] * g[None])[None, None].repeat(3, 1, 1, 1), groups=3)[0]
        # exposure: target mean log-uniform; cap highlights
        m = float(t.mean().clamp_min(1e-4))
        tgt = math.exp(rng.uniform(math.log(0.01), math.log(0.35)))
        t = (t * (tgt / m)).clamp(0, 2.0)
        # random per-channel gain (white-balanced cameras still vary)
        t = t * torch.tensor([rng.uniform(0.8, 1.25) for _ in range(3)]).view(3, 1, 1)
        out.append(t)
    return torch.stack(out)


def run_eval(net, val, n_per=3, seed=123, dump=None):
    """PSNR on held-out noisy images at several noise levels, vs the noisy input. Returns dict."""
    rng = random.Random(seed); torch.manual_seed(seed)
    res = {}
    # (gain g, effective frames N): sigma at mid-grey roughly 0.002 ... 0.5 (single frame, very dark scene)
    levels = [(2, 12), (6, 12), (20, 12), (60, 8), (200, 18), (250, 1)]
    k = 0
    if dump: os.makedirs(dump, exist_ok=True)
    meta = []
    cleans = [make_clean_batch(val, 1, 256, rng).to(dev) for _ in range(n_per * len(val) // 3 + 1)]
    for li, (g, nf) in enumerate(levels):
        a, b_ = g * 5e-4 / nf, g * g * 1.3e-6 / nf
        ps_in, ps_out = [], []
        for clean in cleans:
            at = torch.tensor([[[[a]]]], device=dev); bt = torch.tensor([[[[b_]]]], device=dev)
            noisy, alpha = simulate(clean, at, bt, smooth_field(1, 256, 256, dev, 0.7, 1.4))
            with torch.no_grad(): den = denoise(net, noisy, alpha)
            def psnr(x): return float(10 * torch.log10(1.0 / ((x - clean)[..., 8:-8, 8:-8] ** 2).mean()))
            ps_in.append(psnr(noisy)); ps_out.append(psnr(den))
            if dump and len(ps_in) <= 2:
                for nm, t in (("clean", clean), ("noisy", noisy), ("alpha", alpha)):
                    t.cpu().numpy().astype(np.float32).tofile(f"{dump}/{nm}_{k}.f32")
                meta.append({"id": k, "level": li, "g": g, "n": nf}); k += 1
        res[f"g={g},N={nf}"] = (float(np.mean(ps_in)), float(np.mean(ps_out)))
    if dump: json.dump({"size": 256, "items": meta}, open(f"{dump}/meta.json", "w"))
    return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--steps", type=int, default=30000)
    ap.add_argument("--batch", type=int, default=12)
    ap.add_argument("--patch", type=int, default=160)
    ap.add_argument("--c0", type=int, default=32)
    ap.add_argument("--c1", type=int, default=48)
    ap.add_argument("--c2", type=int, default=64)
    ap.add_argument("--lr", type=float, default=2e-3)
    ap.add_argument("--out", default=os.path.join(ROOT, "tools/denoiser/runs/v1"))
    ap.add_argument("--eval-only", action="store_true")
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)
    train, val = load_sources()
    print(f"train scenes {len(train)}, val scenes {len(val)}: {[n for n, _ in val]}")
    net = Net(args.c0, args.c1, args.c2).to(dev)
    print("params", sum(p.numel() for p in net.parameters()))
    path = os.path.join(args.out, "model.pt")
    if args.eval_only:
        net.load_state_dict(torch.load(path, map_location=dev))
        print(json.dumps(run_eval(net, val, dump=os.path.join(args.out, "eval")), indent=1)); return
    opt = torch.optim.AdamW(net.parameters(), lr=args.lr, weight_decay=1e-5)
    sched = torch.optim.lr_scheduler.OneCycleLR(opt, max_lr=args.lr, total_steps=args.steps, pct_start=0.05)
    rng = random.Random(1); torch.manual_seed(1)
    t0 = time.time(); ema = None
    S = args.patch
    for step in range(1, args.steps + 1):
        clean = make_clean_batch(train, args.batch, S, rng).to(dev)
        a, b = sample_noise_params(args.batch, dev)
        noisy, alpha = simulate(clean, a, b, smooth_field(args.batch, S, S, dev), hot=2e-4 if rng.random() < 0.5 else 0.0)
        xin, s_g = normalise(noisy, alpha)
        pred = noisy + s_g * net(xin)
        e = ((pred - clean) / s_g)[..., 4:-4, 4:-4]
        loss = torch.sqrt(e * e + 0.05 ** 2).mean()
        opt.zero_grad(set_to_none=True); loss.backward()
        torch.nn.utils.clip_grad_norm_(net.parameters(), 1.0)
        opt.step(); sched.step()
        ema = loss.item() if ema is None else 0.98 * ema + 0.02 * loss.item()
        if step % 200 == 0 or step == 1:
            print(f"step {step} loss {ema:.4f} ({time.time() - t0:.0f}s)", flush=True)
        if step % 2000 == 0:
            torch.save(net.state_dict(), path)
    torch.save(net.state_dict(), path)
    r = run_eval(net, val, dump=os.path.join(args.out, "eval"))
    print(json.dumps(r, indent=1))
    json.dump({"args": vars(args), "eval": r, "steps": args.steps, "seconds": time.time() - t0},
              open(os.path.join(args.out, "train.json"), "w"), indent=1)


if __name__ == "__main__":
    main()
