`timescale 1ns/1ps

module tnn_layer_sequencer #(
    parameter integer MAX_FAN_IN = 784,
    parameter integer MAX_ACC_W = 19,
    parameter integer BIAS_W = 32
)(
    input  logic clk,
    input  logic rst,

    input  logic start,
    output logic busy,
    output logic done,

    // Layer configuration outputs
    output logic [1:0]  layer_sel,
    output logic [9:0]  fan_in,
    output logic [6:0]  words_per_neuron,
    output logic [8:0]  neurons,
    output logic [8:0]  bias_base,
    output logic [4:0]  acc_w,
    output logic [31:0] requant_mult,
    output logic        requant_en,

    // Engine interface
    output logic        engine_start,
    input  logic        engine_done,
    input  logic        engine_output_valid,
    input  logic [7:0]  engine_output_neuron,
    input  logic signed [MAX_ACC_W-1:0] engine_accumulator,
    input  logic [7:0]  engine_output,

    // Inter-layer buffer writes
    output logic        l1_wr_en_b,
    output logic        l2_wr_en_a,
    output logic [7:0]  l1_wr_addr_b,
    output logic [7:0]  l2_wr_addr_a,
    output logic [7:0]  l1_wr_data_b,
    output logic [7:0]  l2_wr_data_a,

    // Streaming Layer 3 score outputs (one neuron at a time, 0..9)
    output logic        l3_score_valid,
    output logic [3:0]  l3_score_idx,
    output logic signed [MAX_ACC_W-1:0] l3_score_val,
    output logic        l3_done
);

    localparam [1:0] L1 = 2'd0;
    localparam [1:0] L2 = 2'd1;
    localparam [1:0] L3 = 2'd2;

    localparam integer L1_FAN_IN           = 784;
    localparam integer L1_WORDS_PER_NEURON = 98;
    localparam integer L1_NEURONS          = 256;
    localparam integer L1_BIAS_BASE        = 0;
    localparam integer L1_REQUANT_MULT     = 25947218;

    localparam integer L2_FAN_IN           = 256;
    localparam integer L2_WORDS_PER_NEURON = 32;
    localparam integer L2_NEURONS          = 128;
    localparam integer L2_BIAS_BASE        = 256;
    localparam integer L2_REQUANT_MULT     = 223607021;

    localparam integer L3_FAN_IN           = 128;
    localparam integer L3_WORDS_PER_NEURON = 16;
    localparam integer L3_NEURONS          = 10;
    localparam integer L3_BIAS_BASE        = 384;

    localparam [2:0] ST_IDLE    = 3'd0;
    localparam [2:0] ST_L1_CFG  = 3'd1;
    localparam [2:0] ST_L1_RUN  = 3'd2;
    localparam [2:0] ST_L2_CFG  = 3'd3;
    localparam [2:0] ST_L2_RUN  = 3'd4;
    localparam [2:0] ST_L3_CFG  = 3'd5;
    localparam [2:0] ST_L3_RUN  = 3'd6;
    localparam [2:0] ST_L3_DONE = 3'd7;

    logic [2:0] state;

    assign busy = (state != ST_IDLE);

    always_ff @(posedge clk) begin
        if (rst) begin
            state            <= ST_IDLE;
            layer_sel        <= L1;
            fan_in           <= L1_FAN_IN[9:0];
            words_per_neuron <= L1_WORDS_PER_NEURON[6:0];
            neurons          <= L1_NEURONS[8:0];
            bias_base        <= L1_BIAS_BASE[8:0];
            acc_w            <= 5'd19;
            requant_mult     <= L1_REQUANT_MULT[31:0];
            requant_en       <= 1'b1;
            engine_start     <= 1'b0;
            l1_wr_en_b       <= 1'b0;
            l1_wr_addr_b     <= 8'd0;
            l1_wr_data_b     <= 8'd0;
            l2_wr_en_a       <= 1'b0;
            l2_wr_addr_a     <= 8'd0;
            l2_wr_data_a     <= 8'd0;
            l3_score_valid   <= 1'b0;
            l3_score_idx     <= 4'd0;
            l3_score_val     <= '0;
            l3_done          <= 1'b0;
            done             <= 1'b0;
        end else begin
            engine_start   <= 1'b0;
            l1_wr_en_b     <= 1'b0;
            l2_wr_en_a     <= 1'b0;
            l3_score_valid <= 1'b0;
            l3_done        <= 1'b0;
            done           <= 1'b0;

            case (state)
                ST_IDLE: begin
                    if (start) begin
                        layer_sel        <= L1;
                        fan_in           <= L1_FAN_IN[9:0];
                        words_per_neuron <= L1_WORDS_PER_NEURON[6:0];
                        neurons          <= L1_NEURONS[8:0];
                        bias_base        <= L1_BIAS_BASE[8:0];
                        acc_w            <= 5'd19;
                        requant_mult     <= L1_REQUANT_MULT[31:0];
                        requant_en       <= 1'b1;
                        state            <= ST_L1_CFG;
                    end
                end

                ST_L1_CFG: begin
                    engine_start <= 1'b1;
                    state        <= ST_L1_RUN;
                end

                ST_L1_RUN: begin
                    if (engine_output_valid) begin
                        l1_wr_en_b   <= 1'b1;
                        l1_wr_addr_b <= engine_output_neuron;
                        l1_wr_data_b <= engine_output;
                    end
                    if (engine_done) begin
                        layer_sel        <= L2;
                        fan_in           <= L2_FAN_IN[9:0];
                        words_per_neuron <= L2_WORDS_PER_NEURON[6:0];
                        neurons          <= L2_NEURONS[8:0];
                        bias_base        <= L2_BIAS_BASE[8:0];
                        acc_w            <= 5'd17;
                        requant_mult     <= L2_REQUANT_MULT[31:0];
                        requant_en       <= 1'b1;
                        state            <= ST_L2_CFG;
                    end
                end

                ST_L2_CFG: begin
                    engine_start <= 1'b1;
                    state        <= ST_L2_RUN;
                end

                ST_L2_RUN: begin
                    if (engine_output_valid) begin
                        l2_wr_en_a   <= 1'b1;
                        l2_wr_addr_a <= engine_output_neuron;
                        l2_wr_data_a <= engine_output;
                    end
                    if (engine_done) begin
                        layer_sel        <= L3;
                        fan_in           <= L3_FAN_IN[9:0];
                        words_per_neuron <= L3_WORDS_PER_NEURON[6:0];
                        neurons          <= L3_NEURONS[8:0];
                        bias_base        <= L3_BIAS_BASE[8:0];
                        acc_w            <= 5'd16;
                        requant_mult     <= 32'd0;
                        requant_en       <= 1'b0;
                        state            <= ST_L3_CFG;
                    end
                end

                ST_L3_CFG: begin
                    engine_start <= 1'b1;
                    state        <= ST_L3_RUN;
                end

                ST_L3_RUN: begin
                    if (engine_output_valid && (engine_output_neuron < 8'd10)) begin
                        l3_score_valid <= 1'b1;
                        l3_score_idx   <= engine_output_neuron[3:0];
                        l3_score_val   <= engine_accumulator;
                    end
                    if (engine_done) begin
                        // One extra cycle ensures the 10th score is committed before l3_done fires.
                        state <= ST_L3_DONE;
                    end
                end

                ST_L3_DONE: begin
                    l3_done <= 1'b1;
                    done    <= 1'b1;
                    state   <= ST_IDLE;
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
