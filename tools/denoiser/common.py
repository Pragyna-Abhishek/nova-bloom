"""
Shared pieces of the Nova Bloom learned denoiser: network, noise simulation, demosaic.

The network runs where the classic denoiser runs: on the white-balanced, exposure-scaled camera RGB
produced by the MHC demosaic (Render/DemosaicCPU.swift), with the per-pixel luma sigma (the alpha
channel of that image) as a second input. It predicts the noise residual. Swift mirrors this model
in Render/LearnedDenoiser*.swift (CPU reference + Metal), so keep the topology in sync with
`LearnedDenoiserNet.swift`'s layer list and the `denoiser.bin` header written by export.py.

Normalisation (scale equivariance): s_g = median(alpha) of the tile/image. Network input is
  [R, G, B, alpha] / s_g * IN_SCALE (rgb clamped to +-IN_CLAMP)    (IN_SCALE = 1/8)
and the output is rgb_out = rgb + s_g * residual, so one model serves every exposure / noise level.
"""
import math
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

IN_SCALE = 1.0 / 8.0
IN_CLAMP = 64.0          # in units of s_g, before IN_SCALE
LUMA_SIGMA_SCALE = 0.697  # RenderConstants.lumaSigmaScale


# --------------------------------------------------------------------------- network
class Net(nn.Module):
    """Half-resolution three-level U-Net. Input 4 ch full-res -> space-to-depth (16 ch at 1/2 res).
    a1 = relu(conv3(16->C0)), a  = relu(conv3(C0->C0))                      (1/2 res, skip)
    b1 = relu(conv3 s2(C0->C1)), b  = relu(conv3(C1->C1))                   (1/4 res, skip)
    c1 = relu(conv3 s2(C1->C2)), c  = relu(conv3(C2->C2))                   (1/8 res)
    d  = relu(conv3(cat(up2(c), b): C2+C1 -> C1))                           (1/4 res)
    e  = relu(conv3(cat(up2(d), a): C1+C0 -> C0))                           (1/2 res)
    out= conv3(C0->12) -> depth-to-space -> 3 ch residual (full res)
    """
    def __init__(self, c0=32, c1=48, c2=64):
        super().__init__()
        self.c0, self.c1, self.c2 = c0, c1, c2
        self.ls = nn.ModuleList([
            nn.Conv2d(16, c0, 3, padding=1), nn.Conv2d(c0, c0, 3, padding=1),
            nn.Conv2d(c0, c1, 3, stride=2, padding=1), nn.Conv2d(c1, c1, 3, padding=1),
            nn.Conv2d(c1, c2, 3, stride=2, padding=1), nn.Conv2d(c2, c2, 3, padding=1),
            nn.Conv2d(c2 + c1, c1, 3, padding=1), nn.Conv2d(c1 + c0, c0, 3, padding=1),
            nn.Conv2d(c0, 12, 3, padding=1)])
        nn.init.zeros_(self.ls[8].weight); nn.init.zeros_(self.ls[8].bias)

    def layers(self):
        return list(self.ls)

    def forward(self, x):
        """x: (B,4,H,W) already normalised, H,W multiples of 8. Returns (B,3,H,W) residual."""
        L = self.ls
        x = F.pixel_unshuffle(x, 2)
        a = F.relu(L[1](F.relu(L[0](x))))
        b = F.relu(L[3](F.relu(L[2](a))))
        c = F.relu(L[5](F.relu(L[4](b))))
        d = F.relu(L[6](torch.cat([F.interpolate(c, scale_factor=2, mode="nearest"), b], 1)))
        e = F.relu(L[7](torch.cat([F.interpolate(d, scale_factor=2, mode="nearest"), a], 1)))
        return F.pixel_shuffle(L[8](e), 2)


def normalise(rgb, alpha):
    """rgb (B,3,H,W), alpha (B,1,H,W) -> (net input, s_g (B,1,1,1))."""
    s_g = alpha.flatten(1).median(dim=1).values.clamp_min(1e-6).view(-1, 1, 1, 1)
    xin = torch.cat([(rgb / s_g).clamp(-IN_CLAMP, IN_CLAMP), alpha / s_g], 1) * IN_SCALE
    return xin, s_g


def denoise(net, rgb, alpha):
    xin, s_g = normalise(rgb, alpha)
    return rgb + s_g * net(xin)


# --------------------------------------------------------------------------- MHC demosaic (RGGB)
def _shift(m, dy, dx):
    """m shifted so that out[y,x] = m[y+dy, x+dx] with mirror-101 borders. m: (B,1,H,W)."""
    p = 2
    mp = F.pad(m, (p, p, p, p), mode="reflect")
    H, W = m.shape[-2:]
    return mp[..., p + dy:p + dy + H, p + dx:p + dx + W]


