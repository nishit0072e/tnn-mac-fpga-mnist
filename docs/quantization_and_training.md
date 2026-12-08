# Quantization-Aware Training (QAT) & Hardware Export

<p align="center">
  <img src="images/qat_training_and_sparsity.png" alt="QAT Training & Sparsity Telemetry" width="100%" />
</p>

## 1. Notebook Pipeline Overview

All training experiments, threshold ablations, fixed-point validation, and FPGA hex/binary export generation live sequentially in [`notebooks/`](../notebooks/):

| Notebook | Stage | Purpose |
| :--- | :--- | :--- |
| [`01_mnist_exploration.ipynb`](../notebooks/01_mnist_exploration.ipynb) | Data Audit | MNIST distribution inspection and preprocessing analysis |
| [`02_fp32_baseline.ipynb`](../notebooks/02_fp32_baseline.ipynb) | Reference Model | Unquantized FP32 `784-256-128-10` MLP baseline (`mnist_fp32_baseline.pth`) |
| [`03_ternary_quantization.ipynb`](../notebooks/03_ternary_quantization.ipynb) | PTQ Exploration | Post-training ternary rounding baseline analysis |
| [`04_ternary_qat.ipynb`](../notebooks/04_ternary_qat.ipynb) | Uniform QAT | Straight-Through Estimator (STE) ternary QAT across uniform thresholds |
| [`05_qat_analysis.ipynb`](../notebooks/05_qat_analysis.ipynb) | Telemetry & Sensitivity | Sparsity, accumulator range (`19b/17b/16b`), and activation clipping audit |
| [`06_layer_adaptive_qat.ipynb`](../notebooks/06_layer_adaptive_qat.ipynb) | Adaptive QAT | Per-layer threshold tuning (`Config A` vs `D` vs `E`) + multi-seed robustness |
| [`07_fixed_point_inference.ipynb`](../notebooks/07_fixed_point_inference.ipynb) | Bit-Exact Export | Q31 integer requantization verification and generation of [`notebooks/exports/`](../notebooks/exports/) |

---

## 2. Layer-Adaptive Ternary Threshold Study

Instead of forcing one global ternary threshold factor `tau` onto every layer, [`06_layer_adaptive_qat.ipynb`](../notebooks/06_layer_adaptive_qat.ipynb) evaluated per-layer thresholds `(tau_1, tau_2, tau_3)`:

| Configuration | Layer Thresholds `(L1, L2, L3)` | Best Val Accuracy | Best Val Loss | 3-Seed Mean +/- Std Val Acc (`123, 456, 789`) |
| :--- | :---: | :---: | :---: | :---: |
| **A - Uniform** | `(0.7, 0.7, 0.7)` | `99.50%` | `1.335` | `99.56% +/- 0.10%` |
| **D - Lower Hidden** | `(0.5, 0.5, 0.7)` | `99.30%` | `3.645` | — |
| **E - Higher Hidden (Selected)** | **`(0.9, 0.9, 0.7)`** | **`99.66%`** | **`0.816`** | **`99.59% +/- 0.08%`** |

### Why Config E (`0.9, 0.9, 0.7`) Won
Increasing pruning thresholds specifically on the wide hidden layers (`L1` and `L2`) pushed validation accuracy higher (`99.66%` val, **`97.77%` full test evaluation** in `configuration_E_final_evaluation.csv`) while eliminating redundant connections: **57.85%** of all 234,752 parameters in the exported `Seed-789` network became exact ternary zeros (`00`).

---

## 3. Exported Model Specifications (`Seed 789`, Config E)

### 3.1 Ternary Weight Sparsity (`notebooks/exports/export_summary.json`)

| Layer | Shape `(Out x In)` | Total Weights | Zero (`00`) | Positive (`01`: `+1`) | Negative (`10`: `-1`) | Sparsity | Packed Size |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Layer 1** | `256 x 784` | `200,704` | `116,513` | `39,742` | `44,449` | `58.05%` | `50,176 B` (`4 x 6,272 w`) |
| **Layer 2** | `128 x 256` | `32,768` | `18,777` | `8,072` | `5,919` | `57.30%` | `8,192 B` (`4 x 1,024 w`) |
| **Layer 3** | `10 x 128` | `1,280` | `520` | `322` | `438` | `40.63%` | `320 B` (`1 x 160 w`) |
| **Total** | **`784-256-128-10`** | **`234,752`** | **`135,810`** | **`48,136`** | **`50,806`** | **`57.85%`** | **`58,688 B`** |

### 3.2 Fixed-Point Scaling & Accumulator Budget (`notebooks/results/`)

| Parameter | Layer 1 | Layer 2 | Layer 3 |
| :--- | :---: | :---: | :---: |
| **Input Scale** | `1 / 255` (`0.003921569`) | `0.324562910` | `3.117046761` |
| **Output Scale** | `0.324562910` (`relu1 max = 82.76`) | `3.117046761` (`relu2 max = 794.85`) | Unscaled raw logits |
| **Q31 Multiplier (`>> 31`)** | `25947218` | `223607021` | None (`requant_en = 0`) |
| **Bias Range (`INT32`)** | `[-36, +46]` | `[0, +1]` | `[0, 0]` |
| **Observed Acc Range** | `[-26,575, +21,105]` (`16b`) | `[-1,757, +2,445]` (`13b`) | `[-3,477, +3,319]` (`13b`) |
| **RTL Bit Budget** | **`19-bit` signed** | **`17-bit` signed** | **`16-bit` signed** |

> All fixed-point scale conversions and bank packing hex files (`layer1_bank0..3.hex`, `layer2_bank0..3.hex`, `layer3_bank0.hex`, `layer*_biases.hex`) can be regenerated from `.npy` exports with [`convert_exports.py`](../convert_exports.py).
