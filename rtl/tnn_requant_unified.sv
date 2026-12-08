`timescale 1ns/1ps

// Sequential Q31 requantizer + ReLU + UINT8 saturation.
// Since Q31 multipliers are strictly positive, negative or zero accumulators
// always clamp to 0 immediately in 1 cycle; positive 18-bit accumulators run an
// 18-cycle shift-and-add with the rounding offset pre-loaded (1 << 30).
module tnn_requant_unified #(
    parameter integer MAX_ACC_W = 19
)(
    input  logic                         clk,
    input  logic                         rst,
    input  logic                         start,
    input  logic signed [MAX_ACC_W-1:0]  accumulator,
    input  logic [4:0]                   acc_w,
    input  logic [1:0]                   layer_sel,
    output logic                         busy,
    output logic                         done,
    output logic [7:0]                   output_activation
);

    localparam [1:0] L1 = 2'd0;
    localparam [1:0] L2 = 2'd1;
    localparam [1:0] L3 = 2'd2;

    localparam [45:0] L1_MULT    = 46'd25947218;
    localparam [45:0] L2_MULT    = 46'd223607021;
    localparam [45:0] ROUND_HALF = 46'd1073741824; // 1 << 30

    localparam [1:0] ST_IDLE = 2'd0;
    localparam [1:0] ST_RUN  = 2'd1;
    localparam [1:0] ST_SAT  = 2'd2;

    logic [1:0]  state;
    logic [17:0] a_shift;
    logic [45:0] m_shift;
    logic [45:0] prod_acc;
    logic [4:0]  bit_cnt;

    assign busy = (state != ST_IDLE);

    always_ff @(posedge clk) begin
        if (rst) begin
            state             <= ST_IDLE;
            a_shift           <= 18'd0;
            m_shift           <= 46'd0;
            prod_acc          <= 46'd0;
            bit_cnt           <= 5'd0;
            done              <= 1'b0;
            output_activation <= 8'd0;
        end else begin
            done <= 1'b0;

            case (state)
                ST_IDLE: begin
                    if (start) begin
                        if (layer_sel == L3) begin
                            if (accumulator <= 0)
                                output_activation <= 8'd0;
                            else if (accumulator >= 255)
                                output_activation <= 8'hFF;
                            else
                                output_activation <= accumulator[7:0];
                            done <= 1'b1;
                        end else if (accumulator <= 0) begin
                            output_activation <= 8'd0;
                            done <= 1'b1;
                        end else begin
                            a_shift  <= accumulator[17:0];
                            m_shift  <= (layer_sel == L2) ? L2_MULT : L1_MULT;
                            prod_acc <= ROUND_HALF;
                            bit_cnt  <= 5'd0;
                            state    <= ST_RUN;
                        end
                    end
                end

                ST_RUN: begin
                    if (a_shift[0])
                        prod_acc <= prod_acc + m_shift;
                    a_shift <= {1'b0, a_shift[17:1]};
                    m_shift <= {m_shift[44:0], 1'b0};

                    if (bit_cnt == 5'd17)
                        state <= ST_SAT;
                    else
                        bit_cnt <= bit_cnt + 5'd1;
                end

                ST_SAT: begin
                    if (|prod_acc[45:39])
                        output_activation <= 8'hFF;
                    else
                        output_activation <= prod_acc[38:31];
                    done  <= 1'b1;
                    state <= ST_IDLE;
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
