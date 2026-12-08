# SoC & Microarchitecture Reference

<p align="center">
  <img src="images/system_architecture.png" alt="TNN_MAC System Architecture" width="100%" />
</p>

## 1. Design Philosophy

`TNN_MAC` executes an entire **3-layer Ternary Neural Network (`784 -> 256 -> 128 -> 10`)** on a resource-constrained **Lattice iCE40 UP5K-SG48** FPGA without instantiating a single DSP multiplier block (`SB_MAC16 = 0/8`).

By packing weights to **2 bits per weight** (`00 = 0`, `01 = +1`, `10 = -1`) inside all four **hardened single-port RAMs (`SB_SPRAM256KA`, `128 KB`)**, buffering signed INT32 biases and 8-bit activations in **8 EBR blocks (`SB_RAM40_4K`)**, and time-multiplexing a single unified MAC + shift-add Q31 requantizer across Layers 1, 2, and 3, the complete end-to-end SoC achieves higher clock margin (`20.24 MHz icetime`, `22.07 MHz nextpnr` vs `12 MHz` target) while using **29% fewer LUTs** and **55% fewer BRAMs** than the earlier single-layer Stage-11C baseline.

---

## 2. Autonomous Layer Sequencer (`tnn_layer_sequencer`)

Once triggered via UART `CMD 0x05` or a rising edge on physical pin `44` (`start`), `tnn_layer_sequencer` walks autonomously through all three layers without host polling:

```mermaid
stateDiagram-v2
    [*] --> ST_IDLE
    ST_IDLE --> ST_L1_CFG : start_combined (UART 0x05 OR ext start)
    ST_L1_CFG --> ST_L1_RUN : layer=L1, fan_in=784, words=98, M1=25947218
    ST_L1_RUN --> ST_L2_CFG : 256 neurons written to Buffer B
    ST_L2_CFG --> ST_L2_RUN : layer=L2, fan_in=256, words=32, M2=223607021
    ST_L2_RUN --> ST_L3_CFG : 128 neurons written to Buffer A
    ST_L3_CFG --> ST_L3_RUN : layer=L3, fan_in=128, words=16, requant_en=0
    ST_L3_RUN --> ST_L3_DONE : 10 logits captured + compared
    ST_L3_DONE --> ST_IDLE : pulse l3_done -> trigger CMD 0x84 TX
```

### Per-Layer Hardware Configuration

| Stage | Topology | Words / Neuron | SPRAM Base Addr | Bias Base (`512x32`) | Acc Width (`MAX_ACC_W=19`) | Q31 Multiplier (`>> 31`) | Activation Read -> Write |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Layer 1 (`L1`)** | `784 -> 256` | `98` | `0` (`0x0000`) | `0 .. 255` | `19-bit` | `25947218` | `Buf A` -> `Buf B` |
| **Layer 2 (`L2`)** | `256 -> 128` | `32` | `6272` (`0x1880`) | `256 .. 383` | `17-bit` | `223607021` | `Buf B` -> `Buf A` |
| **Layer 3 (`L3`)** | `128 -> 10` | `16` | `7296` (`0x1C80`) | `384 .. 393` | `16-bit` | Disabled (`raw INT19`) | `Buf A` -> `Argmax + Score RAM` |

---

## 3. On-Chip Memory Organization & Ping-Pong Datapath

<p align="center">
  <img src="images/memory_and_datapath.png" alt="Memory Layout and Datapath" width="100%" />
</p>

### 3.1 Ternary Weight Memory (`tnn_unified_weight_memory`)

- Backed by **`4 x SB_SPRAM256KA`** (`4 x 16,384 x 16-bit = 128 KB`).
- Each 16-bit word stores **8 ternary weights** (`2 bits` each, LSB-first `w0` in bits `[1:0]` through `w7` in bits `[15:14]`):
  - `2'b00` -> `0`
  - `2'b01` -> `+1`
  - `2'b10` -> `-1`
  - `2'b11` -> reserved / invalid (asserts sticky `invalid_weight_seen`, bit 6 of `hw_status_flags`).
- Bank distribution per layer:
  - **L1 (`256` neurons)**: `64` neurons per bank across Banks `0..3` (`64 x 98 = 6,272` words/bank). Addressing uses shift-and-add `(neuron_idx << 6) + (neuron_idx << 5) + (neuron_idx << 1) + word_idx`.
  - **L2 (`128` neurons)**: `32` neurons per bank across Banks `0..3` (`32 x 32 = 1,024` words/bank), starting at `6272`.
  - **L3 (`10` neurons)**: `10` neurons in **Bank 0** (`10 x 16 = 160` words), starting at `7296` (`total Bank 0 used = 7,456 / 16,384` words, **~45.5% full**).

