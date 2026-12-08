`timescale 1ns/1ps

module tb_tnn_full_l1_l2_l3_inference;

    localparam integer MAX_ACC_W = 19;
    localparam integer BIAS_W = 32;
    localparam integer MAX_FAN_IN = 784;
    localparam integer CLKS_PER_BIT = 8;
    localparam integer NUM_CHUNKS = 13;

    logic clk = 1'b0;
    always #5 clk = ~clk;

    logic rst = 1'b1;
    logic uart_rx_pin = 1'b1;
    logic start = 1'b0;

    wire engine_busy, engine_done;
    wire output_valid;
    wire [7:0] output_neuron;
    wire invalid_weight_seen;

    wire uart_framing_error, packet_crc_error, packet_length_error;
    wire load_packet_accepted, load_packet_rejected, load_done, load_busy;
    wire bias_packet_accepted, bias_packet_rejected, bias_load_done, bias_load_busy;
    wire activation_packet_accepted, activation_packet_rejected;
    wire activation_load_done, activation_load_busy;

    wire uart_tx_pin;
    wire result_stream_busy, result_stream_done, result_capture_overflow;
    wire [7:0] hw_status_flags;

    reg [7:0] received_byte;
    reg [7:0] packet_bytes [0:28];
    reg [15:0] rx_crc, calc_crc;

    integer accepted_act_count = 0;
    integer rejected_act_count = 0;
    integer accepted_wt_count = 0;
    integer rejected_wt_count = 0;
    integer accepted_bias_count = 0;
    integer rejected_bias_count = 0;
    integer crc_error_count = 0;
    integer packet_count = 0;
    integer packet_byte_count = 0;
    integer b;
    reg activation_done_seen = 1'b0;
    reg result_done_seen = 1'b0;

    // 2 images * 784 pixels
    reg [7:0] all_activations [0:1567];
    reg [7:0] activation_image [0:783];

    // Weight/bias data arrays for UART loading
    reg [15:0] l1_bank0_words [0:6271];
    reg [15:0] l1_bank1_words [0:6271];
    reg [15:0] l1_bank2_words [0:6271];
    reg [15:0] l1_bank3_words [0:6271];
    reg [15:0] l2_bank0_words [0:1023];
    reg [15:0] l2_bank1_words [0:1023];
    reg [15:0] l2_bank2_words [0:1023];
    reg [15:0] l2_bank3_words [0:1023];
    reg [15:0] l3_bank0_words [0:159];
    reg [31:0] l1_biases [0:255];
    reg [31:0] l2_biases [0:127];
    reg [31:0] l3_biases [0:9];
    reg [31:0] all_biases [0:393];

    reg [3:0] predicted_digit;
    reg signed [15:0] class_scores [0:9];
    reg [7:0] rx_hw_status;
    integer timeout_cycles;

    // Expected outputs from Python fixed-point reference:
    // Image 0 (label 1): [-554, 975, 148, -343, -151, -607, -392, 244, 0, -693]
    // Image 1 (label 4): [-915, -747, -307, -904, 1598, -630, -476, -169, 34, 219]
    integer expected_scores_img0 [0:9];
    integer expected_scores_img1 [0:9];

    reg [15:0] wt_chunk [0:29];
    reg [31:0] bias_chunk [0:14];

    task automatic send_uart_byte(input [7:0] value);
        integer bit_idx;
        begin
            uart_rx_pin = 1'b0;
            repeat (CLKS_PER_BIT) @(negedge clk);
            for (bit_idx = 0; bit_idx < 8; bit_idx = bit_idx + 1) begin
                uart_rx_pin = value[bit_idx];
                repeat (CLKS_PER_BIT) @(negedge clk);
            end
            uart_rx_pin = 1'b1;
            repeat (CLKS_PER_BIT) @(negedge clk);
        end
    endtask

    function automatic [15:0] crc16_byte(input [15:0] crc_in, input [7:0] data);
        integer bit_index;
        reg [15:0] c;
        begin
            c = crc_in ^ {data, 8'h00};
            for (bit_index = 0; bit_index < 8; bit_index = bit_index + 1)
                if (c[15]) c = (c << 1) ^ 16'h1021;
                else       c = (c << 1);
            crc16_byte = c;
        end
    endfunction

    task automatic send_weight_packet(
        input [1:0] bank,
        input [13:0] start_addr,
        input [7:0] word_count
    );
        integer j;
        reg [15:0] crc;
        reg [7:0] len_lo, len_hi;
        begin
            len_lo = (4 + word_count * 2) & 8'hff;
            len_hi = (4 + word_count * 2) >> 8;
            crc = 16'hffff;
            crc = crc16_byte(crc, 8'h02);
            crc = crc16_byte(crc, len_lo);
            crc = crc16_byte(crc, len_hi);
            crc = crc16_byte(crc, {6'b0, bank});
            crc = crc16_byte(crc, start_addr[7:0]);
            crc = crc16_byte(crc, {2'b0, start_addr[13:8]});
            crc = crc16_byte(crc, word_count);
            for (j = 0; j < word_count; j = j + 1) begin
                crc = crc16_byte(crc, wt_chunk[j][7:0]);
                crc = crc16_byte(crc, wt_chunk[j][15:8]);
            end

            send_uart_byte(8'ha5);
            send_uart_byte(8'h02);
            send_uart_byte(len_lo);
            send_uart_byte(len_hi);
            send_uart_byte({6'b0, bank});
            send_uart_byte(start_addr[7:0]);
            send_uart_byte({2'b0, start_addr[13:8]});
            send_uart_byte(word_count);
            for (j = 0; j < word_count; j = j + 1) begin
                send_uart_byte(wt_chunk[j][7:0]);
                send_uart_byte(wt_chunk[j][15:8]);
            end
            send_uart_byte(crc[7:0]);
            send_uart_byte(crc[15:8]);
        end
    endtask

    task automatic send_bias_packet(
        input [15:0] start_index,
        input [7:0] count
    );
        integer j;
        reg [15:0] crc;
        reg [7:0] len_lo, len_hi;
        begin
            len_lo = (3 + count * 4) & 8'hff;
            len_hi = (3 + count * 4) >> 8;
            crc = 16'hffff;
            crc = crc16_byte(crc, 8'h03);
            crc = crc16_byte(crc, len_lo);
            crc = crc16_byte(crc, len_hi);
            crc = crc16_byte(crc, start_index[7:0]);
            crc = crc16_byte(crc, start_index[15:8]);
            crc = crc16_byte(crc, count);
            for (j = 0; j < count; j = j + 1) begin
                crc = crc16_byte(crc, bias_chunk[j][7:0]);
                crc = crc16_byte(crc, bias_chunk[j][15:8]);
                crc = crc16_byte(crc, bias_chunk[j][23:16]);
                crc = crc16_byte(crc, bias_chunk[j][31:24]);
            end

            send_uart_byte(8'ha5);
            send_uart_byte(8'h03);
            send_uart_byte(len_lo);
            send_uart_byte(len_hi);
            send_uart_byte(start_index[7:0]);
            send_uart_byte(start_index[15:8]);
            send_uart_byte(count);
            for (j = 0; j < count; j = j + 1) begin
                send_uart_byte(bias_chunk[j][7:0]);
                send_uart_byte(bias_chunk[j][15:8]);
                send_uart_byte(bias_chunk[j][23:16]);
                send_uart_byte(bias_chunk[j][31:24]);
            end
            send_uart_byte(crc[7:0]);
            send_uart_byte(crc[15:8]);
        end
    endtask

    task automatic send_activation_packet(
        input [15:0] start_index,
        input integer count
    );
        integer j;
        reg [15:0] crc;
        reg [7:0] len_lo, len_hi;
        begin
            len_lo = (3 + count) & 8'hff;
            len_hi = (3 + count) >> 8;
            crc = 16'hffff;
            crc = crc16_byte(crc, 8'h06);
            crc = crc16_byte(crc, len_lo);
            crc = crc16_byte(crc, len_hi);
            crc = crc16_byte(crc, start_index[7:0]);
            crc = crc16_byte(crc, start_index[15:8]);
            crc = crc16_byte(crc, count[7:0]);
            for (j = 0; j < count; j = j + 1)
                crc = crc16_byte(crc, activation_image[start_index + j]);

            send_uart_byte(8'ha5);
            send_uart_byte(8'h06);
            send_uart_byte(len_lo);
            send_uart_byte(len_hi);
            send_uart_byte(start_index[7:0]);
            send_uart_byte(start_index[15:8]);
            send_uart_byte(count[7:0]);
            for (j = 0; j < count; j = j + 1)
                send_uart_byte(activation_image[start_index + j]);
            send_uart_byte(crc[7:0]);
            send_uart_byte(crc[15:8]);
        end
    endtask

    task automatic send_start_packet;
        reg [15:0] crc;
        begin
            crc = 16'hffff;
            crc = crc16_byte(crc, 8'h05);
            crc = crc16_byte(crc, 8'h01);
            crc = crc16_byte(crc, 8'h00);
            crc = crc16_byte(crc, 8'h00);

            send_uart_byte(8'ha5);
            send_uart_byte(8'h05);
            send_uart_byte(8'h01);
            send_uart_byte(8'h00);
            send_uart_byte(8'h00);
            send_uart_byte(crc[7:0]);
            send_uart_byte(crc[15:8]);
        end
    endtask

    task automatic receive_uart_byte;
        integer bit_number;
        begin
            @(negedge uart_tx_pin);
            repeat (CLKS_PER_BIT + (CLKS_PER_BIT / 2)) @(negedge clk);
            received_byte = 8'h00;
            for (bit_number = 0; bit_number < 8; bit_number = bit_number + 1) begin
                received_byte[bit_number] = uart_tx_pin;
                repeat (CLKS_PER_BIT) @(negedge clk);
            end
            if (uart_tx_pin !== 1'b1)
                $fatal(1, "UART TX stop-bit framing error");
            repeat (CLKS_PER_BIT / 2) @(negedge clk);
        end
    endtask

    task automatic capture_and_check_result(
        input integer expected_digit,
        input integer use_img1
    );
        integer i;
        begin
            for (b = 0; b < 29; b = b + 1) begin
                receive_uart_byte();
                packet_bytes[b] = received_byte;
                packet_byte_count = packet_byte_count + 1;
            end

            if (packet_bytes[0] !== 8'hA5)
                $fatal(1, "Packet: bad sync %02x", packet_bytes[0]);
            if (packet_bytes[1] !== 8'h84)
                $fatal(1, "Packet: bad command %02x (expected 84)", packet_bytes[1]);
            if (packet_bytes[2] !== 8'd23 || packet_bytes[3] !== 8'h00)
                $fatal(1, "Packet: bad payload length %02x%02x", packet_bytes[3], packet_bytes[2]);

            calc_crc = 16'hFFFF;
            for (i = 1; i <= 26; i = i + 1)
                calc_crc = crc16_byte(calc_crc, packet_bytes[i]);
            rx_crc = {packet_bytes[28], packet_bytes[27]};
            if (calc_crc !== rx_crc)
                $fatal(1, "CRC mismatch: received=%04x calculated=%04x", rx_crc, calc_crc);

            predicted_digit = packet_bytes[4] & 4'hF;
            for (i = 0; i < 10; i = i + 1)
                class_scores[i] = $signed({packet_bytes[6 + i*2], packet_bytes[5 + i*2]});
            rx_hw_status = packet_bytes[25];

            $display("PREDICTED DIGIT: %0d (expected %0d), hw_status=%02x",
                predicted_digit, expected_digit, rx_hw_status);
            for (i = 0; i < 10; i = i + 1)
                $display("  Class %0d score: %0d", i, class_scores[i]);

            if (predicted_digit !== expected_digit[3:0])
                $fatal(1, "Predicted digit mismatch: got %0d expected %0d", predicted_digit, expected_digit);
            if (rx_hw_status !== 8'h00)
                $fatal(1, "Non-zero hardware status flags: %02x", rx_hw_status);

            for (i = 0; i < 10; i = i + 1) begin
                if (use_img1) begin
                    if (class_scores[i] !== expected_scores_img1[i])
                        $fatal(1, "Img1 score[%0d] mismatch: got %0d expected %0d",
                            i, class_scores[i], expected_scores_img1[i]);
                end else begin
                    if (class_scores[i] !== expected_scores_img0[i])
                        $fatal(1, "Img0 score[%0d] mismatch: got %0d expected %0d",
                            i, class_scores[i], expected_scores_img0[i]);
                end
            end

            packet_count = packet_count + 1;
        end
    endtask

    tnn_multi_layer_accelerator_top #(
        .USE_SPRAM(1),
        .ENABLE_UART_ACTIVATIONS(1),
        .CLKS_PER_BIT(CLKS_PER_BIT),
        .MAX_FAN_IN(MAX_FAN_IN),
        .MAX_ACC_W(MAX_ACC_W),
        .BIAS_W(BIAS_W)
    ) dut (
        .clk(clk),
        .rst(rst),
        .uart_rx_pin(uart_rx_pin),
        .start(start),
        .engine_busy(engine_busy),
        .engine_done(engine_done),
        .output_valid(output_valid),
        .output_neuron(output_neuron),
        .invalid_weight_seen(invalid_weight_seen),
        .uart_framing_error(uart_framing_error),
        .packet_crc_error(packet_crc_error),
        .packet_length_error(packet_length_error),
        .load_packet_accepted(load_packet_accepted),
        .load_packet_rejected(load_packet_rejected),
        .load_done(load_done),
        .load_busy(load_busy),
        .bias_packet_accepted(bias_packet_accepted),
        .bias_packet_rejected(bias_packet_rejected),
        .bias_load_done(bias_load_done),
        .bias_load_busy(bias_load_busy),
        .activation_packet_accepted(activation_packet_accepted),
        .activation_packet_rejected(activation_packet_rejected),
        .activation_load_done(activation_load_done),
        .activation_load_busy(activation_load_busy),
        .uart_tx_pin(uart_tx_pin),
        .result_stream_busy(result_stream_busy),
        .result_stream_done(result_stream_done),
        .result_capture_overflow(result_capture_overflow),
        .hw_status_flags(hw_status_flags)
    );

    always @(posedge clk) begin
        if (!rst) begin
            if (load_packet_accepted)       accepted_wt_count   = accepted_wt_count + 1;
            if (load_packet_rejected)       rejected_wt_count   = rejected_wt_count + 1;
            if (bias_packet_accepted)       accepted_bias_count = accepted_bias_count + 1;
            if (bias_packet_rejected)       rejected_bias_count = rejected_bias_count + 1;
            if (activation_packet_accepted) accepted_act_count  = accepted_act_count + 1;
            if (activation_packet_rejected) rejected_act_count  = rejected_act_count + 1;
            if (packet_crc_error)           crc_error_count     = crc_error_count + 1;
            if (activation_load_done)       activation_done_seen = 1'b1;
        end
    end

    integer bank_index, start_idx, chunk_count, i, chunk, chunk_start, chunk_cnt;

    initial begin
        $display("FULL L1+L2+L3 INFERENCE TEST: full UART weights/biases/activations -> UART CMD 0x05 + physical start");

        expected_scores_img0[0] = -554; expected_scores_img0[1] = 975;
        expected_scores_img0[2] = 148;  expected_scores_img0[3] = -343;
        expected_scores_img0[4] = -151; expected_scores_img0[5] = -607;
        expected_scores_img0[6] = -392; expected_scores_img0[7] = 244;
        expected_scores_img0[8] = 0;    expected_scores_img0[9] = -693;

        expected_scores_img1[0] = -915; expected_scores_img1[1] = -747;
        expected_scores_img1[2] = -307; expected_scores_img1[3] = -904;
        expected_scores_img1[4] = 1598; expected_scores_img1[5] = -630;
        expected_scores_img1[6] = -476; expected_scores_img1[7] = -169;
        expected_scores_img1[8] = 34;   expected_scores_img1[9] = 219;

        $readmemh("notebooks/exports/layer1_100_activations.hex", all_activations);
        $readmemh("notebooks/exports/layer1_bank0.hex", l1_bank0_words);
        $readmemh("notebooks/exports/layer1_bank1.hex", l1_bank1_words);
        $readmemh("notebooks/exports/layer1_bank2.hex", l1_bank2_words);
        $readmemh("notebooks/exports/layer1_bank3.hex", l1_bank3_words);
        $readmemh("notebooks/exports/layer2_bank0.hex", l2_bank0_words);
        $readmemh("notebooks/exports/layer2_bank1.hex", l2_bank1_words);
        $readmemh("notebooks/exports/layer2_bank2.hex", l2_bank2_words);
        $readmemh("notebooks/exports/layer2_bank3.hex", l2_bank3_words);
        $readmemh("notebooks/exports/layer3_bank0.hex", l3_bank0_words);
        $readmemh("notebooks/exports/layer1_all_biases.hex", l1_biases);
        $readmemh("notebooks/exports/layer2_biases.hex", l2_biases);
        $readmemh("notebooks/exports/layer3_biases.hex", l3_biases);

        for (i = 0; i < 256; i = i + 1) all_biases[i] = l1_biases[i];
        for (i = 0; i < 128; i = i + 1) all_biases[256 + i] = l2_biases[i];
        for (i = 0; i < 10;  i = i + 1) all_biases[384 + i] = l3_biases[i];

        repeat (5) @(negedge clk);
        rst = 1'b0;

        // 1. Load L1 weights (4 banks x 6272 words @ offset 0)
        $display("Loading L1 weights via UART..."); $fflush();
        for (bank_index = 0; bank_index < 4; bank_index = bank_index + 1) begin
            for (start_idx = 0; start_idx < 6272; start_idx = start_idx + 30) begin
                chunk_count = (6272 - start_idx > 30) ? 30 : (6272 - start_idx);
                for (i = 0; i < chunk_count; i = i + 1) begin
                    case (bank_index)
                        0: wt_chunk[i] = l1_bank0_words[start_idx + i];
                        1: wt_chunk[i] = l1_bank1_words[start_idx + i];
                        2: wt_chunk[i] = l1_bank2_words[start_idx + i];
                        3: wt_chunk[i] = l1_bank3_words[start_idx + i];
                    endcase
                end
                send_weight_packet(bank_index[1:0], start_idx[13:0], chunk_count[7:0]);
            end
        end

        // 2. Load L2 weights (4 banks x 1024 words @ offset 6272)
        $display("Loading L2 weights via UART..."); $fflush();
        for (bank_index = 0; bank_index < 4; bank_index = bank_index + 1) begin
            for (start_idx = 0; start_idx < 1024; start_idx = start_idx + 30) begin
                chunk_count = (1024 - start_idx > 30) ? 30 : (1024 - start_idx);
                for (i = 0; i < chunk_count; i = i + 1) begin
                    case (bank_index)
                        0: wt_chunk[i] = l2_bank0_words[start_idx + i];
                        1: wt_chunk[i] = l2_bank1_words[start_idx + i];
                        2: wt_chunk[i] = l2_bank2_words[start_idx + i];
                        3: wt_chunk[i] = l2_bank3_words[start_idx + i];
                    endcase
                end
                send_weight_packet(bank_index[1:0], 14'd6272 + start_idx[13:0], chunk_count[7:0]);
            end
        end

        // 3. Load L3 weights (bank 0 x 160 words @ offset 7296)
        $display("Loading L3 weights via UART..."); $fflush();
        for (start_idx = 0; start_idx < 160; start_idx = start_idx + 30) begin
            chunk_count = (160 - start_idx > 30) ? 30 : (160 - start_idx);
            for (i = 0; i < chunk_count; i = i + 1)
                wt_chunk[i] = l3_bank0_words[start_idx + i];
            send_weight_packet(2'd0, 14'd7296 + start_idx[13:0], chunk_count[7:0]);
        end

        // 4. Load all 394 biases (L1 + L2 + L3)
        $display("Loading 394 biases via UART..."); $fflush();
        for (start_idx = 0; start_idx < 394; start_idx = start_idx + 15) begin
            chunk_count = (394 - start_idx > 15) ? 15 : (394 - start_idx);
            for (i = 0; i < chunk_count; i = i + 1)
                bias_chunk[i] = all_biases[start_idx + i];
            send_bias_packet(start_idx[15:0], chunk_count[7:0]);
        end

        repeat (100) @(negedge clk);
        $display("Weight packets accepted=%0d rejected=%0d | Bias packets accepted=%0d rejected=%0d",
            accepted_wt_count, rejected_wt_count, accepted_bias_count, rejected_bias_count);
        if (accepted_wt_count != (840 + 140 + 6) || rejected_wt_count != 0)
            $fatal(1, "Weight load packet count mismatch");
        if (accepted_bias_count != 27 || rejected_bias_count != 0)
            $fatal(1, "Bias load packet count mismatch");

        // --- IMAGE 0 (label 1) via UART CMD 0x05 ---
        for (i = 0; i < 784; i = i + 1) activation_image[i] = all_activations[i];
        $display("Uploading Image 0 activations...");
        for (chunk = 0; chunk < NUM_CHUNKS; chunk = chunk + 1) begin
            chunk_start = chunk * 61;
            chunk_cnt = (784 - chunk_start > 61) ? 61 : (784 - chunk_start);
            send_activation_packet(chunk_start[15:0], chunk_cnt);
        end
        repeat (100) @(negedge clk);
        if (accepted_act_count != NUM_CHUNKS || rejected_act_count != 0)
            $fatal(1, "Image 0 activation upload error");

        $display("Starting Image 0 inference via UART CMD 0x05...");
        fork
            begin
                capture_and_check_result(1, 0);
            end
            begin
                send_start_packet();
                timeout_cycles = 0;
                while (engine_done !== 1'b1) begin
                    @(negedge clk);
                    timeout_cycles = timeout_cycles + 1;
                    if (timeout_cycles > 5000000)
                        $fatal(1, "Image 0 inference timeout");
                end
                timeout_cycles = 0;
                while (result_stream_done !== 1'b1) begin
                    @(negedge clk);
                    timeout_cycles = timeout_cycles + 1;
                    if (timeout_cycles > 5000000)
                        $fatal(1, "Image 0 UART TX timeout");
                end
            end
        join

        // --- IMAGE 1 (label 4) via physical start (back-to-back without reset) ---
        for (i = 0; i < 784; i = i + 1) activation_image[i] = all_activations[784 + i];
        $display("Uploading Image 1 activations...");
        for (chunk = 0; chunk < NUM_CHUNKS; chunk = chunk + 1) begin
            chunk_start = chunk * 61;
            chunk_cnt = (784 - chunk_start > 61) ? 61 : (784 - chunk_start);
            send_activation_packet(chunk_start[15:0], chunk_cnt);
        end
        repeat (100) @(negedge clk);
        if (accepted_act_count != (2 * NUM_CHUNKS) || rejected_act_count != 0)
            $fatal(1, "Image 1 activation upload error");

        $display("Starting Image 1 inference via physical start pulse...");
        fork
            begin
                capture_and_check_result(4, 1);
            end
            begin
                @(negedge clk);
                start = 1'b1;
                @(negedge clk);
                start = 1'b0;
                timeout_cycles = 0;
                while (engine_done !== 1'b1) begin
                    @(negedge clk);
                    timeout_cycles = timeout_cycles + 1;
                    if (timeout_cycles > 5000000)
                        $fatal(1, "Image 1 inference timeout");
                end
                timeout_cycles = 0;
                while (result_stream_done !== 1'b1) begin
                    @(negedge clk);
                    timeout_cycles = timeout_cycles + 1;
                    if (timeout_cycles > 5000000)
                        $fatal(1, "Image 1 UART TX timeout");
                end
                result_done_seen = 1'b1;
            end
        join

        repeat (3) @(negedge clk);
        if (crc_error_count != 0 || invalid_weight_seen || result_capture_overflow || hw_status_flags !== 8'h00)
            $fatal(1, "Unexpected hardware errors: crc=%0d inv=%b ovf=%b flags=%02x",
                crc_error_count, invalid_weight_seen, result_capture_overflow, hw_status_flags);

        $display("-----------------------------------------------");
        $display("FULL L1+L2+L3 INFERENCE TEST PASSED (2/2 IMAGES EXACT MATCH)");
        $finish;
    end

    initial begin
        #2000000000;
        $fatal(1, "Global simulation watchdog expired");
    end

endmodule
