
`timescale 1ns/1ps

module ternary_weight_bank #(
    parameter integer USE_SPRAM = 0,
    parameter integer ADDR_W = 14,
    parameter integer DEPTH = 16384,
    parameter INIT_FILE = ""
)(
    input  logic clk,
    input  logic wr_en,
    input  logic [ADDR_W-1:0] wr_addr,
    input  logic [15:0] wr_data,
    input  logic rd_en,
    input  logic [ADDR_W-1:0] rd_addr,
    output logic [15:0] rd_data,
    output logic rd_valid
);

    logic [15:0] memory_data;

    assign rd_data = memory_data;

    // Read-valid indicator.
    // Writes have priority over reads.
    always_ff @(posedge clk) begin
        rd_valid <= rd_en && !wr_en;
    end

    generate

        if (USE_SPRAM == 1) begin : HARDWARE_MEMORY

            SB_SPRAM256KA spram_inst (
                .ADDRESS(
                    wr_en ? wr_addr : rd_addr
                ),

                .DATAIN(wr_data),

                .MASKWREN(4'b1111),

                .WREN(wr_en),

                .CHIPSELECT(wr_en || rd_en),

                .CLOCK(clk),

                .STANDBY(1'b0),

                .SLEEP(1'b0),

                .POWEROFF(1'b1),

                .DATAOUT(memory_data)
            );

        end else begin : SIMULATION_MEMORY

            logic [15:0] mem [0:DEPTH-1];

            `ifdef SIMULATION
            initial begin
                if (INIT_FILE != "") begin
                    $readmemh(INIT_FILE, mem);
                end
            end
            `endif

            always_ff @(posedge clk) begin

                if (wr_en) begin
                    mem[wr_addr] <= wr_data;
                end

                else if (rd_en) begin
                    memory_data <= mem[rd_addr];
                end

            end

        end

    endgenerate

endmodule
