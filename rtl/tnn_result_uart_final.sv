`timescale 1ns/1ps

// Streams final classification packet (CMD 0x84, payload length 23):
//   byte 0     : 0xA5 (sync)
//   byte 1     : 0x84 (command)
//   bytes 2..3 : 23, 0 (little-endian payload length)
//   byte 4     : predicted_digit (0..9)
//   bytes 5..24: 10 signed INT16 class scores (little-endian)
//   byte 25    : hw_status_flags (sticky hardware error indicators)
//   byte 26    : 0x00 (reserved)
//   bytes 27..28: CRC-16/CCITT-FALSE over bytes 1..26 (little-endian)
//
// Captures L3 scores one-by-one into a 16x16 synchronous RAM (infers 1 SB_RAM40_4K)
// to minimize LUT and FF utilization on iCE40UP5K.
module tnn_result_uart_final #(
    parameter integer CLKS_PER_BIT = 104,
    parameter integer MAX_ACC_W = 19,
    parameter integer NUM_CLASSES = 10
) (
    input  logic                        clk,
    input  logic                        rst,
    input  logic                        score_valid,
    input  logic [3:0]                  score_idx,
    input  logic signed [MAX_ACC_W-1:0] score_val,
    input  logic                        argmax_valid,
    input  logic [3:0]                  predicted_digit,
    input  logic [7:0]                  hw_status_flags,
    output logic                        uart_tx_pin,
    output logic                        stream_busy,
    output logic                        stream_done,
    output logic                        capture_overflow
);
    localparam integer PACKET_BYTES = 29;

    localparam [1:0] ST_IDLE     = 2'd0;
    localparam [1:0] ST_TX_RD    = 2'd1;
    localparam [1:0] ST_TX_START = 2'd2;
    localparam [1:0] ST_TX_WAIT  = 2'd3;

    logic [1:0] state;

    logic [15:0] score_mem [0:15];
    logic [15:0] score_rd_data;

    logic [3:0]  digit_latched;
    logic [7:0]  status_latched;
    logic [4:0]  tx_index;
    logic [15:0] packet_crc;

    logic [7:0]  tx_data;
    logic        tx_start, tx_busy, tx_done;
    logic [7:0]  cur_byte;

    function automatic [15:0] crc16_byte(input logic [15:0] crc_in, input logic [7:0] data);
        logic [15:0] c;
        integer b;
        begin
            c = crc_in ^ {data, 8'h00};
            for (b = 0; b < 8; b = b + 1) begin
                if (c[15]) c = (c << 1) ^ 16'h1021;
                else       c = c << 1;
            end
            crc16_byte = c;
        end
    endfunction

    function automatic [15:0] sat_i16(input logic signed [MAX_ACC_W-1:0] val);
        begin
            if (val > 32767)
                sat_i16 = 16'h7FFF;
            else if (val < -32768)
                sat_i16 = 16'h8000;
            else
                sat_i16 = val[15:0];
        end
    endfunction

    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) result_uart_tx (
        .clk(clk), .rst(rst), .data_in(tx_data), .start(tx_start),
        .tx(uart_tx_pin), .busy(tx_busy), .done(tx_done)
    );

    assign stream_busy = (state != ST_IDLE);

    logic [4:0] score_offset;
    logic [3:0] score_rd_idx;
    assign score_offset = tx_index - 5'd5;
    assign score_rd_idx = (tx_index >= 5'd5 && tx_index <= 5'd24) ? score_offset[4:1] : 4'd0;

    always_ff @(posedge clk) begin
        if (score_valid && (state == ST_IDLE)) begin
            score_mem[score_idx] <= sat_i16(score_val);
        end
        if (state == ST_TX_RD) begin
            score_rd_data <= score_mem[score_rd_idx];
        end
    end

    always_comb begin
        case (tx_index)
            5'd0:  cur_byte = 8'hA5;
            5'd1:  cur_byte = 8'h84;
            5'd2:  cur_byte = 8'd23;
            5'd3:  cur_byte = 8'h00;
            5'd4:  cur_byte = {4'b0000, digit_latched};
            5'd25: cur_byte = status_latched;
            5'd26: cur_byte = 8'h00;
            5'd27: cur_byte = packet_crc[7:0];
            5'd28: cur_byte = packet_crc[15:8];
            default: begin
                if (score_offset[0] == 1'b0)
                    cur_byte = score_rd_data[7:0];
                else
                    cur_byte = score_rd_data[15:8];
            end
        endcase
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            state            <= ST_IDLE;
            digit_latched    <= 4'd0;
            status_latched   <= 8'd0;
            tx_index         <= 5'd0;
            packet_crc       <= 16'hFFFF;
            tx_data          <= 8'd0;
            tx_start         <= 1'b0;
            stream_done      <= 1'b0;
            capture_overflow <= 1'b0;
        end else begin
            tx_start    <= 1'b0;
            stream_done <= 1'b0;

            if ((argmax_valid || score_valid) && (state != ST_IDLE)) begin
                capture_overflow <= 1'b1;
            end

            case (state)
                ST_IDLE: begin
                    if (argmax_valid) begin
                        digit_latched  <= predicted_digit;
                        status_latched <= hw_status_flags;
                        tx_index       <= 5'd0;
                        packet_crc     <= 16'hFFFF;
                        state          <= ST_TX_RD;
                    end
                end

                ST_TX_RD: begin
                    state <= ST_TX_START;
                end

                ST_TX_START: begin
                    if (!tx_busy) begin
                        tx_data  <= cur_byte;
                        tx_start <= 1'b1;
                        if (tx_index == 5'd1) begin
                            packet_crc <= crc16_byte(16'hFFFF, cur_byte);
                        end else if ((tx_index >= 5'd2) && (tx_index <= 5'd26)) begin
                            packet_crc <= crc16_byte(packet_crc, cur_byte);
                        end
                        state <= ST_TX_WAIT;
                    end
                end

                ST_TX_WAIT: begin
                    if (tx_done) begin
                        if (tx_index == PACKET_BYTES - 1) begin
                            state       <= ST_IDLE;
                            stream_done <= 1'b1;
                        end else begin
                            tx_index <= tx_index + 5'd1;
                            state    <= ST_TX_RD;
                        end
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
