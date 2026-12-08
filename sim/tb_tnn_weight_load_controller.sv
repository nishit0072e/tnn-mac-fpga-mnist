`timescale 1ns/1ps

module tb_tnn_weight_load_controller;

    logic clk = 1'b0;
    logic rst = 1'b1;

    logic packet_valid = 1'b0;
    logic [7:0] packet_command = 8'h00;
    logic [15:0] packet_length = 16'd0;
    logic [7:0] payload_data = 8'h00;
    logic payload_valid = 1'b0;
    logic payload_ready;

    logic wr_en;
    logic [1:0] wr_bank;
    logic [13:0] wr_addr;
    logic [15:0] wr_data;
    logic packet_accepted, packet_rejected, load_done, busy;

    integer errors = 0;
    integer writes = 0;
    logic [15:0] model_mem [0:3][0:6271];

    always #5 clk = ~clk;

    tnn_weight_load_controller dut (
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
        .load_done(load_done), .busy(busy)
    );

    always @(posedge clk) begin
        if (wr_en) begin
            model_mem[wr_bank][wr_addr] <= wr_data;
            writes = writes + 1;
            $display("WRITE bank=%0d addr=%0d data=0x%04X",
                     wr_bank, wr_addr, wr_data);
        end
        if (packet_rejected)
            $display("LOAD packet rejected");
        if (load_done)
            $display("LOAD packet completed");
    end

    task automatic pulse_packet(input [7:0] cmd, input [15:0] len);
        begin
            @(negedge clk);
            packet_command = cmd;
            packet_length = len;
            packet_valid = 1'b1;
            @(negedge clk);
            packet_valid = 1'b0;
        end
    endtask

    task automatic send_payload(input [7:0] value);
        begin
            @(negedge clk);
            payload_data = value;
            payload_valid = 1'b1;
            @(negedge clk);
            payload_valid = 1'b0;
            payload_data = 8'h00;
        end
    endtask

    initial begin
        repeat (5) @(posedge clk);
        rst = 1'b0;
        repeat (2) @(posedge clk);

        // LOAD_WEIGHTS: bank 2, start word address 100, 3 words.
        pulse_packet(8'h02, 16'd10);
        send_payload(8'd2);       // bank
        send_payload(8'd100);     // start address low
        send_payload(8'd0);       // start address high
        send_payload(8'd3);       // word count
        send_payload(8'h34); send_payload(8'h12); // 0x1234
        send_payload(8'hCD); send_payload(8'hAB); // 0xABCD
        send_payload(8'hEF); send_payload(8'hBE); // 0xBEEF

        repeat (5) @(posedge clk);

        if (writes != 3) begin
            $display("ERROR: expected 3 writes, observed %0d", writes);
            errors = errors + 1;
        end
        if (model_mem[2][100] !== 16'h1234 ||
            model_mem[2][101] !== 16'hABCD ||
            model_mem[2][102] !== 16'hBEEF) begin
            $display("ERROR: memory contents do not match");
            errors = errors + 1;
        end

        // Invalid bank should reject and perform no writes.
        pulse_packet(8'h02, 16'd6);
        send_payload(8'd4);
        send_payload(8'd0);
        send_payload(8'd0);
        send_payload(8'd1);
        send_payload(8'hAA);
        send_payload(8'h55);
        repeat (5) @(posedge clk);

        if (writes != 3) begin
            $display("ERROR: invalid bank caused a memory write");
            errors = errors + 1;
        end

        if (errors == 0)
            $display("WEIGHT LOAD CONTROLLER TEST PASSED");
        else
            $display("WEIGHT LOAD CONTROLLER TEST FAILED: %0d errors", errors);

        $finish;
    end

    initial begin
        #100000;
        $display("TIMEOUT");
        $finish;
    end

endmodule