def mhc_demosaic(m):
    """Mirror of DemosaicCPU for pattern RGGB (R at (0,0)). m: (B,1,H,W) mosaic (already scaled).
    Returns (B,3,H,W) RGB."""
    c = m
    n1, s1, w1, e1 = _shift(m, -1, 0), _shift(m, 1, 0), _shift(m, 0, -1), _shift(m, 0, 1)
    n2, s2, w2, e2 = _shift(m, -2, 0), _shift(m, 2, 0), _shift(m, 0, -2), _shift(m, 0, 2)
    dn, dne, ds, dse = _shift(m, -1, -1), _shift(m, -1, 1), _shift(m, 1, -1), _shift(m, 1, 1)
    d = dn + dne + ds + dse
    cross = n1 + s1 + w1 + e1
    far = n2 + s2 + w2 + e2
    mn4 = torch.minimum(torch.minimum(n1, s1), torch.minimum(w1, e1))
    mx4 = torch.maximum(torch.maximum(n1, s1), torch.maximum(w1, e1))
    gg = ((4 * c + 2 * cross - far) * 0.125)
    g_rb = torch.minimum(torch.maximum(gg, mn4), mx4)
    diag = (6 * c + 2 * d - 1.5 * far) * 0.125
    dmn = torch.minimum(torch.minimum(dn, dne), torch.minimum(ds, dse))
    dmx = torch.maximum(torch.maximum(dn, dne), torch.maximum(ds, dse))
    opp = torch.minimum(torch.maximum(diag, dmn), dmx)
    h5 = (5 * c + 4 * (w1 + e1) - (w2 + e2) - d + 0.5 * (n2 + s2)) * 0.125
    v5 = (5 * c + 4 * (n1 + s1) - (n2 + s2) - d + 0.5 * (w2 + e2)) * 0.125
    hc = torch.minimum(torch.maximum(h5, torch.minimum(w1, e1)), torch.maximum(w1, e1))
    vc = torch.minimum(torch.maximum(v5, torch.minimum(n1, s1)), torch.maximum(n1, s1))
    H, W = m.shape[-2:]
    yy = torch.arange(H, device=m.device).view(1, 1, H, 1) & 1
    xx = torch.arange(W, device=m.device).view(1, 1, 1, W) & 1
    isR = (yy == 0) & (xx == 0)
    isB = (yy == 1) & (xx == 1)
    isG1 = (yy == 0) & (xx == 1)     # green in a red row: R horizontal, B vertical
    r = torch.where(isR, c, torch.where(isB, opp, torch.where(isG1, hc, vc)))
    g = torch.where(isR | isB, g_rb, c)
    b = torch.where(isB, c, torch.where(isR, opp, torch.where(isG1, vc, hc)))
    return torch.cat([r, g, b], 1)


def mosaic_rggb(rgb):
    B, _, H, W = rgb.shape
    yy = torch.arange(H, device=rgb.device).view(1, 1, H, 1) & 1
    xx = torch.arange(W, device=rgb.device).view(1, 1, 1, W) & 1
    r, g, b = rgb[:, 0:1], rgb[:, 1:2], rgb[:, 2:3]
    return torch.where((yy == 0) & (xx == 0), r, torch.where((yy == 1) & (xx == 1), b, g))


# --------------------------------------------------------------------------- noise simulation
def sample_noise_params(B, device, g_range=(1.0, 500.0), n_range=(1.0, 18.0)):
    """var(x) = a * x + b in output units (linear, exposed). Derived like the app: a = g*S/N, b = g^2*O/N with
    g = white-balance * exposure gain, N = effective frame count, (S, O) = DNG NoiseProfile of the sensor
    (iPhone 16 Pro: S ~ 5e-4, O ~ 1.3e-6; jittered)."""
    def logu(lo, hi): return torch.empty(B, device=device).uniform_(math.log(lo), math.log(hi)).exp()
    g, n = logu(*g_range), logu(*n_range)
    S = 5e-4 * torch.randn(B, device=device).mul(0.2).exp()
    O = 1.3e-6 * torch.randn(B, device=device).mul(0.3).exp()
    return (g * S / n).view(B, 1, 1, 1), (g * g * O / n).view(B, 1, 1, 1)


def smooth_field(B, H, W, device, lo=0.5, hi=2.0, cell=64):
    """Smooth multiplicative variance field (mimics varying effective frame count)."""
    g = torch.empty(B, 1, H // cell + 3, W // cell + 3, device=device).uniform_(math.log(lo), math.log(hi))
    f = F.interpolate(g, size=(H + cell, W + cell), mode="bicubic", align_corners=False)[..., :H, :W]
    return f.exp()


def simulate(clean, a, b, field=None, hot=0.0):
    """clean (B,3,H,W) linear exposed RGB. Returns noisy demosaiced rgb, alpha sigma map.
    Noise is added on the RGGB mosaic with variance (a*max(m,0)+b)*field, then MHC-demosaiced; alpha is the
    3x3-mean luma sigma as in DemosaicCPU."""
    m = mosaic_rggb(clean)
    var_clean = (a * m.clamp_min(0) + b)
    if field is not None:
        var_clean = var_clean * field
    noisy = m + var_clean.sqrt() * torch.randn_like(m)
    if hot > 0:   # sparse hot-pixel-like outliers on single mosaic sites (the target stays clean)
        mask = (torch.rand_like(m) < hot).float()
        noisy = noisy + mask * var_clean.sqrt() * torch.empty_like(m).uniform_(6, 30)
    rgb = mhc_demosaic(noisy)
    # variance as the pipeline derives it: from the (noisy) merged signal
    var = (a * noisy.clamp_min(0) + b)
    if field is not None:
        var = var * field
    var = F.avg_pool2d(F.pad(var, (1, 1, 1, 1), mode="reflect"), 3, 1)
    alpha = var.clamp_min(0).sqrt() * LUMA_SIGMA_SCALE
    return rgb, alpha
