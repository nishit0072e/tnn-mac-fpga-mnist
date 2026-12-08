# Hardware Setup, Pinout & Studio Guide

## 1. Board & Pin Constraints (`constraints/VSDSquadronFM.pcf`)

Target board: **VSD Squadron FPGA Mini** (**Lattice iCE40UP5K-SG48ITR**), driven by the internal **12 MHz `SB_HFOSC`** oscillator (`CLKHF_DIV = "0b10"`).

| Signal | Direction | FPGA Package Pin | Connection / Notes |
| :--- | :---: | :---: | :--- |
| `uart_rx_pin` | Input | **Pin 46** | Connect to **FT232RL TX** (3.3 V LVCMOS) |
| `uart_tx_pin` | Output | **Pin 45** | Connect to **FT232RL RX** (3.3 V LVCMOS) |
| `rst` | Input | **Pin 47** | **Active-HIGH** reset. **MUST connect to GND during normal operation!** |
| `start` | Input | **Pin 44** | Optional physical start trigger (2-FF synced + rising-edge detected) |
| `led_red` | Output | **Pin 39** | On-board Red LED via `SB_RGBA_DRV` (`RGB0`) |
| `led_blue` | Output | **Pin 40** | On-board Blue LED via `SB_RGBA_DRV` (`RGB1`) |
| `led_green` | Output | **Pin 41** | On-board Green LED via `SB_RGBA_DRV` (`RGB2`) |

> **Important Grounding & Reset Warning**
> Always connect a **common GND** between the FT232RL adapter and the FPGA board, and tie **Pin 47 (`rst`) to GND** (or hold low via button/switch). Leaving Pin 47 floating on iCE40 inputs can keep `rst_sync2` asserted high and lock the on-board Red LED ON, preventing UART packets from being processed.

---

## 2. On-Board RGB LED Diagnostics (`SB_RGBA_DRV`)

Hardware LED logic is driven inside [`tnn_multi_layer_board_top.sv`](../rtl/tnn_multi_layer_board_top.sv):

| LED Color / Behavior | Hardware Condition | Meaning |
| :--- | :--- | :--- |
| **Solid Red** | `por_done & rst_sync2` | **Pin 47 (`rst`) is HIGH.** Tie Pin 47 to `GND` to release reset! |
| **Brief Blue Blink (~175 ms)** | `!boot_blink_done` after `por_done` | Normal power-on boot pulse (`21'h1F_FFFF` clocks @ `12 MHz`). |
| **Blue Pulse (~87 ms)** | `active_status \| *_packet_accepted` | Active UART upload (`0x02`/`0x03`/`0x06`) or neural network MAC execution. |
| **Solid Green** | `done_latched` (`result_stream_done`) | Inference finished and `CMD 0x84` transmitted. Clears on next upload/start. |
| **Red Latches (with or without Green)** | `\|hw_status_flags` | A sticky UART/protocol/weight error occurred (`CMD 0x84` reports exact bits). |

---

## 3. Building & Flashing the Bitstream

Inside a Yosys / Icestorm / nextpnr environment (or WSL with OSS CAD Suite):

```bash
# Full clean build: synth -> place & route -> timing check -> bitstream
make clean && make build

# Flash VSD Squadron FPGA Mini (FTDI SPI flasher via iceprog)
make flash
```

Pre-built verified outputs (`tnn_multi_layer_board_top.bin`, `.asc`, `.json`, `.timings`) are already committed in [`build/`](../build/).

---

## 4. Running the Host GUI & Live Neural Network Visualizer

### Installation

```bash
python -m venv .venv
# Windows PowerShell: .\.venv\Scripts\Activate.ps1
# Linux / macOS:      source .venv/bin/activate
pip install pyserial pillow numpy
```

*(For re-running quantization notebooks, see full environment dependencies in [`requirements.txt`](../requirements.txt).)*

### Launch

```bash
python gui/tnn_mac_gui.py
```

### Workflow Inside the GUI

1. **Connect UART**: Select your FT232RL COM port (`115200 baud, 8-N-1`) and click **Connect**.
2. **Load Trained Model**: Click **Load weights + biases** pointing at [`notebooks/exports/`](../notebooks/exports/).
   - Uploads `L1/L2/L3` weights via `CMD 0x02` (`L1 @ 0`, `L2 @ 6272`, `L3 @ 7296`) and `394` INT32 biases via `CMD 0x03`.
   - Also primes `HardwareMirrorModel`, activating the **Neural Network Working Visualization** (`IN 784 -> L1 256 -> L2 128 -> L3 10 -> Argmax`).
3. **Draw & Preview Input Digit**: Draw thick, centered strokes matching classic MNIST digits (the canvas runs `20x20` bounding-box LANCZOS scaling + Gaussian smoothing + center-of-mass placement inside `28x28`).
4. **Run Inference**: Click **3. Run Inference (START)** (or step manually with `Upload activations`, `Arm receiver`, `START`).
   - Sends 13 `CMD 0x06` packets (`784` UINT8 pixels) + `CMD 0x05` start pulse.
   - Displays FPGA `Predicted Digit`, `10 INT16 Class Scores`, `hw_status_flags`, round-trip latency, and synchronizes the live visualization's **Input Pane** (heatmap + row profile), **Coarsened Ternary Network Graph** (`+1` teal / `-1` amber), and **Output Pane** (live FPGA `CMD 0x84` logit bars).

> **Note on Hand-Drawn Mouse Digits vs Raw MNIST Benchmark**
> On standard 10,000-image `t10k` MNIST test set evaluation, the exported `Seed-789` integer model achieves **97.69% accuracy bit-exact with FPGA RTL**. Thin or off-style mouse strokes with heavy `GaussianBlur(1.2)` can occasionally drift visually from native `t10k` handwriting strokes because the quantized MLP was trained on clean raw MNIST without geometric/stroke augmentations.
