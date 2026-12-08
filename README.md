<div align="center">

# TNN_MAC — Full 3-Layer Ternary Neural Network SoC on iCE40 UP5K

**End-to-End MNIST Digit Classifier (`784 → 256 → 128 → 10`) running completely Multiplierless (`0 DSPs`) on the VSD Squadron FPGA Mini with a Live Neural Network Studio**

[![Target FPGA](https://img.shields.io/badge/FPGA-Lattice%20iCE40UP5K--SG48-0ea5e9?style=for-the-badge)](board/VSDSquadronFM_datasheet.pdf)
[![DSP Usage](https://img.shields.io/badge/DSP%20Slices-0%20%2F%208%20(Zero%20DSPs)-10b981?style=for-the-badge)](docs/architecture.md)
[![LUT Utilization](https://img.shields.io/badge/Logic%20Cells-3%2C219%20%2F%205%2C280%20(60%25)-6366f1?style=for-the-badge)](docs/architecture.md#6-resource-utilization-comparison-ice40-up5k-sg48)
[![QAT Accuracy](https://img.shields.io/badge/MNIST%20QAT-99.66%25%20Val%20%7C%2097.69%25%20INT-14b8a6?style=for-the-badge)](docs/quantization_and_training.md)
[![Weight Sparsity](https://img.shields.io/badge/Ternary%20Sparsity-57.85%25%20Zeros-f59e0b?style=for-the-badge)](docs/quantization_and_training.md)
[![License](https://img.shields.io/badge/License-MIT-slate?style=for-the-badge)](LICENSE)

<br/>

[Architecture](docs/architecture.md) • [Memory & Datapath](docs/architecture.md#3-on-chip-memory-organization--ping-pong-datapath) • [UART Protocol](docs/uart_protocol.md) • [Training, Histograms & Criteria](docs/quantization_and_training.md) • [Hardware Setup](docs/hardware_setup.md)

</div>

---

<p align="center">
  <img src="docs/images/system_architecture.png" alt="TNN_MAC End-to-End System Architecture" width="100%" />
</p>

## Key Highlights

| Dimension | Implementation in `TNN_MAC` |
| :--- | :--- |
| **Network Topology** | `784 → 256 (ReLU) → 128 (ReLU) → 10 (Argmax)` (`234,752` ternary weights, `394` signed INT32 biases) |
| **Zero-DSP Ternary MAC** | `ternary_mac` replaces multiplication with conditional `{0, +x, -x}` add/subtract (`2'b00 / 2'b01 / 2'b10`) |
| **8× Compressed Weight Storage** | Packs `8 × 2-bit` weights per `16-bit` word across all `4 × SB_SPRAM256KA` (`128 KB` hardened SPRAM) |
| **Multiplierless Q31 Requantizer** | `tnn_requant_unified` uses an **18-cycle shift-and-add** (`L1: 25947218`, `L2: 223607021`, `>> 31`) + 1-cycle negative ReLU early-exit |
| **Ping-Pong Activation EBRs** | Alternating EBR buffers (`Buf A: 784×8`, `Buf B: 256×8`) stream `L1 → L2 → L3` autonomously via `tnn_layer_sequencer` |
| **Silicon Footprint & Timing** | **`3,219 / 5,280` LCs (`60%`)**, **`8 / 30` EBRs (`26%`)**, **`4 / 4` SPRAMs**, **`0 / 8` DSPs**, **`20.24 MHz`** `icetime` (`PASS @ 12 MHz`) |
| **Model & QAT Performance** | **Config E (`0.9, 0.9, 0.7`, Seed 789)**: `99.66%` Val, `97.77%` QAT Test, **`97.69%` bit-exact INT (`9,769/10,000`)**, `57.85%` sparsity |
| **Framed UART & Live GUI** | `115200 8-N-1`, `CRC-16/CCITT-FALSE`, `CMD 0x84` (`29 B`) + [`gui/tnn_mac_gui.py`](gui/tnn_mac_gui.py) live `IN→L1→L2→OUT` visualizer |

---

## End-to-End Inference Flow

```mermaid
flowchart LR
    A["Host Canvas<br/>196x196 Draw"] --> B["MNIST Preprocess<br/>20x20 CoM in 28x28 UINT8"]
    B -->|13x CMD 0x06 + CRC16| C["uart_rx +<br/>uart_packet_decoder"]
    C -->|784 UINT8 Pixels| D["Ping-Pong Buf A<br/>(EBR 784x8)"]
    E["One-Time Upload<br/>CMD 0x02 Weights / 0x03 Biases"] --> F["4x SB_SPRAM256KA<br/>+ 512x32 Bias EBR"]
    G["CMD 0x05 START<br/>or Pin 44 Edge"] --> H["tnn_layer_sequencer<br/>L1 -> L2 -> L3"]
    D <-->|Ping-Pong A <-> B| I["tnn_serial_engine<br/>ternary_mac + Q31 Shift-Add"]
    F --> I
    H --> I
    I -->|10 Raw INT19 Logits| J["tnn_argmax<br/>Streaming Max"]
    J --> K["tnn_result_uart_final<br/>29B CMD 0x84 Response"]
    K -->|Pin 45 TX @ 115200| L["Host GUI Studio<br/>Digit + Logit Bars + Live Graph"]
```

---

## Visual Architecture & ML Optimization Gallery

### 1. Unified Memory Packing & 3-Layer Ping-Pong Datapath

Four `SB_SPRAM256KA` banks store **all three layers simultaneously** (`L1 @ 0..6271`, `L2 @ 6272..7295`, `L3 @ 7296..7455` in Bank 0), leaving over half of SPRAM capacity free while eliminating off-chip weight traffic during inference.

<p align="center">
  <img src="docs/images/memory_and_datapath.png" alt="Unified Memory Packing and 3-Layer Compute Pipeline" width="100%" />
</p>

→ Deep dive: [**SoC & Microarchitecture Reference**](docs/architecture.md)

---

### 2. Framed Bidirectional UART Protocol (`CRC-16/CCITT-FALSE`)

Host commands (`CMD 0x02` weights, `CMD 0x03` biases, `CMD 0x06` pixels, `CMD 0x05` start) and FPGA telemetry (`CMD 0x84`, `29 B` with class logits + sticky `hw_status_flags`) share a bounded `64 B` max-payload packet envelope protected by `CRC-16/CCITT-FALSE` (`0x1021`).

<p align="center">
  <img src="docs/images/uart_protocol_frames.png" alt="UART Packet Format and Status Register" width="100%" />
</p>

→ Deep dive: [**UART Protocol Specification**](docs/uart_protocol.md)

---

### 3. Model Training Convergence & 7-Stage Optimization Iterations

Tracks training/validation cross-entropy loss (`Config A–E`), multi-seed reproducibility (`Seeds 123, 456, 789`), the `+8.1%` accuracy recovery from PTQ (`tau=0.25..1.25`) to Adaptive STE QAT, and the silicon LUT/BRAM/DSP co-design trajectory.

<p align="center">
  <img src="docs/images/model_training_optimization.png" alt="Model Training Convergence and Optimization Iterations" width="100%" />
</p>

---

### 4. Weight Threshold Histograms & Hardware Activation Distributions

Compares `FP32 Baseline` vs `Config-E Seed-789` latent weight histograms with explicit `±Delta` dead-zones (`tau = (0.9, 0.9, 0.7)` pruning **57.85%** of weights) alongside full `10,000`-image `t10k` UINT8 hardware activation distributions confirming **0.00% saturation clipping**.

<p align="center">
  <img src="docs/images/distributions_and_histograms.png" alt="Weight and Activation Histograms" width="100%" />
</p>

---

### 5. Classification Confusion Matrix & Learned Ternary Weight Heatmaps

Displays the full **`10 × 10` bit-exact FPGA integer confusion matrix (`97.69% = 9,769 / 10,000`)** alongside sampled **Layer-1 `28 × 28` ternary receptive fields** and the complete **Layer-3 `10 × 128` output classifier weight matrix**.

<p align="center">
  <img src="docs/images/heatmaps_and_confusion_matrix.png" alt="Confusion Matrix and Ternary Weight Heatmaps" width="100%" />
</p>

---

### 6. Candidate Ablation Matrix & Best Suite Selection Criteria

Summarizes how **Config E (`0.9, 0.9, 0.7`, Seed 789)** and the **Unified 0-DSP SoC** passed all seven production acceptance gates covering accuracy, sparsity, multi-seed variance, zero accumulator overflow, silicon footprint, and `12 MHz` timing margin.

<p align="center">
  <img src="docs/images/best_suite_criteria_matrix.png" alt="Candidate Ablation Matrix and Best Suite Selection Criteria" width="100%" />
</p>

<p align="center">
  <img src="docs/images/qat_training_and_sparsity.png" alt="QAT Validation Curves, Sparsity Breakdown, Accumulator Bounds, and FPGA Utilization" width="100%" />
</p>

→ Full metrics & tables: [**QAT, Histograms, Heatmaps & Selection Report**](docs/quantization_and_training.md)

---

## Hardware Wiring & LED Diagnostics (`VSD Squadron FPGA Mini`)

<details open>
<summary><strong>Pin Constraints (<code>constraints/VSDSquadronFM.pcf</code>) &amp; Status LED Guide</strong></summary>

| Pin | Signal | Connection | Notes |
| :---: | :--- | :--- | :--- |
| **46** | `uart_rx_pin` | **FT232RL TX** | `115200 8-N-1`, 3.3 V logic |
| **45** | `uart_tx_pin` | **FT232RL RX** | Streams `29 B` `CMD 0x84` response |
| **47** | `rst` | **Tie to `GND` to run** | **Active-HIGH reset** — leaving Pin 47 floating/HIGH holds the SoC in reset and keeps the Red LED ON |
| **44** | `start` | Optional physical trigger | Rising-edge synced; OR'd with UART `CMD 0x05` |
| **39 / 40 / 41** | `led_red` / `led_blue` / `led_green` | On-board `SB_RGBA_DRV` RGB LED | Boot blink (`~175 ms` Blue) → Active TX/MAC (`~87 ms` Blue) → Done (`Green`) → Error/Reset (`Red`) |

</details>

→ Full setup & troubleshooting: [**Hardware & Studio Setup Guide**](docs/hardware_setup.md)

---

## Quick Start

### 1. Build Bitstream & Flash FPGA (Yosys + nextpnr-ice40 + Icestorm)

```bash
make clean && make build    # Generates build/tnn_multi_layer_board_top.bin (~20.24 MHz icetime)
make flash                  # Programs VSD Squadron FPGA Mini flash via iceprog
```

### 2. Launch the Host Studio & Live Neural Network Visualizer

```bash
pip install pyserial pillow numpy
python gui/tnn_mac_gui.py
```

Inside the GUI:
1. Select the FT232RL `COM` port (`115200` baud) → **Connect**.
2. Click **Load weights + biases** targeting [`notebooks/exports/`](notebooks/exports/) (`L1/L2/L3` banks + `394` biases).
3. Draw a centered MNIST digit and click **3. Run Inference (START)** to observe FPGA `CMD 0x84` scores alongside the real-time `HardwareMirrorModel` layer visualizer.

### 3. Run All 5 RTL Simulation Testbenches (`iverilog` + `vvp`)

```bash
# Unit & UART Loader Verification
iverilog -g2012 -o /tmp/tb1.vvp rtl/tnn_weight_load_controller.sv sim/tb_tnn_weight_load_controller.sv && vvp /tmp/tb1.vvp
iverilog -g2012 -o /tmp/tb2.vvp rtl/tnn_bias_load_controller.sv sim/tb_tnn_bias_load_controller.sv && vvp /tmp/tb2.vvp
iverilog -g2012 -o /tmp/tb3.vvp rtl/uart_rx.sv rtl/uart_packet_decoder.sv rtl/tnn_weight_load_controller.sv sim/tb_uart_weight_load_e2e.sv && vvp /tmp/tb3.vvp

# Board POR/LED Diagnostic Simulation
iverilog -g2012 -o /tmp/tb4.vvp rtl/*.sv sim/ice40_spram256ka_model.sv sim/tb_tnn_board_top.sv && vvp /tmp/tb4.vvp

# Full 3-Layer UART Weights/Biases/Pixels -> L1 -> L2 -> L3 -> Argmax End-to-End Simulation
iverilog -g2012 -o /tmp/tb5.vvp $(ls rtl/*.sv | grep -v board_top) sim/ice40_spram256ka_model.sv sim/tb_tnn_full_l1_l2_l3_inference.sv && vvp /tmp/tb5.vvp
```

---

## Verification Summary

| Verification Suite | Scope | Verified Result |
| :--- | :--- | :--- |
| `sim/tb_tnn_weight_load_controller.sv` | `CMD 0x02` bank/address bounds & valid/reject paths | **PASSED** (`WEIGHT LOAD CONTROLLER TEST PASSED`) |
| `sim/tb_tnn_bias_load_controller.sv` | `CMD 0x03` INT32 little-endian assembly | **PASSED** (`STAGE 8A BIAS LOADER TEST PASSED`) |
| `sim/tb_uart_weight_load_e2e.sv` | `uart_rx` → CRC-16 decoder → weight loader + CRC error rejection | **PASSED** (`Writes=3 Accepted=1 Rejected=0 CRC_errors=1`) |
| `sim/tb_tnn_board_top.sv` | 64-cycle POR, boot Blue LED blink, external pin-47 `rst` Red override | **PASSED** (`BOARD TOP POR + LED DIAGNOSTIC TEST PASSED!`) |
| `sim/tb_tnn_full_l1_l2_l3_inference.sv` | Full `986` weight pkts + `27` bias pkts + `CMD 0x06` + `0x05` & pin-44 start + `CMD 0x84` | **PASSED (`2/2` images exact match, `hw_status=00`)** |
| Yosys / `nextpnr-ice40` / `icetime` (`build/`) | `up5k-sg48` @ `12 MHz` | **PASSED** (`3,219` LCs `60%`, `8` BRAM `26%`, `4` SPRAM, `0` DSP, `20.24 MHz icetime`) |

---

## Repository Structure

```text
tnn-mac-fpga-mnist/
├── board/                         # Board datasheet, pinout PDF, and Stage-11C baseline report
│   ├── BASELINE_REPORT.md         # Historical L1-only synthesis & timing comparison
│   ├── VSDSquadronFM_datasheet.pdf
│   └── VSDSquadronFM_pinout.pdf
├── build/                         # Pre-built bitstream & place-and-route reports (tnn_multi_layer_board_top.*)
├── constraints/
│   └── VSDSquadronFM.pcf          # Pin assignments for iCE40UP5K-SG48
├── docs/                          # Modular Markdown documentation & generated visuals
│   ├── images/                    # 8 high-res architecture, histogram, heatmap & QAT charts
│   ├── architecture.md
│   ├── hardware_setup.md
│   ├── quantization_and_training.md
│   └── uart_protocol.md
├── gui/
│   └── tnn_mac_gui.py             # Tkinter Host Studio + HardwareMirrorModel live visualizer
├── notebooks/                     # Reproducible PyTorch QAT pipeline (01..07), checkpoints, exports & CSVs
├── rtl/                           # 21 synthesizable SystemVerilog modules (tnn_multi_layer_board_top.sv top)
├── sim/                           # Behavioral SPRAM model & 5 Icarus Verilog verification testbenches
├── convert_exports.py             # Utility converting .npy exports to packed FPGA .hex banks & INT32 biases
├── Makefile                       # Yosys -> nextpnr-ice40 -> icetime -> icepack -> iceprog flow
├── requirements.txt               # Python studio & PyTorch notebook environment dependencies
└── LICENSE                        # MIT License
```

---

<div align="center">

**Maintained under the [MIT License](LICENSE) • Copyright © 2026 Nishit Bayen**

</div>
