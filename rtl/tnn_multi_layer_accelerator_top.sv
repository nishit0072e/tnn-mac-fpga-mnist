`timescale 1ns/1ps

module tnn_multi_layer_accelerator_top #(
    parameter integer USE_SPRAM = 1,
    parameter integer CLKS_PER_BIT = 104,
    parameter integer ENABLE_UART_ACTIVATIONS = 1,
    parameter integer MAX_FAN_IN = 784,
    parameter integer MAX_ACC_W = 19,
    parameter integer BIAS_W = 32
) (
    input  logic clk,
    input  logic rst,
    input  logic uart_rx_pin,

    input  logic start,
    output logic engine_busy,
    output logic engine_done,

    output logic output_valid,
    output logic [7:0] output_neuron,
    output logic invalid_weight_seen,

    output logic uart_framing_error,
    output logic packet_crc_error,
    output logic packet_length_error,

    output logic load_packet_accepted,
    output logic load_packet_rejected,
    output logic load_done,
    output logic load_busy,

    output logic bias_packet_accepted,
    output logic bias_packet_rejected,
    output logic bias_load_done,
    output logic bias_load_busy,

    output logic activation_packet_accepted,
    output logic activation_packet_rejected,
    output logic activation_load_done,
    output logic activation_load_busy,

    output logic uart_tx_pin,
    output logic result_stream_busy,
    output logic result_stream_done,
    output logic result_capture_overflow,
    output logic [7:0] hw_status_flags
);

    localparam [1:0] L2 = 2'd1;

    logic [7:0] rx_data;
    logic rx_valid;

    logic packet_valid;
    logic [7:0] packet_command;
    logic [15:0] packet_length;
    logic [7:0] payload_data;
    logic payload_valid;
    logic payload_ready;
    logic packet_done;
    logic framing_drop;

    logic weight_packet_valid;
    logic bias_packet_valid;
    logic activation_packet_valid;
    logic start_packet_valid;
    logic weight_payload_valid;
    logic bias_payload_valid;
    logic activation_payload_valid;
    logic start_payload_valid;
    logic weight_payload_ready;
    logic bias_payload_ready;
    logic activation_payload_ready;
    logic start_payload_ready;

    logic activation_wr_en;
    logic [9:0] activation_wr_addr;
    logic [7:0] activation_wr_data;
    logic activation_ready;
    logic [9:0] activation_index;
    logic [7:0] engine_activation;
    logic engine_activation_valid;
    logic activation_read_pending;

    logic mem_wr_en_a;
    logic [9:0] mem_wr_addr_a;
    logic [7:0] mem_wr_data_a;

    logic weight_wr_en;
    logic [1:0] weight_wr_bank;
    logic [13:0] weight_wr_addr;
    logic [15:0] weight_wr_data;

    logic bias_wr_en;
    logic [8:0] bias_wr_addr;
    logic [31:0] bias_wr_data;
    logic signed [BIAS_W-1:0] bias_values;
    logic bias_memory_valid;

    // Layer sequencer <-> serial engine signals
    logic [1:0]  layer_sel;
    logic [9:0]  fan_in;
    logic [6:0]  words_per_neuron;
    logic [8:0]  neurons;
    logic [8:0]  bias_base;
    logic [4:0]  acc_w;
    logic [31:0] requant_mult;
    logic        requant_en;

    logic        seq_engine_start;
    logic        seq_engine_done;
    logic signed [MAX_ACC_W-1:0] engine_accumulator;
    logic [7:0]  engine_output;

    logic        bias_req_engine;
    logic [8:0]  bias_addr_engine;

    // Inter-layer buffer writes
    logic        l1_wr_en_b, l2_wr_en_a;
    logic [7:0]  l1_wr_addr_b, l2_wr_addr_a;
    logic [7:0]  l1_wr_data_b, l2_wr_data_a;

    // Layer 3 streaming scores
    logic        l3_score_valid;
    logic [3:0]  l3_score_idx;
    logic signed [MAX_ACC_W-1:0] l3_score_val;
    logic        l3_done;

    // UART START command
    logic        start_pulse;
    logic        start_combined;

    // Argmax results
    logic        argmax_valid;
    logic [3:0]  predicted_digit;

    // Route packets
    assign weight_packet_valid     = packet_valid && (packet_command == 8'h02);
    assign bias_packet_valid       = packet_valid && (packet_command == 8'h03);
    assign start_packet_valid      = packet_valid && (packet_command == 8'h05);
    assign activation_packet_valid = packet_valid && (packet_command == 8'h06);

    assign weight_payload_valid     = payload_valid && (packet_command == 8'h02);
    assign bias_payload_valid       = payload_valid && (packet_command == 8'h03);
    assign start_payload_valid      = payload_valid && (packet_command == 8'h05);
    assign activation_payload_valid = payload_valid && (packet_command == 8'h06);

    always_comb begin
        case (packet_command)
            8'h02: payload_ready = weight_payload_ready;
            8'h03: payload_ready = bias_payload_ready;
            8'h05: payload_ready = start_payload_ready;
            8'h06: payload_ready = (ENABLE_UART_ACTIVATIONS != 0) ? activation_payload_ready : 1'b1;
            default: payload_ready = 1'b1;
        endcase
    end

    uart_rx #(.CLKS_PER_BIT(CLKS_PER_BIT)) uart_rx_inst (
        .clk(clk), .rst(rst), .rx(uart_rx_pin),
        .data_out(rx_data), .data_valid(rx_valid), .framing_error(uart_framing_error)
    );

    uart_packet_decoder #(.MAX_PAYLOAD_BYTES(64)) packet_decoder_inst (
        .clk(clk), .rst(rst), .rx_data(rx_data), .rx_valid(rx_valid),
        .packet_valid(packet_valid), .packet_command(packet_command),
        .packet_length(packet_length), .payload_data(payload_data),
        .payload_valid(payload_valid), .payload_ready(payload_ready),
        .packet_done(packet_done), .crc_error(packet_crc_error),
        .length_error(packet_length_error), .framing_drop(framing_drop)
    );

    tnn_weight_load_controller #(
        .BANK_DEPTH_WORDS(7456)
    ) weight_loader_inst (
        .clk(clk), .rst(rst), .packet_valid(weight_packet_valid),
        .packet_command(packet_command), .packet_length(packet_length),
        .payload_data(payload_data), .payload_valid(weight_payload_valid),
        .payload_ready(weight_payload_ready),
        .wr_en(weight_wr_en), .wr_bank(weight_wr_bank),
        .wr_addr(weight_wr_addr), .wr_data(weight_wr_data),
        .packet_accepted(load_packet_accepted), .packet_rejected(load_packet_rejected),
        .load_done(load_done), .busy(load_busy)
    );

    tnn_bias_load_controller #(
        .BIAS_ADDR_W(9),
        .MAX_BIASES(394)
    ) bias_loader_inst (
        .clk(clk), .rst(rst), .packet_valid(bias_packet_valid),
        .packet_command(packet_command), .packet_length(packet_length),
        .payload_data(payload_data), .payload_valid(bias_payload_valid),
        .payload_ready(bias_payload_ready),
        .wr_en(bias_wr_en), .wr_index(bias_wr_addr), .wr_data(bias_wr_data),
        .packet_accepted(bias_packet_accepted), .packet_rejected(bias_packet_rejected),
        .load_done(bias_load_done), .busy(bias_load_busy)
    );

    generate
        if (ENABLE_UART_ACTIVATIONS != 0) begin : gen_uart_activations
            tnn_activation_load_controller activation_loader_inst (
                .clk(clk), .rst(rst), .packet_valid(activation_packet_valid),
                .packet_command(packet_command), .packet_length(packet_length),
                .payload_data(payload_data), .payload_valid(activation_payload_valid),
                .payload_ready(activation_payload_ready),
                .wr_en(activation_wr_en), .wr_addr(activation_wr_addr),
                .wr_data(activation_wr_data),
                .packet_accepted(activation_packet_accepted),
                .packet_rejected(activation_packet_rejected),
                .load_done(activation_load_done), .busy(activation_load_busy)
            );
        end else begin : gen_external_activations
            assign activation_wr_en = 1'b0;
            assign activation_wr_addr = 10'd0;
            assign activation_wr_data = 8'd0;
            assign activation_payload_ready = 1'b0;
            assign activation_packet_accepted = 1'b0;
            assign activation_packet_rejected = 1'b0;
            assign activation_load_done = 1'b0;
            assign activation_load_busy = 1'b0;
        end
    endgenerate

    tnn_start_controller start_controller_inst (
        .clk(clk), .rst(rst),
        .packet_valid(start_packet_valid),
        .packet_command(packet_command),
        .packet_length(packet_length),
        .payload_data(payload_data),
        .payload_valid(start_payload_valid),
        .payload_ready(start_payload_ready),
        .start_pulse(start_pulse)
    );

    assign start_combined = start | start_pulse;

    tnn_unified_bias_memory #(
        .DATA_W(BIAS_W),
        .ADDR_W(9),
        .DEPTH(512)
    ) bias_memory_inst (
        .clk(clk), .rst(rst),
        .wr_en(bias_wr_en), .wr_addr(bias_wr_addr), .wr_data(bias_wr_data),
        .rd_en(bias_req_engine), .rd_addr(bias_addr_engine),
        .bias_valid(bias_memory_valid), .bias(bias_values)
    );

    // Mux Buffer A writes between UART activation upload (idle) and L2 output writeback (busy).
    assign mem_wr_en_a   = engine_busy ? l2_wr_en_a              : activation_wr_en;
    assign mem_wr_addr_a = engine_busy ? {2'b00, l2_wr_addr_a}   : activation_wr_addr;
    assign mem_wr_data_a = engine_busy ? l2_wr_data_a            : activation_wr_data;

    tnn_activation_source_multi #(
        .DEPTH_A(784), .DEPTH_B(256), .ADDR_W_A(10), .ADDR_W_B(8)
    ) activation_source_inst (
        .clk(clk), .rst(rst),
        .wr_en_a(mem_wr_en_a), .wr_addr_a(mem_wr_addr_a), .wr_data_a(mem_wr_data_a),
        .wr_en_b(l1_wr_en_b), .wr_addr_b(l1_wr_addr_b), .wr_data_b(l1_wr_data_b),
        .activation_ready(activation_ready),
        .use_buffer_b(layer_sel == L2),
        .activation_index(activation_index),
        .activation_valid(engine_activation_valid),
        .activation(engine_activation),
        .read_pending(activation_read_pending)
    );

    tnn_layer_sequencer #(
        .MAX_FAN_IN(MAX_FAN_IN), .MAX_ACC_W(MAX_ACC_W), .BIAS_W(BIAS_W)
    ) sequencer_inst (
        .clk(clk), .rst(rst),
        .start(start_combined), .busy(engine_busy), .done(engine_done),
        .layer_sel(layer_sel), .fan_in(fan_in), .words_per_neuron(words_per_neuron),
        .neurons(neurons), .bias_base(bias_base), .acc_w(acc_w),
        .requant_mult(requant_mult), .requant_en(requant_en),
        .engine_start(seq_engine_start), .engine_done(seq_engine_done),
        .engine_output_valid(output_valid), .engine_output_neuron(output_neuron),
        .engine_accumulator(engine_accumulator), .engine_output(engine_output),
        .l1_wr_en_b(l1_wr_en_b), .l1_wr_addr_b(l1_wr_addr_b), .l1_wr_data_b(l1_wr_data_b),
        .l2_wr_en_a(l2_wr_en_a), .l2_wr_addr_a(l2_wr_addr_a), .l2_wr_data_a(l2_wr_data_a),
        .l3_score_valid(l3_score_valid), .l3_score_idx(l3_score_idx),
        .l3_score_val(l3_score_val), .l3_done(l3_done)
    );

    tnn_serial_engine #(
        .USE_SPRAM(USE_SPRAM), .MAX_FAN_IN(MAX_FAN_IN), .MAX_ACC_W(MAX_ACC_W),
        .BIAS_W(BIAS_W), .MAX_WORDS_PER_NEURON(98), .MAX_GROUPS(64)
    ) engine_inst (
        .clk(clk), .rst(rst),
        .layer_sel(layer_sel), .fan_in(fan_in), .words_per_neuron(words_per_neuron),
        .neurons(neurons), .bias_base(bias_base), .acc_w(acc_w),
        .requant_mult(requant_mult), .requant_en(requant_en),
        .weight_wr_en(weight_wr_en), .weight_wr_bank(weight_wr_bank),
        .weight_wr_addr(weight_wr_addr), .weight_wr_data(weight_wr_data),
        .start(seq_engine_start), .busy(), .done(seq_engine_done),
        .bias_req(bias_req_engine), .bias_addr(bias_addr_engine), .bias_valid(bias_memory_valid), .bias(bias_values),
        .activation_ready(activation_ready), .activation_index(activation_index),
        .activation_valid(engine_activation_valid), .activation(engine_activation),
        .output_valid(output_valid), .output_neuron(output_neuron),
        .neuron_accumulator(engine_accumulator), .neuron_output(engine_output),
        .invalid_weight_seen(invalid_weight_seen)
    );

    tnn_argmax #(.MAX_ACC_W(MAX_ACC_W), .NUM_CLASSES(10)) argmax_inst (
        .clk(clk), .rst(rst),
        .score_valid(l3_score_valid),
        .score_idx(l3_score_idx),
        .score_val(l3_score_val),
        .l3_done(l3_done),
        .result_valid(argmax_valid), .predicted_digit(predicted_digit)
    );

    // Sticky hardware error indicators reported in CMD 0x84 status byte and board RGB LED.
    always_ff @(posedge clk) begin
        if (rst) begin
            hw_status_flags <= 8'd0;
        end else begin
            hw_status_flags <= hw_status_flags | {
                result_capture_overflow,
                invalid_weight_seen,
                activation_packet_rejected,
                bias_packet_rejected,
                load_packet_rejected,
                packet_length_error,
                packet_crc_error,
                uart_framing_error
            };
        end
    end

    tnn_result_uart_final #(
        .CLKS_PER_BIT(CLKS_PER_BIT),
        .MAX_ACC_W(MAX_ACC_W),
        .NUM_CLASSES(10)
    ) result_uart_inst (
        .clk(clk), .rst(rst),
        .score_valid(l3_score_valid),
        .score_idx(l3_score_idx),
        .score_val(l3_score_val),
        .argmax_valid(argmax_valid),
        .predicted_digit(predicted_digit),
        .hw_status_flags(hw_status_flags),
        .uart_tx_pin(uart_tx_pin),
        .stream_busy(result_stream_busy),
        .stream_done(result_stream_done),
        .capture_overflow(result_capture_overflow)
    );

endmodule
