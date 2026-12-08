`timescale 1ns/1ps

// Streaming 1-comparator Argmax over L3 class scores (0..NUM_CLASSES-1).
// Compares each incoming signed score on the fly as score_valid pulses, then
// outputs predicted_digit and pulses result_valid for one cycle when l3_done fires.
module tnn_argmax #(
    parameter integer MAX_ACC_W = 19,
    parameter integer NUM_CLASSES = 10
) (
    input  logic                        clk,
    input  logic                        rst,

    input  logic                        score_valid,
    input  logic [3:0]                  score_idx,
    input  logic signed [MAX_ACC_W-1:0] score_val,
    input  logic                        l3_done,

    output logic                        result_valid,
    output logic [3:0]                  predicted_digit
);

    logic                        have_best;
    logic signed [MAX_ACC_W-1:0] best_val;
    logic [3:0]                  best_idx;

    always_ff @(posedge clk) begin
        if (rst) begin
            have_best       <= 1'b0;
            best_val        <= '0;
            best_idx        <= 4'd0;
            result_valid    <= 1'b0;
            predicted_digit <= 4'd0;
        end else begin
            result_valid <= 1'b0;

            if (score_valid) begin
                if (!have_best || (score_val > best_val)) begin
                    best_val  <= score_val;
                    best_idx  <= score_idx;
                    have_best <= 1'b1;
                end
            end

            if (l3_done) begin
                predicted_digit <= have_best ? best_idx : 4'd0;
                result_valid    <= 1'b1;
                have_best       <= 1'b0;
            end
        end
    end

endmodule
