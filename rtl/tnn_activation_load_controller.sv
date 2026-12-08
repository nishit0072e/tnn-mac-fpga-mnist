`timescale 1ns/1ps

// UART packet payload format for command 0x06 (LOAD_ACTIVATIONS):
//   byte 0: start_index[7:0]
//   byte 1: start_index[15:8]
//   byte 2: count (1..61)
//   byte 3..: count activation bytes
//
// Packet payload length must equal 3 + count.
// The packet decoder is expected to hold payload_data/payload_valid until
// payload_ready is asserted. The first payload byte is therefore accepted
// after this controller leaves ST_IDLE.
module tnn_activation_load_controller #(
    parameter integer ACTIVATION_COUNT = 784,
    parameter integer MAX_ACTIVATIONS_PER_PACKET = 61,
    parameter [7:0] LOAD_ACTIVATIONS_COMMAND = 8'h06
) (
    input  wire       clk,
    input  wire       rst,

    input  wire       packet_valid,
    input  wire [7:0] packet_command,
    input  wire [15:0] packet_length,

    input  wire [7:0] payload_data,
    input  wire       payload_valid,
    output wire       payload_ready,

    output reg        wr_en,
    output reg  [9:0] wr_addr,
    output reg  [7:0] wr_data,

    output reg        packet_accepted,
    output reg        packet_rejected,
    output reg        load_done,
    output wire       busy
);

    localparam [2:0] ST_IDLE       = 3'd0;
    localparam [2:0] ST_START_LO   = 3'd1;
    localparam [2:0] ST_START_HI   = 3'd2;
    localparam [2:0] ST_COUNT      = 3'd3;
    localparam [2:0] ST_DATA       = 3'd4;
    localparam [2:0] ST_DRAIN      = 3'd5;

    reg [2:0] state;
    reg [9:0] start_index;
    reg [7:0] activation_count;
    reg [7:0] data_index;
    reg [15:0] packet_payload_length;
    reg [15:0] drain_remaining;
    reg [7:0] count_byte;
    reg       malformed;

    assign payload_ready = (state != ST_IDLE);
    assign busy = (state != ST_IDLE);

    always @(posedge clk) begin
        if (rst) begin
            state                 <= ST_IDLE;
            start_index           <= 10'd0;
            activation_count      <= 8'd0;
            data_index            <= 8'd0;
            packet_payload_length <= 16'd0;
            drain_remaining       <= 16'd0;
            count_byte            <= 8'd0;
            malformed             <= 1'b0;
            wr_en                 <= 1'b0;
            wr_addr               <= 10'd0;
            wr_data               <= 8'd0;
            packet_accepted       <= 1'b0;
            packet_rejected       <= 1'b0;
            load_done             <= 1'b0;
        end else begin
            wr_en           <= 1'b0;
            packet_accepted <= 1'b0;
            packet_rejected <= 1'b0;
            load_done       <= 1'b0;

            if (packet_valid && state == ST_IDLE) begin
                packet_payload_length <= packet_length;
                malformed <= 1'b0;

                if ((packet_command != LOAD_ACTIVATIONS_COMMAND) ||
                    (packet_length < 16'd4) ||
                    (packet_length > 16'd64)) begin
                    packet_rejected <= 1'b1;
                    drain_remaining <= packet_length;
                    state <= (packet_length == 0) ? ST_IDLE : ST_DRAIN;
                end else begin
                    state <= ST_START_LO;
                end
            end else begin
                case (state)
                    ST_IDLE: begin
                    end

                    ST_START_LO: begin
                        if (payload_valid && payload_ready) begin
                            start_index[7:0] <= payload_data;
                            state <= ST_START_HI;
                        end
                    end

                    ST_START_HI: begin
                        if (payload_valid && payload_ready) begin
                            start_index[9:8] <= payload_data[1:0];
                            if (payload_data[7:2] != 0)
                                malformed <= 1'b1;
                            state <= ST_COUNT;
                        end
                    end

                    ST_COUNT: begin
                        if (payload_valid && payload_ready) begin
                            count_byte <= payload_data;
                            activation_count <= payload_data;
                            data_index <= 8'd0;

                            if ((payload_data == 0) ||
                                (payload_data > MAX_ACTIVATIONS_PER_PACKET) ||
                                (packet_payload_length != (16'd3 + payload_data)) ||
                                ({1'b0, start_index} + payload_data > ACTIVATION_COUNT) ||
                                malformed) begin
                                packet_rejected <= 1'b1;
                                drain_remaining <= packet_payload_length - 16'd3;
                                state <= ((packet_payload_length - 16'd3) == 0)
                                         ? ST_IDLE : ST_DRAIN;
                            end else begin
                                state <= ST_DATA;
                            end
                        end
                    end

                    ST_DATA: begin
                        if (payload_valid && payload_ready) begin
                            wr_en   <= 1'b1;
                            wr_addr <= start_index + data_index;
                            wr_data <= payload_data;

                            if (data_index + 1'b1 == activation_count) begin
                                packet_accepted <= 1'b1;
                                load_done <= ((start_index + activation_count) == ACTIVATION_COUNT);
                                state <= ST_IDLE;
                            end else begin
                                data_index <= data_index + 1'b1;
                            end
                        end
                    end

                    ST_DRAIN: begin
                        if (payload_valid && payload_ready) begin
                            if (drain_remaining <= 1)
                                state <= ST_IDLE;
                            drain_remaining <= drain_remaining - 1'b1;
                        end
                    end

                    default: state <= ST_IDLE;
                endcase
            end
        end
    end
endmodule
