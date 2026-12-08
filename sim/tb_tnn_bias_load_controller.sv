`timescale 1ns/1ps

module tb_tnn_bias_load_controller;

    logic clk = 0;
    always #5 clk = ~clk;

    logic rst = 1;
    logic packet_valid = 0;
    logic [7:0] packet_command = 0;
    logic [15:0] packet_length = 0;
    logic [7:0] payload_data = 0;
    logic payload_valid = 0;
    wire payload_ready;

    wire wr_en;
    wire [7:0] wr_index;
    wire [31:0] wr_data;
    wire packet_accepted;
    wire packet_rejected;
    wire load_done;
    wire busy;

    reg [31:0] bias_mem [0:255];
    integer writes = 0;
    integer accepted = 0;
    integer rejected = 0;
    integer done_count = 0;

    tnn_bias_load_controller dut (
        .clk(clk), .rst(rst),
        .packet_valid(packet_valid),
        .packet_command(packet_command),
        .packet_length(packet_length),
        .payload_data(payload_data),
        .payload_valid(payload_valid),
        .payload_ready(payload_ready),
        .wr_en(wr_en), .wr_index(wr_index), .wr_data(wr_data),
        .packet_accepted(packet_accepted),
        .packet_rejected(packet_rejected),
        .load_done(load_done), .busy(busy)
    );

    always @(posedge clk) begin
        if (!rst) begin
            if (wr_en) begin
                bias_mem[wr_index] <= wr_data;
                writes <= writes + 1;
                $display("BIAS WRITE index=%0d data=0x%08x", wr_index, wr_data);
            end
            if (packet_accepted) accepted <= accepted + 1;
            if (packet_rejected) rejected <= rejected + 1;
            if (load_done) done_count <= done_count + 1;
        end
    end

    task automatic send_payload_byte(input [7:0] value);
        begin
            @(negedge clk);
            payload_data = value;
            payload_valid = 1;
            do @(posedge clk); while (!payload_ready);
            @(negedge clk);
            payload_valid = 0;
        end
    endtask

    task automatic begin_packet(input [15:0] length);
        begin
            // The decoder presents packet_valid with payload byte 0.
            // Hold that byte until the loader leaves IDLE and asserts ready.
            @(negedge clk);
            packet_command = 8'h03;
            packet_length = length;
            packet_valid = 1;
            payload_data = 8'd10; // start index low byte
            payload_valid = 1;

            @(negedge clk);
            packet_valid = 0;

            while (!payload_ready)
                @(negedge clk);

            // Consume the first byte on the next rising edge.
            @(negedge clk);
            payload_valid = 0;
        end
    endtask

    initial begin
        repeat (4) @(posedge clk);
        rst = 0;

        // start index 10, count 2, then signed INT32 values:
        // +123456 = 0x0001E240, -42 = 0xFFFFFFD6.
        begin_packet(16'd11);
        send_payload_byte(8'd0); // start high
        send_payload_byte(8'd2); // count
        send_payload_byte(8'h40);
        send_payload_byte(8'hE2);
        send_payload_byte(8'h01);
        send_payload_byte(8'h00);
        send_payload_byte(8'hD6);
        send_payload_byte(8'hFF);
        send_payload_byte(8'hFF);
        send_payload_byte(8'hFF);

        repeat (3) @(posedge clk);
        if (writes != 2 || accepted != 1 || rejected != 0 || done_count != 1)
            $fatal(1, "valid packet counters mismatch: writes=%0d accepted=%0d rejected=%0d done=%0d",
                   writes, accepted, rejected, done_count);
        if (bias_mem[10] !== 32'h0001E240)
            $fatal(1, "bias[10] mismatch: %08x", bias_mem[10]);
        if (bias_mem[11] !== 32'hFFFFFFD6)
            $fatal(1, "bias[11] mismatch: %08x", bias_mem[11]);

        $display("PASS: bias[10]=0x%08x bias[11]=0x%08x", bias_mem[10], bias_mem[11]);
        $display("STAGE 8A BIAS LOADER TEST PASSED");
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "GLOBAL TIMEOUT");
    end

endmodule
