`timescale 1ns/1ps

// Isolated behavioral model based on the SB_SPRAM256KA model
// distributed in Yosys ice40/cells_sim.v.
// This is for Icarus functional simulation, not a vendor timing model.

module SB_SPRAM256KA (
    input  wire [13:0] ADDRESS,
    input  wire [15:0] DATAIN,
    input  wire [3:0]  MASKWREN,
    input  wire        WREN,
    input  wire        CHIPSELECT,
    input  wire        CLOCK,
    input  wire        STANDBY,
    input  wire        SLEEP,
    input  wire        POWEROFF,
    output reg  [15:0] DATAOUT
);
    reg [15:0] mem [0:16383];
    wire off = SLEEP || !POWEROFF;
    integer i;

    always @(negedge POWEROFF) begin
        for (i = 0; i < 16384; i = i + 1)
            mem[i] = 16'bx;
    end

    always @(posedge CLOCK or posedge off) begin
        if (off) begin
            DATAOUT <= 16'd0;
        end else if (STANDBY) begin
            DATAOUT <= 16'bx;
        end else if (CHIPSELECT) begin
            if (!WREN) begin
                DATAOUT <= mem[ADDRESS];
            end else begin
                if (MASKWREN[0]) mem[ADDRESS][3:0]   <= DATAIN[3:0];
                if (MASKWREN[1]) mem[ADDRESS][7:4]   <= DATAIN[7:4];
                if (MASKWREN[2]) mem[ADDRESS][11:8]  <= DATAIN[11:8];
                if (MASKWREN[3]) mem[ADDRESS][15:12] <= DATAIN[15:12];
                DATAOUT <= 16'bx;
            end
        end
    end
endmodule
