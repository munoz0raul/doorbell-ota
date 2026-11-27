# 01 · AI pipeline: InsightFace → AI Hub → the NPU

> **Goal:** turn two off‑the‑shelf InsightFace models into **HTP context binaries** that run on the
> Dragonwing NPU — one pair per board — reproducibly, from a laptop, using Qualcomm AI Hub.
>
> **What you end up with:** four committed `.bin` files (≈10 MB total) that the app loads directly:
>
> ```
> det_500m_qcs8275.bin   w600k_mbf_qcs8275.bin    # IQ-8275, HTP v75
> det_500m_qcs9075.bin   w600k_mbf_qcs9075.bin    # IQ-9075, HTP v73
> ```
>
> **Source of truth:** the scripts in [`munoz0raul/dorbell`](https://github.com/munoz0raul/dorbell) —
> `aihub_compile.py` (v75) and `aihub_compile_qcs9075.py` (v73). This doc explains *why* each step is shaped
> the way it is, so you can retarget it to a new model or a new board.

## The two models

The demo uses InsightFace's **`buffalo_sc`** pack — deliberately small, so it fits the NPU (Neural Processing
Unit) budget with room to spare:

| Role | Model | Family | Input | Output |
|---|---|---|---|---|
| **Detection** | `det_500m` | SCRFD | `1×3×320×320` | 9 tensors — per‑scale scores, boxes, 5‑point landmarks |
| **Recognition** | `w600k_mbf` | MobileFaceNet + ArcFace | `1×3×112×112` | `1×512` L2‑normalized embedding |

The pipeline each frame is: **detect** faces → align each face to 112×112 using the 5 landmarks
(`insightface.utils.face_align.norm_crop`) → **embed** → compare the 512‑d embedding against enrolled
people by cosine similarity. The alignment step matters: ArcFace embeddings are only discriminative on
landmark‑aligned crops, so you can't skip it and feed a raw bounding‑box crop.

## Why context binaries at all

On Qualcomm hardware you have three ways to run a model, from slowest‑to‑start to fastest:

1. **ONNX on CPU** (onnxruntime) — portable, no NPU, ~47 ms/detection. This is the fallback path.
2. **DLC** (Deep Learning Container) — compiled for the HTP (Hexagon Tensor Processor), but the graph is
   *prepared* on every load, which is slow and needs QAIRT (Qualcomm AI Runtime SDK) tooling on the device.
3. **HTP context binary** (`.bin`) — the graph prepare is **baked in**. The runtime memory‑maps it and starts
   inferring in ~0.3 s, no device‑side compiler needed. ~2 ms/detection, ~1.3 ms/recognition.

We ship **context binaries**. The QLI (Qualcomm Linux Image) runtime ships *no* QAIRT build tooling, so the
device can't turn a DLC into a context binary itself — we do that compile step up front, on AI Hub, and
commit the result.

> **The hard constraint: a context binary is pinned to one HTP version *and* one QAIRT version.** A `.bin`
> built for HTP v75 will not load on HTP v73, and a `.bin` built at QAIRT 2.50 will be rejected by a 2.46
> runtime (and vice‑versa). This is why there are two pairs (one per board) and why [docs/02](02-app-container.md)
> pins `qai-appbuilder` to the exact version the `.bin` files were built at. A mismatch doesn't crash — the
> HTP session silently falls back to CPU (`openSessionForPriority ... status=0x72`), which is the single most
> common "why is it slow" bug on this platform.

## The four‑step compile, and the two traps

Both scripts do the same four steps. Run them from a laptop with network access to AI Hub.

```bash
# One-time: a Qualcomm AI Hub token (https://aihub.qualcomm.com → Account → Settings).
# NEVER hard-code or commit it. Pass it as an environment variable:
export QAI_HUB_TOKEN=***your-token***

pip install qai-hub insightface onnxruntime onnx numpy
```

### Step 0 — get the ONNX + calibration data

InsightFace downloads `buffalo_sc` on first use; grab the two ONNX files it caches:

```bash
python3 - <<'PY'
from insightface.app import FaceAnalysis
FaceAnalysis(name='buffalo_sc').prepare(ctx_id=-1)   # CPU; downloads to ~/.insightface
PY
cp ~/.insightface/models/buffalo_sc/{det_500m,w600k_mbf}.onnx models/
```

Quantization needs representative inputs. Build **60 preprocessed face crops** at each model's input size and
save them as `cal_det.npy` `(60,3,320,320)` and `cal_rec.npy` `(60,3,112,112)` — `float32`, NCHW
(Batch×Channels×Height×Width tensor layout), scaled `(x-127.5)/128`. Any set of real faces works; more
diverse data gives a better INT8 (8‑bit Integer)/INT16 fit.

### Step 1 — freeze the shapes (the first trap)

`det_500m` ships with **dynamic** height/width (`?`,`?`) and reshape constants baked for 640×640. You must
pin the input to 320×320 before quantizing — but *how* you pin it matters:

- ❌ AI Hub's `--target_runtime onnx` shape‑fix **corrupts** the detector's multi‑scale anchor heads
  (the `Reshape_160/185/210` dims come out 4× wrong — a tell‑tale 640→320 ratio). Quantize then fails ONNX
  shape inference.
- ✅ Freeze the shape **locally** with `onnx.shape_inference`, which propagates all intermediate dims
  correctly, and upload the already‑static ONNX:

```python
import onnx
from onnx import shape_inference
m = onnx.load("models/det_500m.onnx")
for inp in m.graph.input:
    if inp.name == "input.1":
        for i, v in enumerate([1, 3, 320, 320]):
            d = inp.type.tensor_type.shape.dim[i]
            d.dim_value = v; d.ClearField("dim_param")
m = shape_inference.infer_shapes(m, check_type=True, strict_mode=False)
onnx.save(m, "models/det_500m_static.onnx")
```

