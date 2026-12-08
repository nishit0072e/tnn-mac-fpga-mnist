`timescale 1ns/1ps

module tnn_activation_pingpong #(
    parameter integer DEPTH_A = 784,
    parameter integer DEPTH_B = 256,
    parameter integer ADDR_W_A = 10,
    parameter integer ADDR_W_B = 8
) (
    input  logic clk,
    input  logic rst,

    // Write port A (Layer 1 input / Layer 3 input)
    input  logic                  wr_en_a,
    input  logic [ADDR_W_A-1:0]   wr_addr_a,
    input  logic [7:0]            wr_data_a,

    // Write port B (Layer 1 output / Layer 2 output)
    input  logic                  wr_en_b,
    input  logic [ADDR_W_B-1:0]   wr_addr_b,
    input  logic [7:0]            wr_data_b,

    // Read port A
    input  logic                  rd_en_a,
    input  logic [ADDR_W_A-1:0]   rd_addr_a,
    output logic [7:0]            rd_data_a,
    output logic                  rd_valid_a,

    // Read port B
    input  logic                  rd_en_b,
    input  logic [ADDR_W_B-1:0]   rd_addr_b,
    output logic [7:0]            rd_data_b,
    output logic                  rd_valid_b
);

    logic [7:0] mem_a [0:DEPTH_A-1];
    logic [7:0] mem_b [0:DEPTH_B-1];

    always_ff @(posedge clk) begin
        rd_valid_a <= rd_en_a;
        rd_valid_b <= rd_en_b;

        if (wr_en_a && (wr_addr_a < DEPTH_A))
            mem_a[wr_addr_a] <= wr_data_a;
        if (wr_en_b && (wr_addr_b < DEPTH_B))
            mem_b[wr_addr_b] <= wr_data_b;

        if (rd_en_a && (rd_addr_a < DEPTH_A))
            rd_data_a <= mem_a[rd_addr_a];
        if (rd_en_b && (rd_addr_b < DEPTH_B))
            rd_data_b <= mem_b[rd_addr_b];
    end

endmodule
