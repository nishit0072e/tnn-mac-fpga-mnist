`timescale 1ns/1ps

module tnn_neuron_minimal #(
    parameter integer MAX_FAN_IN = 784,
    parameter integer MAX_ACC_W  = 19,
    parameter integer BIAS_W     = 32,
    parameter integer COUNT_W    = $clog2(MAX_FAN_IN)
)(
    input  logic clk,
    input  logic rst,

    input  logic signed [BIAS_W-1:0] bias,
    input  logic start,
    input  logic valid,
    input  logic [7:0] activation,
    input  logic [1:0] weight_code,
    input  logic [9:0] fan_in,
    input  logic [4:0] acc_w,
    input  logic [1:0] layer_sel,
    input  logic [31:0] requant_mult,
    input  logic requant_en,

    output logic busy,
    output logic done,
    output logic signed [MAX_ACC_W-1:0] accumulator,
    output logic [7:0] output_activation,
    output logic invalid_weight_code
);

    logic load_bias;
    logic mac_invalid;
    logic mac_busy;
    logic mac_done;
    logic requant_busy;
    logic requant_done;

    logic [COUNT_W-1:0] count;

    assign load_bias = start && !mac_busy && !requant_busy;
    assign busy = mac_busy || requant_busy;
    assign done = requant_done;

    ternary_mac #(
        .ACC_W(MAX_ACC_W),
        .BIAS_W(BIAS_W)
    ) mac_inst (
        .clk(clk),
        .rst(rst),
        .load_bias(load_bias),
        .bias(bias),
        .valid(valid && mac_busy),
        .activation(activation),
        .weight_code(weight_code),
        .accumulator(accumulator),
        .invalid_weight_code(mac_invalid)
    );

    tnn_requant_unified #(
        .MAX_ACC_W(MAX_ACC_W)
    ) requant_inst (
        .clk(clk),
        .rst(rst),
        .start(mac_done),
        .accumulator(accumulator),
        .acc_w(acc_w),
        .layer_sel(layer_sel),
        .busy(requant_busy),
        .done(requant_done),
        .output_activation(output_activation)
    );

    assign invalid_weight_code = mac_invalid;

    always_ff @(posedge clk) begin
        if (rst) begin
            count    <= '0;
            mac_busy <= 1'b0;
            mac_done <= 1'b0;
        end
        else begin
            mac_done <= 1'b0;

            if (start && !mac_busy && !requant_busy) begin
                count    <= '0;
                mac_busy <= 1'b1;
            end
            else if (mac_busy && valid) begin
                if (count == fan_in - 1) begin
                    mac_busy <= 1'b0;
                    mac_done <= 1'b1;
                    count    <= '0;
                end
                else begin
                    count <= count + 1'b1;
                end
            end
        end
    end

endmodule
