`timescale 1ns/1ps

module tnn_activation_source_multi #(
    parameter integer DEPTH_A = 784,
    parameter integer DEPTH_B = 256,
    parameter integer ADDR_W_A = 10,
    parameter integer ADDR_W_B = 8
) (
    input  logic clk,
    input  logic rst,

    // Memory write ports
    input  logic                  wr_en_a,
    input  logic [ADDR_W_A-1:0]   wr_addr_a,
    input  logic [7:0]            wr_data_a,
    input  logic                  wr_en_b,
    input  logic [ADDR_W_B-1:0]   wr_addr_b,
    input  logic [7:0]            wr_data_b,

    // Engine request/response interface
    input  logic                  activation_ready,
    input  logic                  use_buffer_b,  // 0=buffer A, 1=buffer B
    input  logic [9:0]            activation_index,
    output logic                  activation_valid,
    output logic [7:0]            activation,

    output logic                  read_pending
);

    logic                  rd_en_a, rd_en_b;
    logic [ADDR_W_A-1:0]   rd_addr_a;
    logic [ADDR_W_B-1:0]   rd_addr_b;
    logic [7:0]            mem_rd_data_a, mem_rd_data_b;
    logic                  mem_rd_valid_a, mem_rd_valid_b;

    logic                  pending;
    logic                  valid_reg;
    logic [7:0]            data_reg;

    assign activation_valid = valid_reg;
    assign activation = data_reg;
    assign read_pending = pending;

    // Issue read to appropriate buffer
    always_comb begin
        rd_en_a = activation_ready && !pending && !valid_reg && !use_buffer_b;
        rd_en_b = activation_ready && !pending && !valid_reg && use_buffer_b;
        rd_addr_a = activation_index[ADDR_W_A-1:0];
        rd_addr_b = activation_index[ADDR_W_B-1:0];
    end

    tnn_activation_pingpong #(
        .DEPTH_A(DEPTH_A),
        .DEPTH_B(DEPTH_B),
        .ADDR_W_A(ADDR_W_A),
        .ADDR_W_B(ADDR_W_B)
    ) activation_memory_inst (
        .clk(clk),
        .wr_en_a(wr_en_a),
        .wr_addr_a(wr_addr_a),
        .wr_data_a(wr_data_a),
        .wr_en_b(wr_en_b),
        .wr_addr_b(wr_addr_b),
        .wr_data_b(wr_data_b),
        .rd_en_a(rd_en_a),
        .rd_addr_a(rd_addr_a),
        .rd_data_a(mem_rd_data_a),
        .rd_valid_a(mem_rd_valid_a),
        .rd_en_b(rd_en_b),
        .rd_addr_b(rd_addr_b),
        .rd_data_b(mem_rd_data_b),
        .rd_valid_b(mem_rd_valid_b)
    );

    always_ff @(posedge clk) begin
        if (rst) begin
            pending   <= 1'b0;
            valid_reg <= 1'b0;
            data_reg  <= 8'd0;
        end else begin
            if (valid_reg && activation_ready)
                valid_reg <= 1'b0;

            if (rd_en_a || rd_en_b)
                pending <= 1'b1;

            if (pending) begin
                pending <= 1'b0;
                if (use_buffer_b) begin
                    if (mem_rd_valid_b) begin
                        data_reg  <= mem_rd_data_b;
                        valid_reg <= 1'b1;
                    end
                end else begin
                    if (mem_rd_valid_a) begin
                        data_reg  <= mem_rd_data_a;
                        valid_reg <= 1'b1;
                    end
                end
            end
        end
    end

endmodule
