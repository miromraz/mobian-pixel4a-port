# libcamera soft ISP: keep AWB gains across a reconfiguration

`libcamera-awb-persist-gains.patch` applies to **libcamera 0.7.2**, on top of the
softisp-AF/AGC/DPC patches. Fixes the green cast in saved photos.

## Symptom

Every still saved by plasma-camera is green, on both cameras. Measured as
`G/((R+B)/2)` on JPEGs: 1.274-1.360, front and rear alike. The live preview is fine.

## Why

The soft ISP has no colour calibration, so white balance is entirely the grey-world
`Awb` algorithm. The raw sensor is 1.868x green in linear light; gamma-encoded that is
`1.868^(1/2.2)` = **1.33** — which is exactly the cast measured. So the stills are
shipping with *no* white balance at all.

`IPASoftSimple::configure()` wipes `context_.activeState` wholesale, and
`Awb::configure()` then reset the gains to unity. Stats only arrive every
`SwStatsCpu::kStatPerNumFrames` (4th) frame, so the first frames after any
reconfiguration are debayered with gains 1.0/1.0/1.0. Measured convergence, per frame
after a configure:

| frame | 0 | 1 | 2 | 3 | 4+ |
|-|-|-|-|-|-|
| `G/((R+B)/2)` | 1.356 | 1.348 | 1.349 | 1.008 | 1.002 |

Normally nobody notices, because a viewfinder runs for thousands of frames. But
`plasma-camera-binned-preview.patch` previews on the binned mode and **restarts the
viewfinder at full resolution for the shutter**, so every still is taken within a few
frames of a configure. Its `m_stillSkipFrames = 6` is meant to cover exactly this and
empirically does not — the saved frame measures in the 0-2 band.

## The fix

A reconfiguration does not change the scene or the sensor, so throwing away converged
gains is simply wrong. `Awb` now remembers its last converged gains in a member and
seeds `activeState` from them in `configure()`. The algorithm objects are built once at
IPA init and outlive the per-configure `activeState` wipe, and `SoftwareIsp` is
constructed at pipeline-match time, so the object also survives the camera
release/acquire that `stopViewFinder()`/`startViewFinder()` performs.

Fixing it here rather than in plasma-camera's skip counter means every libcamera
consumer benefits, and it is upstreamable as-is.

Not fixed by this patch: a *separate*, smaller corner-vs-centre term (centre 1.16-1.28,
corners 1.34-1.40) which is missing lens-shading correction — see `lsc-calibration.md`.
