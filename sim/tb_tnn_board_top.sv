`timescale 1ns/1ps

module SB_HFOSC #(
    parameter TRIM_EN = "0b0",
    parameter CLKHF_DIV = "0b00"
) (
    input  TRIM0, TRIM1, TRIM2, TRIM3, TRIM4, TRIM5, TRIM6, TRIM7, TRIM8, TRIM9,
    input  CLKHFPU, CLKHFEN,
    output reg CLKHF
);
    initial CLKHF = 1'b0;
    always #41.667 CLKHF = ~CLKHF;
endmodule

module SB_RGBA_DRV #(
    parameter CURRENT_MODE = "0b0",
    parameter RGB0_CURRENT = "0b000001",
    parameter RGB1_CURRENT = "0b000001",
    parameter RGB2_CURRENT = "0b000001"
) (
    input  CURREN,
    input  RGBLEDEN,
    input  RGB0PWM,
    input  RGB1PWM,
    input  RGB2PWM,
    output RGB0,
    output RGB1,
    output RGB2
);
    assign RGB0 = (CURREN & RGBLEDEN) ? RGB0PWM : 1'b0;
    assign RGB1 = (CURREN & RGBLEDEN) ? RGB1PWM : 1'b0;
    assign RGB2 = (CURREN & RGBLEDEN) ? RGB2PWM : 1'b0;
endmodule

module tb_board_leds;
    reg rst = 1'b0;
    reg uart_rx_pin = 1'b1;
    reg start = 1'b0;
    wire uart_tx_pin, led_red, led_blue, led_green;

    tnn_multi_layer_board_top dut (
        .rst(rst),
        .uart_rx_pin(uart_rx_pin),
        .start(start),
        .uart_tx_pin(uart_tx_pin),
        .led_red(led_red),
        .led_blue(led_blue),
        .led_green(led_green)
    );

    initial begin
        // Wait for 64-cycle POR + 1 extra clock
        #6000;
        if (!dut.por_done || dut.rst_internal !== 1'b0)
            $fatal(1, "POR failed: por_done=%b rst_internal=%b", dut.por_done, dut.rst_internal);
        if (led_blue !== 1'b1 || led_red !== 1'b0)
            $fatal(1, "Expected boot blue blink ON and red OFF; got R=%b B=%b", led_red, led_blue);

        // Simulate external pin-47 rst stuck HIGH (floating HIGH)
        rst = 1'b1;
        #400;
        if (led_red !== 1'b1 || led_blue !== 1'b0 || dut.rst_internal !== 1'b1)
            $fatal(1, "Expected red ON when rst=1; got R=%b B=%b rst_int=%b", led_red, led_blue, dut.rst_internal);

        // Release pin-47 rst -> GND: red clears and boot blue blink fires
        rst = 1'b0;
        #400;
        if (led_red !== 1'b0 || led_blue !== 1'b1 || dut.rst_internal !== 1'b0)
            $fatal(1, "Expected red OFF and boot blue ON after rst released; got R=%b B=%b rst_int=%b", led_red, led_blue, dut.rst_internal);

        $display("BOARD TOP POR + LED DIAGNOSTIC TEST PASSED!");
        $finish;
    end
endmodule
