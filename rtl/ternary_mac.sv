`timescale 1ns/1ps
module ternary_mac #(
    parameter integer ACC_W = 19,
    parameter integer BIAS_W = 32
)(
    input  logic                     clk,
    input  logic                     rst,

    // Load the quantized bias at the beginning of a neuron.
    input  logic                     load_bias,
    input  logic signed [BIAS_W-1:0]  bias,

    // Process one activation-weight pair when valid is high.
    input  logic                     valid,
    input  logic        [7:0]        activation,
    input  logic        [1:0]        weight_code,

    output logic signed [ACC_W-1:0]  accumulator,
    output logic                     invalid_weight_code
);

    // Weight encoding:
    // 00 =  0
    // 01 = +1
    // 10 = -1
    // 11 = reserved

    logic signed [ACC_W-1:0] activation_ext;
    logic signed [ACC_W-1:0] mac_term;
    logic signed [ACC_W-1:0] bias_ext;

    always_comb begin
        // Zero-extend unsigned activation.
        activation_ext = $signed({
            {(ACC_W-8){1'b0}},
            activation
        });

        // Sign-extend bias to accumulator width.
        bias_ext = $signed(bias);

        // Default: no contribution.
        mac_term = '0;

        case (weight_code)
            2'b00: mac_term = '0;
            2'b01: mac_term = activation_ext;
            2'b10: mac_term = -activation_ext;
            2'b11: mac_term = '0;
            default: mac_term = '0;
        endcase

        invalid_weight_code = valid &&
                              (weight_code == 2'b11);
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            accumulator <= '0;
        end
        else if (load_bias) begin
            accumulator <= bias_ext;
        end
        else if (valid) begin
            accumulator <= accumulator + mac_term;
        end
    end

endmodule
