`timescale 1ns/1ps

module tnn_serial_engine #(
    parameter integer USE_SPRAM = 1,
    parameter integer MAX_FAN_IN = 784,
    parameter integer MAX_ACC_W = 19,
    parameter integer BIAS_W = 32,
    parameter integer MAX_WORDS_PER_NEURON = 98,
    parameter integer MAX_GROUPS = 64
)(
    input  logic        clk,
    input  logic        rst,

    input  logic [1:0]  layer_sel,
    input  logic [9:0]  fan_in,
    input  logic [6:0]  words_per_neuron,
    input  logic [8:0]  neurons,
    input  logic [8:0]  bias_base,
    input  logic [4:0]  acc_w,
    input  logic [31:0] requant_mult,
    input  logic        requant_en,

    input  logic        weight_wr_en,
    input  logic [1:0]  weight_wr_bank,
    input  logic [13:0] weight_wr_addr,
    input  logic [15:0] weight_wr_data,

    input  logic        start,
    output logic        busy,
    output logic        done,

    output logic        bias_req,
    output logic [8:0]  bias_addr,
    input  logic        bias_valid,
    input  logic signed [BIAS_W-1:0] bias,

    output logic        activation_ready,
    output logic [9:0]  activation_index,
    input  logic        activation_valid,
    input  logic [7:0]  activation,

    output logic        output_valid,
    output logic [7:0]  output_neuron,
    output logic signed [MAX_ACC_W-1:0] neuron_accumulator,
    output logic [7:0]  neuron_output,
    output logic        invalid_weight_seen
);

    localparam [1:0] L1 = 2'd0;
    localparam [1:0] L2 = 2'd1;
    localparam [1:0] L3 = 2'd2;

    localparam [2:0] ST_IDLE         = 3'd0;
    localparam [2:0] ST_WAIT_BIAS    = 3'd1;
    localparam [2:0] ST_START_NEURON = 3'd2;
    localparam [2:0] ST_FIRST_READ   = 3'd3;
    localparam [2:0] ST_MAC          = 3'd4;
    localparam [2:0] ST_WAIT_DONE    = 3'd5;

    logic [2:0] state;

    logic [7:0] neuron_reg;
    logic [6:0] word_index;
    logic [2:0] weight_offset;
    logic [9:0] activation_index_reg;

    logic signed [BIAS_W-1:0] bias_latched;

    logic        mem_rd_en;
    logic [1:0]  bank_sel;
    logic [6:0]  mem_neuron_idx;
    logic [6:0]  mem_word_index;
    logic [7:0]  weight_codes_all;
    logic [1:0]  weight_code;
    logic        mem_rd_valid;

    logic        neuron_start;
    logic        neuron_valid;
    logic        neuron_busy;
    logic        neuron_done;
    logic signed [MAX_ACC_W-1:0] neuron_accumulator_reg;
    logic [7:0]  neuron_output_reg;
    logic        neuron_invalid;

    logic        activation_accept;
    logic [9:0]  last_activation;
    logic [6:0]  last_word;
    logic [8:0]  last_neuron;

    assign busy = (state != ST_IDLE);
    assign bias_addr = bias_base + {1'b0, neuron_reg};
    assign bias_req = (state == ST_WAIT_BIAS);
    assign last_activation = fan_in - 10'd1;
    assign last_word = words_per_neuron - 7'd1;
    assign last_neuron = neurons - 9'd1;

    assign activation_ready = (state == ST_MAC);
    assign activation_accept = activation_ready && activation_valid;
    assign neuron_valid = activation_accept;

    // Map global neuron index in the current layer to (SPRAM bank, local neuron index).
    always_comb begin
        case (layer_sel)
            L1: begin
                bank_sel       = neuron_reg[7:6];
                mem_neuron_idx = {1'b0, neuron_reg[5:0]};
            end
            L2: begin
                bank_sel       = neuron_reg[6:5];
                mem_neuron_idx = {2'b00, neuron_reg[4:0]};
            end
            L3: begin
                bank_sel       = 2'd0;
                mem_neuron_idx = {3'b000, neuron_reg[3:0]};
            end
            default: begin
                bank_sel       = 2'd0;
                mem_neuron_idx = 7'd0;
            end
        endcase
    end

    always_comb begin
        case (bank_sel)
            2'd0: weight_code = weight_codes_all[1:0];
            2'd1: weight_code = weight_codes_all[3:2];
            2'd2: weight_code = weight_codes_all[5:4];
            2'd3: weight_code = weight_codes_all[7:6];
        endcase
    end

    tnn_unified_weight_memory #(
        .USE_SPRAM(USE_SPRAM)
    ) weight_memory_inst (
        .clk(clk),
        .layer_sel(layer_sel),
        .rd_en(mem_rd_en),
        .neuron_idx(mem_neuron_idx),
        .word_idx(mem_word_index),
        .weight_offset(weight_offset),
        .wr_en(weight_wr_en),
        .wr_bank(weight_wr_bank),
        .wr_addr(weight_wr_addr),
        .wr_data(weight_wr_data),
        .weight_codes(weight_codes_all),
        .rd_valid(mem_rd_valid)
    );

    tnn_neuron_minimal #(
        .MAX_FAN_IN(MAX_FAN_IN),
        .MAX_ACC_W(MAX_ACC_W),
        .BIAS_W(BIAS_W)
    ) neuron_inst (
        .clk(clk),
        .rst(rst),
        .bias(bias_latched),
        .start(neuron_start),
        .valid(neuron_valid),
        .activation(activation),
        .weight_code(weight_code),
        .fan_in(fan_in),
        .acc_w(acc_w),
        .layer_sel(layer_sel),
        .requant_mult(requant_mult),
        .requant_en(requant_en),
        .busy(neuron_busy),
        .done(neuron_done),
        .accumulator(neuron_accumulator_reg),
        .output_activation(neuron_output_reg),
        .invalid_weight_code(neuron_invalid)
    );

    always_comb begin
        neuron_start = (state == ST_START_NEURON);
    end

    always_comb begin
        mem_rd_en = 1'b0;
        mem_word_index = word_index;

        if (state == ST_FIRST_READ) begin
            mem_rd_en = 1'b1;
            mem_word_index = 7'd0;
        end
        else if ((state == ST_MAC) &&
                 activation_accept &&
                 (weight_offset == 3'd7) &&
                 (word_index < last_word)) begin
            mem_rd_en = 1'b1;
            mem_word_index = word_index + 7'd1;
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            state                <= ST_IDLE;
            neuron_reg           <= 8'd0;
            word_index           <= 7'd0;
            weight_offset        <= 3'd0;
            activation_index_reg <= 10'd0;
            bias_latched         <= '0;
            output_valid         <= 1'b0;
            output_neuron        <= 8'd0;
            neuron_accumulator   <= '0;
            neuron_output        <= 8'd0;
            done                 <= 1'b0;
            invalid_weight_seen  <= 1'b0;
        end
        else begin
            output_valid <= 1'b0;
            done <= 1'b0;

            if (activation_accept && neuron_invalid)
                invalid_weight_seen <= 1'b1;

            case (state)
                ST_IDLE: begin
                    if (start) begin
                        neuron_reg           <= 8'd0;
                        word_index           <= 7'd0;
                        weight_offset        <= 3'd0;
                        activation_index_reg <= 10'd0;
                        invalid_weight_seen  <= 1'b0;
                        state                <= ST_WAIT_BIAS;
                    end
                end

                ST_WAIT_BIAS: begin
                    if (bias_valid) begin
                        bias_latched <= bias;
                        state <= ST_START_NEURON;
                    end
                end

                ST_START_NEURON: begin
                    state <= ST_FIRST_READ;
                end

                ST_FIRST_READ: begin
                    state <= ST_MAC;
                end

                ST_MAC: begin
                    if (activation_accept) begin
                        if (activation_index_reg == last_activation)
                            activation_index_reg <= 10'd0;
                        else
                            activation_index_reg <= activation_index_reg + 10'd1;

                        if (weight_offset == 3'd7) begin
                            weight_offset <= 3'd0;
                            if (word_index == last_word)
                                state <= ST_WAIT_DONE;
                            else
                                word_index <= word_index + 7'd1;
                        end else begin
                            weight_offset <= weight_offset + 3'd1;
                        end
                    end
                end

                ST_WAIT_DONE: begin
                    if (neuron_done) begin
                        output_neuron      <= neuron_reg;
                        neuron_accumulator <= neuron_accumulator_reg;
                        neuron_output      <= neuron_output_reg;
                        output_valid       <= 1'b1;

                        if ({1'b0, neuron_reg} == last_neuron) begin
                            done  <= 1'b1;
                            state <= ST_IDLE;
                        end else begin
                            neuron_reg           <= neuron_reg + 8'd1;
                            word_index           <= 7'd0;
                            weight_offset        <= 3'd0;
                            activation_index_reg <= 10'd0;
                            state                <= ST_WAIT_BIAS;
                        end
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

    assign activation_index = activation_index_reg;

endmodule
