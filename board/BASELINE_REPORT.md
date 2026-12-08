# BASELINE_REPORT.md — TNN_MAC Layer-1 Only Design

## Date
2025-12-07

## Purpose
Document the current working Layer-1 only baseline before any modifications for multi-layer support.

## RTL Files Used (Layer-1 Only)
```
rtl/tnn_fpga_board_top.sv
rtl/tnn_layer1_uart_accelerator_top.sv
rtl/tnn_result_uart.sv
rtl/layer1_four_lane.sv
rtl/layer1_four_lane_engine.sv
rtl/layer1_neuron_csd.sv
rtl/ternary_mac.sv
rtl/requant_relu_csd_roundopt.sv
rtl/ternary_weight_memory.sv
rtl/ternary_weight_bank.sv
rtl/tnn_bias_memory.sv
rtl/tnn_activation_memory.sv
rtl/tnn_activation_source.sv
rtl/tnn_activation_load_controller.sv
rtl/tnn_bias_load_controller.sv
rtl/tnn_weight_load_controller.sv
rtl/uart_rx.sv
rtl/uart_tx.sv
rtl/uart_packet_decoder.sv
rtl/requant_relu_csd_roundopt.sv
rtl/ternary_weight_memory.sv
rtl/ternary_weight_bank.sv
```

## Testbench
- `sim/tb_tnn_layer1_stage11c_uart_result_integration.sv`
- Simulation model: `sim/ice40_spram256ka_model.sv`

## Test Results (Stage 11C)
```
STAGE 11C SUMMARY
Activation packets accepted: 13/13
Activation packets rejected: 0
Input CRC errors             : 0
Output groups checked        : 64 (expected 64)
Accumulator checks           : 256 (expected 256)
Accumulator mismatches       : 0
Result stream done observed  : 1
Result packets decoded       : 64 (expected 64)
Result packet bytes checked  : 1728 (expected 1728)
TX accumulator checks        : 256 (expected 256)
TX output-byte checks        : 256 (expected 256)
TX mismatches                : 0
Result capture overflow      : 0
Invalid ternary code seen    : 0
-----------------------------------------------
STAGE 11C INTEGRATED UART RESULT VERIFICATION PASSED
```

## Synthesis (Yosys)
**Command:**
```bash
yosys -q -p 'read_verilog -sv rtl/tnn_fpga_board_top.sv rtl/tnn_layer1_uart_accelerator_top.sv rtl/tnn_result_uart.sv rtl/layer1_four_lane.sv rtl/layer1_four_lane_engine.sv rtl/layer1_neuron_csd.sv rtl/ternary_mac.sv rtl/requant_relu_csd_roundopt.sv rtl/ternary_weight_memory.sv rtl/ternary_weight_bank.sv rtl/tnn_bias_memory.sv rtl/tnn_activation_memory.sv rtl/tnn_activation_source.sv rtl/tnn_activation_load_controller.sv rtl/tnn_bias_load_controller.sv rtl/tnn_weight_load_controller.sv rtl/uart_rx.sv rtl/uart_tx.sv rtl/uart_packet_decoder.sv; synth_ice40 -dsp -top tnn_fpga_board_top -json build/tnn_fpga_board_top.json; check; stat'
```

**Resource Utilization (Layer-1 Only):**
| Resource | Used | Available | Utilization |
|----------|------|-----------|-------------|
| ICESTORM_LC | 4,541 | 5,280 | 86% |
| SB_LUT4 | 3,683 | 5,280 | 70% |
| SB_CARRY | 979 | - | - |
| SB_DFFESR | 1,005 | - | - |
| SB_RAM40_4K | 18 | 30 | 60% |
| SB_SPRAM256KA | 4 | 4 | 100% |
| SB_MAC16 | 1 | 8 | 12.5% |
| SB_HFOSC | 1 | 1 | 100% |
| SB_RGBA_DRV | 1 | 1 | 100% |

## Place & Route (nextpnr-ice40)
**Command:**
```bash
nextpnr-ice40 --json build/tnn_fpga_board_top.json --pcf constraints/VSDSquadronFM.pcf --asc build/tnn_fpga_board_top.asc --freq 12 --up5k --package sg48 --pcf-allow-unconstrained
```

**Timing:**
- **Max Frequency: 12.61 MHz** (PASS at 12.00 MHz)
- Max delay async → posedge clk: 21.73 ns
- Max delay posedge clk → async: 18.17 ns

## Timing Analysis (icetime)
```
Timing estimate: 87.24 ns (11.46 MHz)
```

## Test Files Used
- `notebooks/exports/layer1_100_activations.hex`
- `notebooks/exports/layer1_100_expected.hex`
- `notebooks/exports/layer1_all_biases.hex`
- `notebooks/exports/layer1_bank0.hex` through `layer1_bank3.hex`

## Top-Level Module
- `tnn_fpga_board_top` (wraps `tnn_layer1_uart_accelerator_top`)
- Target: `tnn_fpga_board_top`

## PCB Constraints (VSDSquadronFM.pcf)
```
set_io uart_rx_pin 46
set_io uart_tx_pin 45
set_io rst 47
set_io start 44
set_io led_red 39
set_io led_blue 40
set_io led_green 41
```

## Status
✅ **BASELINE VERIFIED** — Stage 11C test passes, synthesis passes, P&R passes timing at 12.61 MHz (target 12 MHz).

## Next Steps
This baseline is frozen. All future changes will be measured against this baseline.