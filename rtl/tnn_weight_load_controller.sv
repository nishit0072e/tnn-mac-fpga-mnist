`timescale 1ns/1ps

// Validated LOAD_WEIGHTS packet consumer (CMD 0x02).
//
// LOAD_WEIGHTS payload format (all multi-byte fields little-endian):
//   byte 0      : bank index (0..3)
//   bytes 1..2  : starting 16-bit word address
//   byte 3      : number of 16-bit words (1..30)
//   bytes 4..   : word data, low byte first, then high byte
//
// Back-pressure is essential: uart_packet_decoder asserts packet_valid and the
// first payload_valid together. While in ST_IDLE or ST_DONE, payload_ready=0
// holds byte 0 until ST_HEADER is active.

module tnn_weight_load_controller #(
    parameter integer BANK_COUNT = 4,
    parameter integer BANK_DEPTH_WORDS = 6272,
    parameter integer MAX_WORDS_PER_PACKET = 30,
    parameter [7:0] CMD_LOAD_WEIGHTS = 8'h02
) (
    input  logic        clk,
    input  logic        rst,

    input  logic        packet_valid,
    input  logic [7:0]  packet_command,
    input  logic [15:0] packet_length,

    input  logic [7:0]  payload_data,
    input  logic        payload_valid,
    output logic        payload_ready,

    output logic        wr_en,
    output logic [1:0]  wr_bank,
    output logic [13:0] wr_addr,
    output logic [15:0] wr_data,

    output logic        packet_accepted,
    output logic        packet_rejected,
    output logic        load_done,
    output logic        busy
);

    localparam [2:0] ST_IDLE    = 3'd0;
    localparam [2:0] ST_HEADER  = 3'd1;
    localparam [2:0] ST_DATA_LO = 3'd2;
    localparam [2:0] ST_DATA_HI = 3'd3;
    localparam [2:0] ST_DRAIN   = 3'd4;
    localparam [2:0] ST_DONE    = 3'd5;

    logic [2:0] state;

    logic [2:0] header_index;
    logic [1:0] bank_reg;
    logic [13:0] start_addr_reg;
    logic [7:0] word_count_reg;
    logic [7:0] words_written;
    logic [7:0] low_byte_reg;
    logic [15:0] current_addr;
    logic [15:0] expected_payload_length;
    logic header_ok;
    logic transaction_rejected;

    assign payload_ready = (state != ST_IDLE) && (state != ST_DONE);
    assign busy = (state != ST_IDLE) && (state != ST_DONE);

    always_ff @(posedge clk) begin
        if (rst) begin
            state                   <= ST_IDLE;
            header_index            <= '0;
            bank_reg                <= '0;
            start_addr_reg          <= '0;
            word_count_reg          <= '0;
            words_written           <= '0;
            low_byte_reg            <= '0;
            current_addr            <= '0;
            expected_payload_length <= '0;
            header_ok               <= 1'b0;
            transaction_rejected    <= 1'b0;
            wr_en                   <= 1'b0;
            wr_bank                 <= '0;
            wr_addr                 <= '0;
            wr_data                 <= '0;
            packet_accepted         <= 1'b0;
            packet_rejected         <= 1'b0;
            load_done               <= 1'b0;
        end else begin
            wr_en           <= 1'b0;
            packet_accepted <= 1'b0;
            packet_rejected <= 1'b0;
            load_done       <= 1'b0;

            if (packet_valid) begin
                if (state != ST_IDLE) begin
                    transaction_rejected <= 1'b1;
                    state <= ST_DRAIN;
                end else if (packet_command != CMD_LOAD_WEIGHTS ||
                             packet_length < 4 || packet_length > 64) begin
                    state <= ST_DRAIN;
                    transaction_rejected <= 1'b1;
                end else begin
                    state <= ST_HEADER;
                    header_index <= 0;
                    words_written <= 0;
                    transaction_rejected <= 1'b0;
                    expected_payload_length <= packet_length;
                    header_ok <= 1'b1;
                end
            end

            if (payload_valid && payload_ready) begin
                case (state)
                    ST_HEADER: begin
                        case (header_index)
                            0: begin
                                if (payload_data > 3) begin
                                    header_ok <= 1'b0;
                                    transaction_rejected <= 1'b1;
                                end
                                bank_reg <= payload_data[1:0];
                            end
                            1: start_addr_reg[7:0] <= payload_data;
                            2: begin
                                if (payload_data[7:6] != 2'b00) begin
                                    header_ok <= 1'b0;
                                    transaction_rejected <= 1'b1;
                                end
                                start_addr_reg[13:8] <= payload_data[5:0];
                            end
                            3: begin
                                word_count_reg <= payload_data;
                                if (payload_data == 0 ||
                                    payload_data > MAX_WORDS_PER_PACKET ||
                                    expected_payload_length != (4 + (payload_data * 2))) begin
                                    header_ok <= 1'b0;
                                    transaction_rejected <= 1'b1;
                                end
                                if (({2'b00, start_addr_reg} + payload_data) >
                                    BANK_DEPTH_WORDS) begin
                                    header_ok <= 1'b0;
                                    transaction_rejected <= 1'b1;
                                end
                                current_addr <= {2'b00, start_addr_reg};
                            end
                        endcase

                        if (header_index == 3) begin
                            header_index <= 0;
                            if (header_ok && !transaction_rejected &&
                                payload_data != 0 &&
                                payload_data <= MAX_WORDS_PER_PACKET &&
                                expected_payload_length == (4 + (payload_data * 2)) &&
                                (({2'b00, start_addr_reg} + payload_data) <= BANK_DEPTH_WORDS)) begin
                                state <= ST_DATA_LO;
                                packet_accepted <= 1'b1;
                            end else begin
                                state <= ST_DRAIN;
                            end
                        end else begin
                            header_index <= header_index + 1'b1;
                        end
                    end

                    ST_DATA_LO: begin
                        low_byte_reg <= payload_data;
                        state <= ST_DATA_HI;
                    end

                    ST_DATA_HI: begin
                        wr_en   <= 1'b1;
                        wr_bank <= bank_reg;
                        wr_addr <= current_addr[13:0];
                        wr_data <= {payload_data, low_byte_reg};
                        current_addr <= current_addr + 1'b1;
                        words_written <= words_written + 1'b1;
                        if (words_written + 1'b1 == word_count_reg)
                            state <= ST_DRAIN;
                        else
                            state <= ST_DATA_LO;
                    end

                    ST_DRAIN: begin
                        // Consume remaining payload bytes without writing.
                    end

                    default: begin
                    end
                endcase
            end

            if (state == ST_DRAIN && !payload_valid) begin
                if (transaction_rejected)
                    packet_rejected <= 1'b1;
                else
                    load_done <= 1'b1;
                state <= ST_DONE;
            end

            if (state == ST_DONE) begin
                state <= ST_IDLE;
                transaction_rejected <= 1'b0;
                header_ok <= 1'b0;
            end
        end
    end

endmodule
