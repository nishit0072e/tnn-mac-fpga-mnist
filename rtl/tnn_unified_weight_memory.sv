`timescale 1ns/1ps

module tnn_unified_weight_memory #(
    parameter integer USE_SPRAM = 1
)(
    input  logic clk,

    // Layer selection
    input  logic [1:0] layer_sel,        // 0=L1, 1=L2, 2=L3

    // Shared read interface (local neuron index within bank)
    input  logic        rd_en,
    input  logic [6:0]  neuron_idx,      // 0-63 for L1, 0-31 for L2, 0-9 for L3
    input  logic [6:0]  word_idx,        // 0-97 for L1, 0-31 for L2, 0-15 for L3
    input  logic [2:0]  weight_offset,   // 0-7

    // Host weight-loading interface
    input  logic        wr_en,
    input  logic [1:0]  wr_bank,
    input  logic [13:0] wr_addr,
    input  logic [15:0] wr_data,

    // Four independent ternary weight outputs (one 2-bit code per bank)
    output logic [7:0]  weight_codes,
    output logic        rd_valid
);

    localparam [1:0] L1 = 2'd0;
    localparam [1:0] L2 = 2'd1;
    localparam [1:0] L3 = 2'd2;

    // L1: 64 neurons/bank, 98 words/neuron, base=0
    // L2: 32 neurons/bank, 32 words/neuron, base=6272
    // L3: Bank 0 has 10 neurons, 16 words/neuron, base=7296
    logic [13:0] rd_addr_common;
    logic [13:0] l1_neuron_mul_98;

    logic [15:0] bank_data_0, bank_data_1, bank_data_2, bank_data_3;
    logic [3:0]  bank_rd_valid;

    assign l1_neuron_mul_98 =
        ({7'd0, neuron_idx} << 6) +
        ({7'd0, neuron_idx} << 5) +
        ({7'd0, neuron_idx} << 1);

    always_comb begin
        case (layer_sel)
            L1: rd_addr_common = l1_neuron_mul_98 + {7'd0, word_idx};
            L2: rd_addr_common = 14'd6272 + ({7'd0, neuron_idx} << 5) + {7'd0, word_idx};
            L3: rd_addr_common = 14'd7296 + ({7'd0, neuron_idx} << 4) + {7'd0, word_idx};
            default: rd_addr_common = 14'd0;
        endcase
    end

    ternary_weight_bank #(
        .USE_SPRAM(USE_SPRAM),
        .INIT_FILE("")
    ) bank_0 (
        .clk(clk),
        .wr_en(wr_en && (wr_bank == 2'd0)),
        .wr_addr(wr_addr),
        .wr_data(wr_data),
        .rd_en(rd_en),
        .rd_addr(rd_addr_common),
        .rd_data(bank_data_0),
        .rd_valid(bank_rd_valid[0])
    );

    ternary_weight_bank #(
        .USE_SPRAM(USE_SPRAM),
        .INIT_FILE("")
    ) bank_1 (
        .clk(clk),
        .wr_en(wr_en && (wr_bank == 2'd1)),
        .wr_addr(wr_addr),
        .wr_data(wr_data),
        .rd_en(rd_en),
        .rd_addr(rd_addr_common),
        .rd_data(bank_data_1),
        .rd_valid(bank_rd_valid[1])
    );

    ternary_weight_bank #(
        .USE_SPRAM(USE_SPRAM),
        .INIT_FILE("")
    ) bank_2 (
        .clk(clk),
        .wr_en(wr_en && (wr_bank == 2'd2)),
        .wr_addr(wr_addr),
        .wr_data(wr_data),
        .rd_en(rd_en),
        .rd_addr(rd_addr_common),
        .rd_data(bank_data_2),
        .rd_valid(bank_rd_valid[2])
    );

    ternary_weight_bank #(
        .USE_SPRAM(USE_SPRAM),
        .INIT_FILE("")
    ) bank_3 (
        .clk(clk),
        .wr_en(wr_en && (wr_bank == 2'd3)),
        .wr_addr(wr_addr),
        .wr_data(wr_data),
        .rd_en(rd_en),
        .rd_addr(rd_addr_common),
        .rd_data(bank_data_3),
        .rd_valid(bank_rd_valid[3])
    );

    assign rd_valid = &bank_rd_valid;

    always_comb begin
        weight_codes[1:0] = bank_data_0[weight_offset*2 +: 2];
        weight_codes[3:2] = bank_data_1[weight_offset*2 +: 2];
        weight_codes[5:4] = bank_data_2[weight_offset*2 +: 2];
        weight_codes[7:6] = bank_data_3[weight_offset*2 +: 2];
    end

endmodule