The recognizer `w600k_mbf` is already fixed at 112×112, so it needs no freeze.

### Step 2 — quantize to W8A16

Both models quantize to **W8A16** (8‑bit Weights 16‑bit Activations): INT8 weights keep the model small,
INT16 activations keep accuracy up where INT8 activations would lose face‑matching precision.

```python
import qai_hub as hub
det_q = hub.submit_quantize_job(
    model=det_static_model,
    calibration_data={"input.1": [cal_det[i:i+1] for i in range(len(cal_det))]},
    weights_dtype=hub.QuantizeDtype.INT8,
    activations_dtype=hub.QuantizeDtype.INT16,
    name="insightface-det-w8a16")
```

### Step 3 — compile to a context binary (the second trap)

This is the step that produces the `.bin`. The subtlety: `qai_hub` 0.42.0 **dropped** the old
`--target_runtime qnn_context_binary` flag. The way to get a raw HTP context binary now is
**`--target_runtime precompiled_qnn_onnx`**, which returns a *zip* containing a thin `model.onnx` wrapper
**and** `model.bin`. That `model.bin` **is** the raw HTP context binary that `qai-appbuilder`'s `QNNContext`
loads directly (the `.onnx` wrapper is only for the ONNX Runtime QNN EP, which we don't use).

```python
job = hub.submit_compile_job(
    model=det_q.get_target_model(),
    device=hub.Device("Dragonwing IQ-9075 EVK"),           # or "Arduino VENTUNO Q" for v75
    input_specs={"input.1": ((1, 3, 320, 320), "float32")},
    options="--target_runtime precompiled_qnn_onnx",
    name="insightface-det-qcs9075")
job.wait()
# then: download the *.onnx.zip and extract the member ending in model.bin
```

> The bare DLC‑link path (`submit_link_job`) *also* yields a `.bin`, but it fails for the recognizer
> ("exit code 15"). `precompiled_qnn_onnx` succeeds for **both** models on **both** boards, so use it
> uniformly and just extract `model.bin` from each zip.

### Which device string = which board

The only line that differs between the two boards is the AI Hub device (and the output filename):

| Board | SoC | HTP | `hub.Device(...)` | Output `.bin` names |
|---|---|---|---|---|
| IQ‑8275 | QCS8275 | **v75** | `"Arduino VENTUNO Q"` | `*_qcs8275.bin` |
| IQ‑9075 | QCS9075 | **v73** | `"Dragonwing IQ-9075 EVK"` | `*_qcs9075.bin` |

Run both scripts; you get all four `.bin` files. Run `python3 aihub_compile.py` for v75 and
`python3 aihub_compile_qcs9075.py` for v73.

## How the app picks the right pair at runtime

The four `.bin` files live at `~/qnn_context/` on the device (baked into the image in [docs/02](02-app-container.md)).
`doorbell.py` chooses the pair at startup with `_detect_soc()`:

1. If `DOORBELL_SOC_TAG` is set (the container sets it — see below), use it.
2. Otherwise read `/sys/firmware/devicetree/base/model`; `"9075"/"sa8775"/"lemans"` → `qcs9075`, else `qcs8275`.
3. Fall back to `qcs8275` on any read error.

```python
DET_CTX_PATH = os.path.join(CTX_DIR, f"det_500m_{_SOC_TAG}.bin")
REC_CTX_PATH = os.path.join(CTX_DIR, f"w600k_mbf_{_SOC_TAG}.bin")
```

Then it loads them in‑process and runs direct `.Inference()` calls — no per‑frame subprocess:

```python
from qai_appbuilder import QNNContext, QNNConfig, Runtime, PerfProfile, LogLevel, ProfilingLevel
QNNConfig.Config(Runtime.HTP, LogLevel.ERROR, ProfilingLevel.OFF)   # bundled QNN libs + HTP skels
det = QNNContext("det", DET_CTX_PATH)                               # loaded once (~0.3 s)
PerfProfile.SetPerfProfileGlobal(PerfProfile.BURST)
outs = det.Inference([preprocessed_nchw_float32])                  # ~2 ms on the HTP
```

In the container, the SoC tag is derived from the **HTP skel version** the host exposes, not the device‑tree —
because inside Docker the device‑tree read isn't always meaningful. [docs/02](02-app-container.md) covers how
`start.sh` reads the skel version (`v75`→`qcs8275`, `v73`→`qcs9075`) and exports `DOORBELL_SOC_TAG`.

## Measured payoff (QCS8275)

| Model | CPU (onnxruntime) | NPU (HTP v75, in‑process) |
|---|---|---|
| Detection | ~47 ms | **~2 ms** |
| Recognition | ~91 ms | **~1.3 ms** |

Context binaries load once at startup and stay resident, so these are steady‑state per‑frame costs — the
overlay tracks a live face at full frame rate.

## Why this is the OTA story's foundation

A retrained model is **just a new pair of `.bin` files**. Drop them in the app image, and the model reaches
the field as an **app** update (no reboot) — that's the whole point of [docs/05](05-ota-build-and-rollout.md).
The only discipline to keep: whenever you regenerate the `.bin` files at a new QAIRT version, bump the
`qai-appbuilder` pin in the app image to match, or the device silently drops to CPU.

## Next

- Package these binaries + the runtime into a container that reaches the HTP → [docs/02 · The app as a container](02-app-container.md)
- The mental model for how a new model becomes a field update → [docs/00 · Architecture](00-architecture.md)
