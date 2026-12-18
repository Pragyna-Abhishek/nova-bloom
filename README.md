# Nova Bloom

A low-light camera for iPhone, built from the raw sensor data up.

Full project deep dive is available as an article at: [How Far Can Software Push an iPhone Camera?](https://abhi.works/projects/nova-bloom).

Smartphone cameras are limited by hard physical constraints. Because of their small size, their sensors are only a few millimetres across, apertures are almost always fixed and the lenses are tiny. In the dark, each pixel collects only a handful of photons. This app uses computational photography to work around some of these limits. It captures many raw frames, estimates their noise, and merges them into one image.

Developed on iPhone 16 Pro with pure Swift & Metal


![One frame vs. a 48-frame Nova Bloom stack](assets/readme/one-vs-stack.jpg)
<sub>The same scene: one 1-second frame (left), and 48 of them merged by Nova Bloom (right).</sub>

## How it works

**A small sensor can only get a few photons, so collect them over time.**
One short exposure in a dark room is mostly noise from the random arrival of photons and the sensor's own electronics. The scene stays the same from frame to frame, but the noise doesn't. For independent noise and a stationary scene, averaging N frames can reduce noise by a factor of √N; alignment, motion and other errors affect real results.

![Noise falling as frames are added](assets/readme/stacking.jpg)
<sub>Unprocessed raw data with no denoising, at the same exposure in every panel. Noise falls from 86 to 17 between 1 and 48 frames.</sub>

**Higher ISO doesn't add light.**
By measuring the sensor directly, I found that its analog gain stops rising at about ISO 430. Above that, a higher ISO only changes a number in the file, and the raw data stays the same. So Nova Bloom keeps ISO low and gathers light with long bursts of 1-second frames instead.

![Real sensor gain vs. ISO setting](assets/readme/iso.png)

**Align first, then merge only what agrees.**
Even on a tripod the image drifts during a burst. Each frame is aligned in small tiles, coarse to fine, with the gyroscope as a starting hint. Where a frame still disagrees with the reference, because something moved, its pixels get less weight. That keeps ghosts out.

**Weight every pixel by how much it can be trusted.**
A noise model of the sensor (photon noise plus read noise) predicts how uncertain each sample is. The merge weights each one accordingly. It runs on the GPU, on the raw colour mosaic, at full 12 MP, before colour is reconstructed. The merged image is then developed: demosaicing, colour, white balance, tone, and a denoiser that combines classic filters with a small neural network trained on simulated sensor noise.

**Some small details that made a big difference:**
- The sensor's black level drifts a few counts in long dark bursts. At this level of amplification that's enough to turn an image green, so Nova Bloom estimates it from the burst itself.
- Apple's DNG keeps 12 of the sensor's 14 bits. Nova Bloom stores the missing 2 bits in a small sidecar file, so every frame is kept bit-exact at 12.8 MB instead of 35 MB.
- Bursts are planned from scene brightness and how still the phone is. Any frame whose exposure didn't settle is retaken.

![Apple Night mode and Nova Bloom, same scene](assets/readme/showcase-1.jpg)
<sub>A very dark scene: Apple Night mode (left), Nova Bloom (right), with 100% crops below.</sub>

## Code

At a very high-level, the pipeline goes like this:
```
capture ─► align ─► merge (GPU) ─► develop ─► HEIC
```

Some crucial files for each part are as follows:

| Where | What |
|---|---|
| [`CameraManager.swift`](Nova%20Bloom/CameraManager.swift), [`NightExposurePlanner.swift`](Nova%20Bloom/NightExposurePlanner.swift) | Burst planning and capture |
| [`BurstProcessing/Alignment/`](Nova%20Bloom/BurstProcessing/Alignment) | Tile alignment on an image pyramid |
| [`BurstProcessing/Metal/BayerKernels.metal`](Nova%20Bloom/BurstProcessing/Metal/BayerKernels.metal) | The merge, with CPU mirrors in `BayerMath.swift` for tests |
| [`BurstProcessing/Render/`](Nova%20Bloom/BurstProcessing/Render) | Demosaic, colour, denoise, tone |
| [`BurstProcessing/Denoiser/`](Nova%20Bloom/BurstProcessing/Denoiser), [`tools/denoiser/`](tools/denoiser) | The neural denoiser: Metal inference, PyTorch training |
| [`tools/nbproc/`](tools/nbproc) | The same pipeline as a Mac command-line tool |

To build it, open `Nova Bloom.xcodeproj` and set your own signing team. It needs a physical iPhone running iOS 18.5 or later, and the Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`).

Licensed under [Apache 2.0](LICENSE).
