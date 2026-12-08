`timescale 1ns/1ps

module tnn_unified_bias_memory #(
    parameter integer DATA_W = 32,
    parameter integer ADDR_W = 9,
    parameter integer DEPTH  = 512
) (
    input  logic                      clk,
    input  logic                      rst,

    input  logic                      wr_en,
    input  logic [ADDR_W-1:0]         wr_addr,   // 0-255 L1, 256-383 L2, 384-393 L3
    input  logic signed [DATA_W-1:0]  wr_data,

    input  logic                      rd_en,
    input  logic [ADDR_W-1:0]         rd_addr,   // Same mapping as wr_addr
    output logic                      bias_valid,
    output logic signed [DATA_W-1:0]  bias       // Single bias value
);

    // Unified 512 x 32-bit synchronous memory (infers 4 SB_RAM40_4K blocks on iCE40UP5K).
    logic [DATA_W-1:0] mem [0:DEPTH-1];

    logic [DATA_W-1:0] q;
    logic rd_seen;

    logic rd_accept;
    assign rd_accept = rd_en && !rd_seen;

    always_ff @(posedge clk) begin
        if (wr_en) begin
            mem[wr_addr] <= wr_data;
        end

        if (rd_accept) begin
            q <= mem[rd_addr];
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            bias_valid <= 1'b0;
            rd_seen <= 1'b0;
        end else begin
            bias_valid <= rd_accept;
            if (!rd_en)
                rd_seen <= 1'b0;
            else if (rd_accept)
                rd_seen <= 1'b1;
        end
    end

    assign bias = q;

endmodule
