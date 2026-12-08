# Quantization-Aware Training (QAT), Histograms, Heatmaps & Optimization Iterations

<p align="center">
  <img src="images/model_training_optimization.png" alt="Model Training Convergence and Optimization Trajectory" width="100%" />
</p>

## 1. End-to-End Optimization Iterations

The `TNN_MAC` model and accelerator were co-optimized across seven concrete iterations spanning PyTorch training, quantization threshold sweeps, seed verification, Q31 fixed-point export, and iCE40 RTL architecture refactoring:

| Iteration | Source Notebook / Artifact | Method / Change | Accuracy | Overall Sparsity | Outcome / Decision |
| :---: | :--- | :--- | :---: | :---: | :--- |
| **Iter 1** | [`02_fp32_baseline.ipynb`](../notebooks/02_fp32_baseline.ipynb) | 10-epoch FP32 `784-256-128-10` MLP (`mnist_fp32_baseline.pth`) | `97.55%` Test | `0.0%` (`32-bit`) | Baseline reference |
| **Iter 2** | [`03_ternary_quantization.ipynb`](../notebooks/03_ternary_quantization.ipynb) | Post-training ternary rounding sweep (`tau = 0.25 .. 1.25`) | `89.57%` Test (best `tau=0.70`) | `48.83%` | `-7.98%` PTQ drop; motivated QAT |
| **Iter 3** | [`04_ternary_qat.ipynb`](../notebooks/04_ternary_qat.ipynb) & [`05_qat_analysis.ipynb`](../notebooks/05_qat_analysis.ipynb) | 15-epoch Straight-Through Estimator QAT (`tau=0.7`) + boundary audit | `99.60%` Val / `97.67%` Test | `~49.5%` | Exceeded FP32 baseline (`+0.12%`) |
| **Iter 4** | [`06_layer_adaptive_qat.ipynb`](../notebooks/06_layer_adaptive_qat.ipynb) (Phase 1) | Output-layer threshold sweep: `A(0.7,0.7,0.7)`, `B(0.7,0.7,0.5)`, `C(0.7,0.7,0.9)` | `99.50%` Val (all 3) | `49.00–49.12%` | L3 threshold alone had zero accuracy gain |
| **Iter 5** | [`06_layer_adaptive_qat.ipynb`](../notebooks/06_layer_adaptive_qat.ipynb) (Phase 2) | Hidden-layer threshold sweep: `D(0.5,0.5,0.7)` vs `E(0.9,0.9,0.7)` | **`99.66%` Val / `97.77%` Test (`E`)** | **`57.85%` (`E`)** | Raising `L1/L2 tau=0.9` improved accuracy & pruned +8.8% more |
| **Iter 6** | [`06_layer_adaptive_qat.ipynb`](../notebooks/06_layer_adaptive_qat.ipynb) (Phase 3) | Multi-seed stability check (`123, 456, 789`) on `A` vs `E` | **`99.59 ± 0.08%` (`E`)** | **`57.83 ± 0.03%` (`E`)** | Selected **`E` Seed 789** (`99.66%` Val, `57.8525%` sparse) |
| **Iter 7** | [`07_fixed_point_inference.ipynb`](../notebooks/07_fixed_point_inference.ipynb) & `rtl/` | `Q31` shift-add fixed-point export + Stage-11C -> Unified 3-Layer SoC | **`97.69%` INT (`99.92%` FP32 agree)** | `57.85%` packed | `0` overflow; `4541->3219` LCs; `1->0` DSP; `11.46->20.24 MHz` |

### Post-Training Quantization (PTQ) Sweep Detail (`03_ternary_quantization.ipynb`)

| Threshold Factor (`tau`) | Average Sparsity (%) | Unscaled PTQ Test Acc (%) | Scaled PTQ Test Acc (%) |
| :---: | :---: | :---: | :---: |
| `0.25` | `18.59%` | `82.29%` | `84.00%` |
| `0.50` | `36.60%` | `86.30%` | `87.22%` |
| **`0.70`** | **`48.83%`** | **`89.57%`** | **`89.41%`** |
| `1.00` | `61.62%` | `87.05%` | `88.30%` |
| `1.25` | `70.19%` | `84.25%` | `85.22%` |

---

## 2. Weight & Hardware Activation Histograms

<p align="center">
  <img src="images/distributions_and_histograms.png" alt="Weight and Activation Histograms" width="100%" />
</p>

Each layer quantizes latent weights $w$ via symmetric adaptive thresholding $\Delta_l = \tau_l \cdot \mathrm{mean}(|W_l|)$:
- **Layer 1 (`784 → 256`, $\tau_1 = 0.9$)**: $\mathrm{mean}|w| = 0.056112 \implies \Delta_1 = 0.050500$ (`58.05%` zero dead-zone, `19.80%` `+1`, `22.15%` `-1`).
- **Layer 2 (`256 → 128`, $\tau_2 = 0.9$)**: $\mathrm{mean}|w| = 0.070829 \implies \Delta_2 = 0.063746$ (`57.30%` zero dead-zone, `24.63%` `+1`, `18.06%` `-1`).
- **Layer 3 (`128 → 10`, $\tau_3 = 0.7$)**: $\mathrm{mean}|w| = 0.113240 \implies \Delta_3 = 0.079268$ (`40.63%` zero dead-zone, `25.16%` `+1`, `34.22%` `-1`).

