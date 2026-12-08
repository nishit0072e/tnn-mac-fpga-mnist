`timescale 1ns/1ps

// UART command 0x03 bias loader.
// Payload format:
//   start_index[7:0], start_index[15:8], count[7:0],
//   then count signed INT32 biases, each little-endian.
// count is 1..15 because the UART decoder accepts at most 64 payload bytes.
module tnn_bias_load_controller #(
    parameter integer MAX_BIASES_PER_PACKET = 15,
    parameter integer BIAS_ADDR_W = 8,
    parameter integer MAX_BIASES = 256
) (
    input  logic clk,
    input  logic rst,

    input  logic packet_valid,
    input  logic [7:0] packet_command,
    input  logic [15:0] packet_length,

    input  logic [7:0] payload_data,
    input  logic payload_valid,
    output logic payload_ready,

    output logic wr_en,
    output logic [BIAS_ADDR_W-1:0] wr_index,
    output logic [31:0] wr_data,

    output logic packet_accepted,
    output logic packet_rejected,
    output logic load_done,
    output logic busy
);

    localparam [7:0] CMD_LOAD_BIASES = 8'h03;

    localparam [2:0] ST_IDLE     = 3'd0;
    localparam [2:0] ST_START_LO = 3'd1;
    localparam [2:0] ST_START_HI = 3'd2;
    localparam [2:0] ST_COUNT    = 3'd3;
    localparam [2:0] ST_DATA     = 3'd4;
    localparam [2:0] ST_DRAIN    = 3'd5;

    logic [2:0] state;

    logic [7:0] start_lo;
    logic [7:0] start_hi;
    logic [7:0] count_reg;
    logic [7:0] entry_index;
    logic [1:0] byte_index;
    logic [31:0] bias_shift;

    logic [15:0] packet_length_latched;
    logic [15:0] drain_remaining;
    logic [16:0] end_index;
    logic [15:0] write_addr_full;

    assign busy = (state != ST_IDLE);
    assign payload_ready = (state != ST_IDLE);

    always_ff @(posedge clk) begin
        if (rst) begin
            state <= ST_IDLE;
            start_lo <= 8'd0;
            start_hi <= 8'd0;
            count_reg <= 8'd0;
            entry_index <= 8'd0;
            byte_index <= 2'd0;
            bias_shift <= 32'd0;
            packet_length_latched <= 16'd0;
            drain_remaining <= 16'd0;
            wr_en <= 1'b0;
            wr_index <= '0;
            wr_data <= 32'd0;
            packet_accepted <= 1'b0;
            packet_rejected <= 1'b0;
            load_done <= 1'b0;
        end
        else begin
            wr_en <= 1'b0;
            packet_accepted <= 1'b0;
            packet_rejected <= 1'b0;
            load_done <= 1'b0;

            if ((state == ST_IDLE) && packet_valid) begin
                if ((packet_command == CMD_LOAD_BIASES) &&
                    (packet_length >= 16'd7) &&
                    (packet_length <= 16'd63)) begin
                    packet_length_latched <= packet_length;
                    state <= ST_START_LO;
                end
                else if (packet_command == CMD_LOAD_BIASES) begin
                    packet_rejected <= 1'b1;
                    if (packet_length == 16'd0) begin
                        state <= ST_IDLE;
                    end else begin
                        drain_remaining <= packet_length;
                        state <= ST_DRAIN;
                    end
                end
            end

            if (payload_valid && payload_ready) begin
                case (state)
                    ST_START_LO: begin
                        start_lo <= payload_data;
                        state <= ST_START_HI;
                    end

                    ST_START_HI: begin
                        start_hi <= payload_data;
                        state <= ST_COUNT;
                    end

                    ST_COUNT: begin
                        end_index = {1'b0, start_hi, start_lo} + {9'd0, payload_data};
                        if ((payload_data == 0) ||
                            (payload_data > MAX_BIASES_PER_PACKET) ||
                            (packet_length_latched != (16'd3 + ({8'd0, payload_data} * 16'd4))) ||
                            (end_index > MAX_BIASES)) begin
                            packet_rejected <= 1'b1;
                            if (packet_length_latched <= 16'd3) begin
                                state <= ST_IDLE;
                            end else begin
                                drain_remaining <= packet_length_latched - 16'd3;
                                state <= ST_DRAIN;
                            end
                        end
                        else begin
                            count_reg <= payload_data;
                            entry_index <= 8'd0;
                            byte_index <= 2'd0;
                            bias_shift <= 32'd0;
                            packet_accepted <= 1'b1;
                            state <= ST_DATA;
                        end
                    end

                    ST_DATA: begin
                        case (byte_index)
                            2'd0: bias_shift[7:0] <= payload_data;
                            2'd1: bias_shift[15:8] <= payload_data;
                            2'd2: bias_shift[23:16] <= payload_data;
                            2'd3: begin
                                wr_en <= 1'b1;
                                write_addr_full = {start_hi, start_lo} + {8'd0, entry_index};
                                wr_index <= write_addr_full[BIAS_ADDR_W-1:0];
                                wr_data <= {payload_data, bias_shift[23:0]};
                                if (entry_index == count_reg - 1'b1) begin
                                    load_done <= 1'b1;
                                    state <= ST_IDLE;
                                end
                                else begin
                                    entry_index <= entry_index + 1'b1;
                                    byte_index <= 2'd0;
                                end
                            end
                        endcase
                        if (byte_index != 2'd3)
                            byte_index <= byte_index + 1'b1;
                    end

                    ST_DRAIN: begin
                        if (drain_remaining <= 16'd1)
                            state <= ST_IDLE;
                        drain_remaining <= drain_remaining - 16'd1;
                    end

                    default: state <= ST_IDLE;
                endcase
            end
        end
    end

endmodule
