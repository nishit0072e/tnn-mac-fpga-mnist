`timescale 1ns/1ps

// Packet format:
//   SYNC(0xA5), COMMAND, LENGTH_LO, LENGTH_HI,
//   PAYLOAD[LENGTH bytes], CRC_LO, CRC_HI
//
// CRC: CRC-16/CCITT-FALSE, polynomial 0x1021, init 0xFFFF,
//      no reflection, xorout 0x0000.
// CRC covers COMMAND, LENGTH_LO, LENGTH_HI and PAYLOAD.
// Payload is buffered and exposed only after a valid CRC is received.
// MAX_PAYLOAD_BYTES is deliberately small to limit FPGA register use.

module uart_packet_decoder #(
    parameter integer MAX_PAYLOAD_BYTES = 64,
    parameter integer LEN_W = 16,
    parameter [7:0] SYNC_BYTE = 8'hA5
) (
    input  logic                  clk,
    input  logic                  rst,

    input  logic [7:0]            rx_data,
    input  logic                  rx_valid,

    output logic                  packet_valid,
    output logic [7:0]            packet_command,
    output logic [LEN_W-1:0]      packet_length,

    output logic [7:0]            payload_data,
    output logic                  payload_valid,
    input  logic                  payload_ready,
    output logic                  packet_done,

    output logic                  crc_error,
    output logic                  length_error,
    output logic                  framing_drop
);

    localparam integer COUNT_W =
        (MAX_PAYLOAD_BYTES < 2) ? 1 : $clog2(MAX_PAYLOAD_BYTES + 1);

    localparam [3:0] ST_SYNC       = 4'd0;
    localparam [3:0] ST_COMMAND    = 4'd1;
    localparam [3:0] ST_LEN_LO     = 4'd2;
    localparam [3:0] ST_LEN_HI     = 4'd3;
    localparam [3:0] ST_PAYLOAD    = 4'd4;
    localparam [3:0] ST_CRC_LO     = 4'd5;
    localparam [3:0] ST_CRC_HI     = 4'd6;
    localparam [3:0] ST_EMIT       = 4'd7;
    localparam [3:0] ST_WAIT_DRAIN = 4'd8;

    logic [3:0] state;

    logic [7:0] payload_mem [0:MAX_PAYLOAD_BYTES-1];
    logic [7:0] command_reg;
    logic [LEN_W-1:0] length_reg;
    logic [COUNT_W-1:0] payload_count;
    logic [COUNT_W-1:0] emit_index;
    logic [15:0] crc_reg;
    logic [7:0] crc_lo_reg;
    logic [15:0] received_crc;

    function automatic [15:0] crc16_byte(
        input logic [15:0] crc_in,
        input logic [7:0] data
    );
        logic [15:0] c;
        integer k;
        begin
            c = crc_in ^ {data, 8'h00};
            for (k = 0; k < 8; k = k + 1) begin
                if (c[15])
                    c = (c << 1) ^ 16'h1021;
                else
                    c = c << 1;
            end
            crc16_byte = c;
        end
    endfunction

    assign packet_command = command_reg;
    assign packet_length  = length_reg;
    assign payload_data   = payload_mem[emit_index];

    always_ff @(posedge clk) begin
        if (rst) begin
            state          <= ST_SYNC;
            command_reg    <= '0;
            length_reg     <= '0;
            payload_count  <= '0;
            emit_index     <= '0;
            crc_reg        <= 16'hFFFF;
            crc_lo_reg     <= '0;
            received_crc   <= '0;
            packet_valid   <= 1'b0;
            payload_valid  <= 1'b0;
            packet_done    <= 1'b0;
            crc_error      <= 1'b0;
            length_error   <= 1'b0;
            framing_drop   <= 1'b0;
        end else begin
            packet_valid  <= 1'b0;
            packet_done   <= 1'b0;
            crc_error     <= 1'b0;
            length_error  <= 1'b0;
            framing_drop  <= 1'b0;

            case (state)
                ST_SYNC: begin
                    payload_valid <= 1'b0;
                    if (rx_valid && rx_data == SYNC_BYTE) begin
                        crc_reg <= 16'hFFFF;
                        state <= ST_COMMAND;
                    end
                end

                ST_COMMAND: begin
                    if (rx_valid) begin
                        command_reg <= rx_data;
                        crc_reg <= crc16_byte(crc_reg, rx_data);
                        state <= ST_LEN_LO;
                    end
                end

                ST_LEN_LO: begin
                    if (rx_valid) begin
                        length_reg[7:0] <= rx_data;
                        crc_reg <= crc16_byte(crc_reg, rx_data);
                        state <= ST_LEN_HI;
                    end
                end

                ST_LEN_HI: begin
                    if (rx_valid) begin
                        length_reg[15:8] <= rx_data;
                        crc_reg <= crc16_byte(crc_reg, rx_data);
                        payload_count <= '0;
                        if ({rx_data, length_reg[7:0]} > MAX_PAYLOAD_BYTES) begin
                            length_error <= 1'b1;
                            state <= ST_SYNC;
                        end else if ({rx_data, length_reg[7:0]} == 0) begin
                            state <= ST_CRC_LO;
                        end else begin
                            state <= ST_PAYLOAD;
                        end
                    end
                end

                ST_PAYLOAD: begin
                    if (rx_valid) begin
                        payload_mem[payload_count] <= rx_data;
                        crc_reg <= crc16_byte(crc_reg, rx_data);
                        if (payload_count == length_reg - 1'b1) begin
                            payload_count <= '0;
                            state <= ST_CRC_LO;
                        end else begin
                            payload_count <= payload_count + 1'b1;
                        end
                    end
                end

                ST_CRC_LO: begin
                    if (rx_valid) begin
                        crc_lo_reg <= rx_data;
                        state <= ST_CRC_HI;
                    end
                end

                ST_CRC_HI: begin
                    if (rx_valid) begin
                        received_crc <= {rx_data, crc_lo_reg};
                        if ({rx_data, crc_lo_reg} == crc_reg) begin
                            packet_valid <= 1'b1;
                            emit_index <= '0;
                            if (length_reg == 0)
                                state <= ST_WAIT_DRAIN;
                            else begin
                                payload_valid <= 1'b1;
                                state <= ST_EMIT;
                            end
                        end else begin
                            crc_error <= 1'b1;
                            state <= ST_SYNC;
                        end
                    end
                end

                ST_EMIT: begin
                    if (payload_valid && payload_ready) begin
                        if (emit_index == length_reg - 1'b1) begin
                            payload_valid <= 1'b0;
                            state <= ST_WAIT_DRAIN;
                        end else begin
                            emit_index <= emit_index + 1'b1;
                        end
                    end
                end

                ST_WAIT_DRAIN: begin
                    // packet_done is a one-cycle pulse after the consumer
                    // accepts the final payload byte (or a zero-length packet).
                    if ((length_reg == 0) ||
                        (state == ST_WAIT_DRAIN && !payload_valid)) begin
                        packet_done <= 1'b1;
                        state <= ST_SYNC;
                    end
                end

                default: state <= ST_SYNC;
            endcase
        end
    end

endmodule
