# ============================================================================
# TNN MAC Accelerator - VSD Squadron FPGA Mini (Full L1 -> L2 -> L3 + Argmax)
# Target: Lattice iCE40UP5K-SG48ITR
#
# Build flow follows the board reference Makefile:
#   Yosys -> nextpnr-ice40 -> icetime -> icepack -> (optional) iceprog
#
# Run from the TNN_MAC project root:
#   make -f Makefile
#   make -f Makefile clean
#   make -f Makefile flash
# ============================================================================

# Project configuration
TOP             := tnn_multi_layer_board_top
PCF_FILE        := constraints/VSDSquadronFM.pcf
BOARD_FREQ      := 12
FPGA_VARIANT    := up5k
FPGA_PACKAGE    := sg48

# Serial terminal configuration (adjust DEVICE for your USB-UART adapter)
PICO_DEVICE     ?= /dev/ttyUSB0
BAUDS           ?= 115200

# Output directory and generated files
BUILD_DIR       := build
JSON_FILE       := $(BUILD_DIR)/$(TOP).json
ASC_FILE        := $(BUILD_DIR)/$(TOP).asc
BIN_FILE        := $(BUILD_DIR)/$(TOP).bin
TIMING_FILE     := $(BUILD_DIR)/$(TOP).timings

# Active synthesizable RTL only.
# Keep backup files, old stage snapshots, testbenches and simulation models
# out of this list.
RTL_FILES := \
	rtl/tnn_multi_layer_board_top.sv \
	rtl/tnn_multi_layer_accelerator_top.sv \
	rtl/tnn_unified_weight_memory.sv \
	rtl/tnn_serial_engine.sv \
	rtl/tnn_neuron_minimal.sv \
	rtl/tnn_requant_unified.sv \
	rtl/tnn_unified_bias_memory.sv \
	rtl/tnn_activation_pingpong.sv \
	rtl/tnn_activation_source_multi.sv \
	rtl/tnn_layer_sequencer.sv \
	rtl/tnn_argmax.sv \
	rtl/tnn_result_uart_final.sv \
	rtl/tnn_start_controller.sv \
	rtl/ternary_mac.sv \
	rtl/tnn_weight_load_controller.sv \
	rtl/tnn_bias_load_controller.sv \
	rtl/tnn_activation_load_controller.sv \
	rtl/uart_rx.sv \
	rtl/uart_tx.sv \
	rtl/uart_packet_decoder.sv \
	rtl/ternary_weight_bank.sv

.PHONY: all build synth pnr timing bitstream flash terminal clean check-tools

all: build

build: check-tools $(BIN_FILE)

# Stage 1: RTL synthesis to iCE40 JSON.
synth: check-tools $(JSON_FILE)

$(JSON_FILE): $(RTL_FILES)
	@mkdir -p $(BUILD_DIR)
	yosys -q -p 'read_verilog -sv $(RTL_FILES); synth_ice40 -dsp -top $(TOP); delete t:$$scopeinfo; check; stat; write_json $@'

# Stage 2: Place and route using the board PCF.
pnr: $(ASC_FILE)

$(ASC_FILE): $(JSON_FILE) $(PCF_FILE)
	nextpnr-ice40 --force \
		--json $(JSON_FILE) \
		--pcf $(PCF_FILE) \
		--asc $@ \
		--freq $(BOARD_FREQ) \
		--$(FPGA_VARIANT) \
		--package $(FPGA_PACKAGE) \
		--opt-timing

# Stage 3: Timing analysis using the routed ASC.
timing: $(TIMING_FILE)

$(TIMING_FILE): $(ASC_FILE) $(PCF_FILE)
	icetime -p $(PCF_FILE) \
		-P $(FPGA_PACKAGE) \
		-r $@ \
		-d $(FPGA_VARIANT) \
		-t $(ASC_FILE)

# Stage 4: Pack ASC into the FPGA configuration bitstream.
bitstream: $(BIN_FILE)

$(BIN_FILE): $(TIMING_FILE)
	icepack -s $(ASC_FILE) $@

# Optional Stage 5: Program the connected FPGA.
# Check that PICO_DEVICE / programmer connection is correct before running.
flash: $(BIN_FILE)
	iceprog $(BIN_FILE)

terminal:
	sudo picocom -b $(BAUDS) $(PICO_DEVICE) \
		--imap lfcrlf,crcrlf \
		--omap delbs,crlf \
		--send-cmd "ascii-xfr -s -l 30 -n"

check-tools:
	@command -v yosys >/dev/null || { echo "ERROR: yosys not found"; exit 1; }
	@command -v nextpnr-ice40 >/dev/null || { echo "ERROR: nextpnr-ice40 not found"; exit 1; }
	@command -v icetime >/dev/null || { echo "ERROR: icetime not found"; exit 1; }
	@command -v icepack >/dev/null || { echo "ERROR: icepack not found"; exit 1; }

clean:
	rm -f $(JSON_FILE) $(ASC_FILE) $(BIN_FILE) $(TIMING_FILE)
