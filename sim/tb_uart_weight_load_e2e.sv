`timescale 1ns/1ps

module tb_uart_weight_load_e2e;

    localparam integer CLKS_PER_BIT = 104;

    logic clk = 1'b0;
    logic rst = 1'b1;
    logic serial_rx = 1'b1;

    logic [7:0] rx_byte;
    logic rx_valid;
    logic framing_error;

    logic packet_valid;
    logic [7:0] packet_command;
    logic [15:0] packet_length;
    logic [7:0] payload_data;
    logic payload_valid;
    logic payload_ready;
    logic packet_done;
    logic crc_error, length_error, framing_drop;

    logic wr_en;
    logic [1:0] wr_bank;
    logic [13:0] wr_addr;
    logic [15:0] wr_data;
    logic packet_accepted, packet_rejected, load_done, load_busy;

    logic [15:0] model_mem [0:3][0:6271];
    integer write_count = 0;
    integer accepted_count = 0;
    integer rejected_count = 0;
    integer crc_error_count = 0;
    integer errors = 0;
    integer i, b;

    always #5 clk = ~clk;

    uart_rx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_uart_rx (
        .clk(clk), .rst(rst), .rx(serial_rx),
        .data_out(rx_byte), .data_valid(rx_valid),
        .framing_error(framing_error)
    );

    uart_packet_decoder #(.MAX_PAYLOAD_BYTES(64)) u_decoder (
        .clk(clk), .rst(rst),
        .rx_data(rx_byte), .rx_valid(rx_valid),
        .packet_valid(packet_valid),
        .packet_command(packet_command),
        .packet_length(packet_length),
        .payload_data(payload_data),
        .payload_valid(payload_valid),
        .payload_ready(payload_ready),
        .packet_done(packet_done),
        .crc_error(crc_error),
        .length_error(length_error),
        .framing_drop(framing_drop)
    );

    tnn_weight_load_controller u_loader (
        .clk(clk), .rst(rst),
        .packet_valid(packet_valid),
        .packet_command(packet_command),
        .packet_length(packet_length),
        .payload_data(payload_data),
        .payload_valid(payload_valid),
        .payload_ready(payload_ready),
        .wr_en(wr_en), .wr_bank(wr_bank),
        .wr_addr(wr_addr), .wr_data(wr_data),
        .packet_accepted(packet_accepted),
        .packet_rejected(packet_rejected),
        .load_done(load_done), .busy(load_busy)
    );

    // Behavioral four-bank, 16-bit memory model.
    always @(posedge clk) begin
        if (wr_en) begin
            model_mem[wr_bank][wr_addr] <= wr_data;
            write_count = write_count + 1;
            $display("MEM WRITE bank=%0d addr=%0d data=0x%04X",
                     wr_bank, wr_addr, wr_data);
        end
        if (packet_accepted) accepted_count = accepted_count + 1;
        if (packet_rejected) rejected_count = rejected_count + 1;
        if (crc_error) crc_error_count = crc_error_count + 1;
        if (framing_error) begin
            $display("ERROR: UART framing error");
            errors = errors + 1;
        end
    end

    function automatic [15:0] crc16_byte(
        input [15:0] crc_in,
        input [7:0] data
    );
        reg [15:0] c;
        integer k;
        begin
            c = crc_in ^ {data, 8'h00};
            for (k = 0; k < 8; k = k + 1)
                c = c[15] ? ((c << 1) ^ 16'h1021) : (c << 1);
            crc16_byte = c;
        end
    endfunction

    task automatic send_uart_byte(input [7:0] value);
        integer bitno;
        begin
            serial_rx = 1'b0;
            repeat (CLKS_PER_BIT) @(negedge clk);
            for (bitno = 0; bitno < 8; bitno = bitno + 1) begin
                serial_rx = value[bitno];
                repeat (CLKS_PER_BIT) @(negedge clk);
            end
            serial_rx = 1'b1;
            repeat (CLKS_PER_BIT) @(negedge clk);
        end
    endtask

    task automatic send_load_packet(
        input [1:0] bank,
        input [15:0] start_addr,
        input [7:0] word_count,
        input bit corrupt_crc
    );
        reg [15:0] crc;
        reg [15:0] final_crc;
        reg [7:0] payload [0:9];
        integer n;
        begin
            payload[0] = {6'b0, bank};
            payload[1] = start_addr[7:0];
            payload[2] = start_addr[15:8];
            payload[3] = word_count;
            payload[4] = 8'h34; payload[5] = 8'h12;
            payload[6] = 8'hCD; payload[7] = 8'hAB;
            payload[8] = 8'hEF; payload[9] = 8'hBE;

            crc = 16'hFFFF;
            send_uart_byte(8'hA5);
            send_uart_byte(8'h02);
            crc = crc16_byte(crc, 8'h02);
            send_uart_byte(8'd10);
            crc = crc16_byte(crc, 8'd10);
            send_uart_byte(8'd0);
            crc = crc16_byte(crc, 8'd0);

            for (n = 0; n < 10; n = n + 1) begin
                send_uart_byte(payload[n]);
                crc = crc16_byte(crc, payload[n]);
            end

            final_crc = corrupt_crc ? (crc ^ 16'h0001) : crc;
            send_uart_byte(final_crc[7:0]);
            send_uart_byte(final_crc[15:8]);
            repeat (CLKS_PER_BIT * 3) @(negedge clk);
        end
    endtask

    initial begin
        for (b = 0; b < 4; b = b + 1)
            for (i = 0; i < 6272; i = i + 1)
                model_mem[b][i] = 16'h0000;

        repeat (10) @(negedge clk);
        rst = 1'b0;
        repeat (10) @(negedge clk);

        $display("Sending valid LOAD_WEIGHTS packet over simulated UART...");
        send_load_packet(2, 16'd100, 8'd3, 1'b0);
        repeat (10) @(negedge clk);

        if (write_count != 3) begin
            $display("ERROR: expected 3 writes, got %0d", write_count);
            errors = errors + 1;
        end
        if (model_mem[2][100] !== 16'h1234 ||
            model_mem[2][101] !== 16'hABCD ||
            model_mem[2][102] !== 16'hBEEF) begin
            $display("ERROR: loaded memory data mismatch");
            errors = errors + 1;
        end
        if (accepted_count != 1) begin
            $display("ERROR: expected one accepted load, got %0d", accepted_count);
            errors = errors + 1;
        end

        $display("Sending CRC-corrupted LOAD_WEIGHTS packet...");
        send_load_packet(1, 16'd200, 8'd3, 1'b1);
        repeat (10) @(negedge clk);

        if (crc_error_count != 1) begin
            $display("ERROR: corrupted packet CRC not detected (%0d)", crc_error_count);
            errors = errors + 1;
        end
        if (write_count != 3) begin
            $display("ERROR: corrupted packet caused writes; total=%0d", write_count);
            errors = errors + 1;
        end

        if (errors == 0)
            $display("UART -> PACKET -> WEIGHT LOADER E2E TEST PASSED");
        else
            $display("UART E2E TEST FAILED: %0d errors", errors);

        $display("Writes=%0d Accepted=%0d Rejected=%0d CRC_errors=%0d",
                 write_count, accepted_count, rejected_count, crc_error_count);
        $finish;
    end

    initial begin
        #100000000;
        $display("TIMEOUT");
        $finish;
    end

endmodule
