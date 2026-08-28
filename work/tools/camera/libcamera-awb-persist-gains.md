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

## Building it for the phone (arm64)

Configure exactly this — `softisp-gpu` **must** be `enabled`, not `auto`. On `auto` a missing
EGL/GLES/gbm dev package silently drops the GPU debayer and you ship a CPU-debayer build that
still works but is far slower, with no error anywhere:

    meson setup bld -Dpipelines=simple -Dipas=simple -Dtest=false \
      -Ddocumentation=disabled -Dgstreamer=disabled -Dcam=enabled \
      -Dqcam=disabled -Dlc-compliance=disabled -Dpycamera=disabled \
      -Dsoftisp-gpu=enabled --prefix=/usr --libdir=lib/aarch64-linux-gnu
    ninja -C bld

Confirm the GPU path made it in — these two objects must exist:

    ls bld/src/libcamera/libcamera.so.0.7.2.p/ | grep egl
    # egl.cpp.o  software_isp_debayer_egl.cpp.o

Build deps on a Debian arm64 target (trixie userland with forky runtimes needs `-t forky`, or
every `-dev` package collides with the newer installed runtime):

    build-essential meson ninja-build pkg-config python3-yaml python3-ply python3-jinja2
    libyaml-dev libgnutls28-dev libudev-dev libevent-dev libdrm-dev
    libegl-dev libgles-dev libgbm-dev

Install exactly three files, and **always together** — the IPA signature is keyed to the
libcamera.so it was built with, so a mismatched trio silently breaks IPA loading:

    libcamera.so.0.7.2            -> /usr/lib/aarch64-linux-gnu/           (strip --strip-debug OK)
    ipa_soft_simple.so            -> /usr/lib/aarch64-linux-gnu/libcamera/ipa/   (NEVER strip: .sign covers it)
    ipa_soft_simple.so.sign       -> /usr/lib/aarch64-linux-gnu/libcamera/ipa/

then `ldconfig`. ⚠ Do NOT build this on the phone with a bare `ninja`: 8 parallel g++ on 5.5 GB
starves sshd for over an hour while ping still answers. `-j3` and `nice` finish in ~15 min.
