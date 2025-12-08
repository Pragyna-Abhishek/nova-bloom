"""
Exports a trained model.pt to the bundled binary read by LearnedDenoiser.swift.

  python3 tools/denoiser/export.py runs/v1/model.pt "../../Nova Bloom/Resources/denoiser.bin"

Little-endian layout:
  "NBDN" | u32 version(2) | u32 c0 | u32 c1 | u32 c2 | f32 inScale | f32 inClamp | u32 nLayers(9)
  per layer: u32 cin | u32 cout | u32 stride | f32 weights[cout][cin][3][3] (PyTorch OIHW) | f32 bias[cout]
Layer order (see Net in common.py): 0 16->c0, 1 c0->c0 | 2 c0->c1 s2, 3 c1->c1 | 4 c1->c2 s2, 5 c2->c2 |
  6 (up(5) ++ out3) c2+c1->c1 | 7 (up(6) ++ out1) c1+c0->c0 | 8 c0->12 (no ReLU on 8).
"""
import struct, sys
import torch
from common import Net, IN_SCALE, IN_CLAMP

src, dst = sys.argv[1], sys.argv[2]
sd = torch.load(src, map_location="cpu")
c0, c1, c2 = sd["ls.0.weight"].shape[0], sd["ls.2.weight"].shape[0], sd["ls.4.weight"].shape[0]
net = Net(c0, c1, c2); net.load_state_dict(sd)
buf = bytearray(b"NBDN")
buf += struct.pack("<IIIIffI", 2, c0, c1, c2, IN_SCALE, IN_CLAMP, 9)
for l in net.layers():
    cout, cin = l.weight.shape[:2]
    buf += struct.pack("<III", cin, cout, l.stride[0])
    buf += l.weight.detach().float().contiguous().numpy().tobytes()
    buf += l.bias.detach().float().numpy().tobytes()
open(dst, "wb").write(buf)
print(f"wrote {dst}: {len(buf)} bytes (c0={c0}, c1={c1}, c2={c2})")
