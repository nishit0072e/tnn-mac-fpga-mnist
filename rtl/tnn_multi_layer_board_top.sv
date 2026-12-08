`timescale 1ns/1ps

// VSD Squadron FPGA Mini board wrapper for the multi-layer TNN accelerator.
// Clock is generated internally by the iCE40UP5K HFOSC (12 MHz, CLKHF_DIV=0b10),
// matching CLKS_PER_BIT=104 (115200 baud) and constraints/VSDSquadronFM.pcf.
module tnn_multi_layer_board_top (
    input  logic rst,
    input  logic uart_rx_pin,  // External FT232RL TX -> FPGA RX
    input  logic start,

    output logic uart_tx_pin,  // FPGA TX -> external FT232RL RX

    // Dedicated onboard RGB LED driver outputs.
    output wire led_red,
    output wire led_blue,
    output wire led_green
);

    // ---------------------------------------------------------------------
    // Internal 12 MHz clock
    // ---------------------------------------------------------------------
    wire int_osc;

    SB_HFOSC #(
        .CLKHF_DIV("0b10")
    ) u_SB_HFOSC (
        .CLKHFPU(1'b1),
        .CLKHFEN(1'b1),
        .CLKHF(int_osc)
    );

    // ---------------------------------------------------------------------
    // Internal Power-On Reset + synchronized external reset / start inputs
    // ---------------------------------------------------------------------
    logic [5:0] por_cnt = 6'd0;
    logic por_done = 1'b0;
    logic rst_sync1 = 1'b0;
    logic rst_sync2 = 1'b0;
    logic rst_internal;

    logic start_sync1 = 1'b0;
    logic start_sync2 = 1'b0;
    logic start_prev  = 1'b0;
    logic start_edge;

    always_ff @(posedge int_osc) begin
        if (!por_done) begin
            if (por_cnt == 6'd63)
                por_done <= 1'b1;
            else
                por_cnt <= por_cnt + 6'd1;
        end

        rst_sync1 <= rst;
        rst_sync2 <= rst_sync1;

        if (rst_internal) begin
            start_sync1 <= 1'b0;
            start_sync2 <= 1'b0;
            start_prev  <= 1'b0;
        end else begin
            start_sync1 <= start;
            start_sync2 <= start_sync1;
            start_prev  <= start_sync2;
        end
    end

    assign rst_internal = (!por_done) | rst_sync2;
    assign start_edge   = start_sync2 & ~start_prev;

    // ---------------------------------------------------------------------
    // Multi-layer accelerator status and datapath signals
    // ---------------------------------------------------------------------
    logic engine_busy;
    logic engine_done;
    logic result_stream_busy;
    logic result_stream_done;

    logic output_valid;
    logic [7:0] output_neuron;
    logic invalid_weight_seen;

    logic uart_framing_error;
    logic packet_crc_error;
    logic packet_length_error;

    logic load_packet_accepted;
    logic load_packet_rejected;
    logic load_done;
    logic load_busy;

    logic bias_packet_accepted;
    logic bias_packet_rejected;
    logic bias_load_done;
    logic bias_load_busy;

    logic activation_packet_accepted;
    logic activation_packet_rejected;
    logic activation_load_done;
    logic activation_load_busy;

    logic result_capture_overflow;
    logic [7:0] hw_status_flags;

    logic error_status;
    logic active_status;
    logic active_pulse;
    logic done_latched;
    logic boot_blink_done = 1'b0;
    logic [20:0] blue_hold_cnt = 21'd0;
    logic red_visible;
    logic blue_visible;

    tnn_multi_layer_accelerator_top #(
        .USE_SPRAM(1),
        .CLKS_PER_BIT(104),
        .ENABLE_UART_ACTIVATIONS(1),
        .MAX_FAN_IN(784),
        .MAX_ACC_W(19),
        .BIAS_W(32)
    ) accelerator_inst (
        .clk(int_osc),
        .rst(rst_internal),
        .uart_rx_pin(uart_rx_pin),

        .start(start_edge),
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

    // Latch inference completion for visible Green LED feedback until next activity.
    always_ff @(posedge int_osc) begin
        if (rst_internal) begin
            done_latched <= 1'b0;
        end else if (engine_busy || load_busy || bias_load_busy || activation_load_busy) begin
            done_latched <= 1'b0;
        end else if (result_stream_done) begin
            done_latched <= 1'b1;
        end
    end

    // Stretch short UART/compute activity pulses (~87 ms @ 12 MHz) and pulse Blue
    // once at boot (~175 ms) once POR completes with external rst deasserted.
    assign active_pulse  = active_status | load_packet_accepted | bias_packet_accepted | activation_packet_accepted;
    assign error_status  = |hw_status_flags;
    assign active_status = engine_busy | result_stream_busy | load_busy | bias_load_busy | activation_load_busy;

    always_ff @(posedge int_osc) begin
        if (rst_internal) begin
            blue_hold_cnt   <= 21'd0;
            boot_blink_done <= 1'b0;
        end else if (!boot_blink_done) begin
            boot_blink_done <= 1'b1;
            blue_hold_cnt   <= 21'h1F_FFFF;
        end else if (active_pulse) begin
            blue_hold_cnt   <= 21'h0F_FFFF;
        end else if (blue_hold_cnt != 21'd0) begin
            blue_hold_cnt   <= blue_hold_cnt - 21'd1;
        end
    end

    // Red lights on any sticky error OR while external pin-47 rst holds chip in reset.
    assign red_visible  = error_status | (por_done & rst_sync2);
    assign blue_visible = active_status | (blue_hold_cnt != 21'd0);

    SB_RGBA_DRV RGB_DRIVER (
        .RGBLEDEN(1'b1),
        .RGB0PWM(red_visible),
        .RGB1PWM(blue_visible),
        .RGB2PWM(done_latched),
        .CURREN(1'b1),
        .RGB0(led_red),
        .RGB1(led_blue),
        .RGB2(led_green)
    );

    defparam RGB_DRIVER.RGB0_CURRENT = "0b000001";
    defparam RGB_DRIVER.RGB1_CURRENT = "0b000001";
    defparam RGB_DRIVER.RGB2_CURRENT = "0b000001";

endmodule
