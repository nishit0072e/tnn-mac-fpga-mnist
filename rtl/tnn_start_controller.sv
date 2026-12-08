`timescale 1ns/1ps

// Triggers a one-cycle start_pulse when a UART CMD 0x05 packet is decoded,
// safely draining any packet payload bytes before firing start_pulse.
module tnn_start_controller (
    input  logic        clk,
    input  logic        rst,

    input  logic        packet_valid,
    input  logic [7:0]  packet_command,
    input  logic [15:0] packet_length,

    input  logic [7:0]  payload_data,
    input  logic        payload_valid,
    output logic        payload_ready,

    output logic        start_pulse
);

    localparam [7:0] CMD_START = 8'h05;

    localparam [0:0] ST_IDLE  = 1'b0;
    localparam [0:0] ST_DRAIN = 1'b1;

    logic        state;
    logic [15:0] bytes_remaining;

    assign payload_ready = (state == ST_DRAIN);

    always_ff @(posedge clk) begin
        if (rst) begin
            state           <= ST_IDLE;
            bytes_remaining <= 16'd0;
            start_pulse     <= 1'b0;
        end else begin
            start_pulse <= 1'b0;

            case (state)
                ST_IDLE: begin
                    if (packet_valid && (packet_command == CMD_START)) begin
                        if (packet_length == 16'd0) begin
                            start_pulse <= 1'b1;
                        end else begin
                            bytes_remaining <= packet_length;
                            state           <= ST_DRAIN;
                        end
                    end
                end

                ST_DRAIN: begin
                    if (payload_valid) begin
                        if (bytes_remaining <= 16'd1) begin
                            start_pulse     <= 1'b1;
                            bytes_remaining <= 16'd0;
                            state           <= ST_IDLE;
                        end else begin
                            bytes_remaining <= bytes_remaining - 16'd1;
                        end
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