### 3.2 Unified Bias EBR (`tnn_unified_bias_memory`)

- Synchronous `512 x 32-bit` memory (`4 x SB_RAM40_4K` blocks) holding signed 32-bit INT32 biases:
  - `0 .. 255`: L1 biases (`256`)
  - `256 .. 383`: L2 biases (`128`)
  - `384 .. 393`: L3 biases (`10`)

### 3.3 Ping-Pong Activation EBRs (`tnn_activation_pingpong` & `tnn_activation_source_multi`)

- **Buffer A (`784 x 8-bit`)**: Written by `tnn_activation_load_controller` (`CMD 0x06`) when `engine_busy == 0`, and overwritten by Layer 2 outputs (`0..127`) when `engine_busy == 1`. Read during **L1** and **L3**.
- **Buffer B (`256 x 8-bit`)**: Written by Layer 1 ReLU/UINT8 outputs (`0..255`). Read during **L2** (`use_buffer_b = (layer_sel == L2)`).

---

## 4. Multiplierless Compute Core

### `ternary_mac`
Pre-loads `bias` at the start of every neuron, then processes 1 activation-weight pair per valid cycle without multipliers:
```systemverilog
case (weight_code)
    2'b00: mac_term = '0;
    2'b01: mac_term = activation_ext;
    2'b10: mac_term = -activation_ext;
    2'b11: mac_term = '0; // flags invalid_weight_code
endcase
```

### `tnn_requant_unified` (18-Cycle Q31 Shift-Add ReLU)
Because `M_layer > 0`, negative or zero accumulators skip computation completely:
1. If `accumulator <= 0`: immediately clamp `output_activation <= 8'd0` and assert `done` in **1 cycle** (`L3` outputs bypass shift-add directly).
2. If `accumulator > 0`: pre-load `prod_acc <= 46'd1073741824` (`1 << 30` rounding offset) and execute an **18-cycle shift-and-add** over `accumulator[17:0]`.
3. Saturate in `ST_SAT`: `output = |prod_acc[45:39] ? 8'hFF : prod_acc[38:31]`.

---

## 5. Streaming Classification & Result Egress

- **`tnn_argmax`**: Compares each signed `19-bit` Layer 3 score against the running maximum as soon as `l3_score_valid` pulses (no storage wait loop), emitting `predicted_digit` (`0..9`) on `l3_done`.
- **`tnn_result_uart_final`**: Stores the 10 saturated `INT16` class scores into a `16 x 16` synchronous EBR (`score_mem`, 1 `SB_RAM40_4K`), latches `predicted_digit` + sticky `hw_status_flags`, computes `CRC-16/CCITT-FALSE` byte-by-byte as the packet transmits, and streams the fixed **29-byte `CMD 0x84`** frame via `uart_tx`.

---

## 6. Resource Utilization Comparison (iCE40 UP5K-SG48)

| Resource | Stage-11C L1-Only Baseline (`board/BASELINE_REPORT.md`) | Full L1->L2->L3 + Argmax SoC (`build/tnn_multi_layer_board_top`) | Delta |
| :--- | :---: | :---: | :---: |
| **Logic Cells (`ICESTORM_LC`)** | `4,541 / 5,280` (`86%`) | **`3,219 / 5,280` (`60%`)** | **-29.1% LCs** |
| **EBR BRAMs (`ICESTORM_RAM`)** | `18 / 30` (`60%`) | **`8 / 30` (`26%`)** | **-55.6% BRAM** |
| **SPRAM (`ICESTORM_SPRAM`)** | `4 / 4` (`100%`) | `4 / 4` (`100%`) | Shared across L1+L2+L3 |
| **DSP Slices (`ICESTORM_DSP`)** | `1 / 8` (`12.5%`) | **`0 / 8` (`0%`)** | Eliminated DSP dependency |
| **Static Timing (`icetime -c 12`)** | `11.46 MHz` (`87.24 ns`) | **`20.24 MHz` (`49.41 ns`, 23 levels)** | **+76.6% faster Fmax** |
| **`nextpnr-ice40` Fmax** | `12.61 MHz` | **`22.07 MHz`** | Comfortable `12 MHz` margin |