On the full `10,000`-image `t10k` test set with `100.0` percentile calibration scales (`activation_clipping_analysis.csv`), quantized UINT8 hardware activations show **0.00% ReLU saturation (`255`) clipping** (`relu1` `62.8%` zeros, `relu2` `36.2%` zeros).

---

## 3. Classification Confusion Matrix & Learned Ternary Heatmaps

<p align="center">
  <img src="images/heatmaps_and_confusion_matrix.png" alt="Confusion Matrix and Ternary Weight Heatmaps" width="100%" />
</p>

- **Left (`10 × 10` Confusion Matrix)**: Bit-exact Q31 integer simulation of the exported hardware model over all `10,000` `t10k` MNIST test images (`9,769 / 10,000 = 97.69%`).
- **Top-Right (Layer-1 Receptive Fields)**: `16` sampled high-density `28 × 28` spatial filters (`Exports/layer1_ternary.npy`), displaying excitatory (`+1`, teal), inhibitory (`-1`, amber), and zero-pruned (`0`, dark slate) stroke/edge features.
- **Bottom-Right (Layer-3 Classifier Matrix)**: Complete `10 × 128` ternary decision weight map mapping Layer-2 hidden representations directly to digit logits `0..9`.

### Per-Class `t10k` Integer Performance (`9,769 / 10,000`)

| Digit | Support | Precision | Recall | Misclassifications |
| :---: | :---: | :---: | :---: | :---: |
| **0** | `980` | `97.20%` | `99.08%` | `9` |
| **1** | `1135` | `99.12%` | `98.77%` | `14` |
| **2** | `1032` | `96.91%` | `97.19%` | `29` |
| **3** | `1010` | `97.63%` | `97.72%` | `23` |
| **4** | `982` | `98.15%` | `97.45%` | `25` |
| **5** | `892` | `97.86%` | `97.20%` | `25` |
| **6** | `958` | `97.92%` | `98.33%` | `16` |
| **7** | `1028` | `97.48%` | `97.67%` | `24` |
| **8** | `974` | `96.81%` | `96.71%` | `32` |
| **9** | `1009` | `97.70%` | `96.63%` | `34` |

---

## 4. Candidate Ablation & Best Suite Selection Criteria

<p align="center">
  <img src="images/best_suite_criteria_matrix.png" alt="Candidate Ablation Matrix and Best Suite Criteria" width="100%" />
</p>

### Multi-Objective "Best Suite" Selection Criteria

**Configuration E (`tau = (0.9, 0.9, 0.7)`, Seed 789)** paired with the **Zero-DSP Ping-Pong FPGA Architecture** was selected as the production deployment suite because it satisfies every ML and hardware gate simultaneously:

1. **Peak Validation Accuracy (`>= 99.50%`)**: Achieved `99.66%` (`0.816` val loss) — highest across Configs `A–E`.
2. **Bit-Exact Integer Superiority (`>= 97.55%`)**: `97.69%` pure integer `t10k` accuracy (`99.92%` prediction agreement with FP32 QAT `97.74%`), beating the original unquantized FP32 baseline (`97.55%`).
3. **High Hidden-Layer Sparsity (`>= 55.0%`)**: `57.85%` (`135,810 / 234,752`) zero weights (`58.05%` L1, `57.30%` L2, `40.63%` L3).
4. **Seed Reproducibility (`std <= 0.10%`)**: `99.59 ± 0.08%` val accuracy and `57.83 ± 0.03%` sparsity across seeds `123, 456, 789`.
5. **Zero Accumulator Overflow**: Observed maxima (`L1: [-26,575, +21,105]`, `L2: [-1,757, +2,445]`, `L3: [-3,477, +3,319]`) remain well inside `19b / 17b / 16b` RTL datapaths.
6. **Zero-DSP iCE40 Fit (`<= 75%` LCs, `0` DSPs)**: Packed 8 weights/word into `4/4` `SB_SPRAM256KA`, `8/30` EBRs, `3,219/5,280` LCs (`60%`), and `0/8` DSPs.
7. **Timing Closure Margin (`>= 12 MHz`)**: `20.24 MHz` `icetime` (`22.07 MHz` `nextpnr`) on the `12 MHz` internal HFOSC clock.

---

## 5. Layer Sparsity, Accumulator Ranges & Silicon Summary

<p align="center">
  <img src="images/qat_training_and_sparsity.png" alt="QAT Training & Sparsity Telemetry" width="100%" />
</p>

| Layer | Shape | Q31 Multiplier | Clipping Scale (`100.0%`) | Observed Acc Bounds | RTL Budget | Packed SPRAM |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **Layer 1** | `784 → 256` | `25947218` | `0.003922 → 0.324563` | `[-26,575, +21,105]` (`16b`) | `19-bit` | `50,176 B` (`4 × 6,272 w`) |
| **Layer 2** | `256 → 128` | `223607021` | `0.324563 → 3.117047` | `[-1,757, +2,445]` (`13b`) | `17-bit` | `8,192 B` (`4 × 1,024 w`) |
| **Layer 3** | `128 → 10` | Bypass (`raw`) | Raw signed logits | `[-3,477, +3,319]` (`13b`) | `16-bit` | `320 B` (`1 × 160 w`) |

All fixed-point `.hex` bank images and INT32 bias vectors inside [`notebooks/exports/`](../notebooks/exports/) can be regenerated cleanly from `.npy` exports with [`convert_exports.py`](../convert_exports.py).
