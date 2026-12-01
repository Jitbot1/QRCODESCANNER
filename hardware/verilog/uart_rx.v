// ============================================================================
// Module: uart_rx
// Description: Synthesizable 8N1 UART Receiver with 2-FF synchronizer and
//              mid-bit sampling for FPGA Access Control Controller.
// ============================================================================
`timescale 1ns / 1ps

module uart_rx #(
    parameter integer CLKS_PER_BIT = 434 // Default: 50 MHz / 115200 baud
) (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       rx_in,
    output reg  [7:0] rx_data,
    output reg        rx_valid,
    output reg        rx_frame_err
);

    localparam [1:0] RX_IDLE  = 2'd0,
                     RX_START = 2'd1,
                     RX_DATA  = 2'd2,
                     RX_STOP  = 2'd3;

    reg [1:0]  state;
    reg [15:0] clk_cnt;
    reg [2:0]  bit_idx;
    reg [7:0]  shift_reg;

    // 2-stage metastability synchronizer
    reg rx_sync1;
    reg rx_sync2;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_sync1 <= 1'b1;
            rx_sync2 <= 1'b1;
        end else begin
            rx_sync1 <= rx_in;
            rx_sync2 <= rx_sync1;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state        <= RX_IDLE;
            clk_cnt      <= 16'd0;
            bit_idx      <= 3'd0;
            shift_reg    <= 8'd0;
            rx_data      <= 8'd0;
            rx_valid     <= 1'b0;
            rx_frame_err <= 1'b0;
        end else begin
            rx_valid     <= 1'b0;
            rx_frame_err <= 1'b0;

            case (state)
                RX_IDLE: begin
                    clk_cnt <= 16'd0;
                    bit_idx <= 3'd0;
                    if (rx_sync2 == 1'b0) begin
                        state <= RX_START;
                    end
                end

                RX_START: begin
                    if (clk_cnt == ((CLKS_PER_BIT - 1) >> 1)) begin
                        if (rx_sync2 == 1'b0) begin
                            clk_cnt <= 16'd0;
                            state   <= RX_DATA;
                        end else begin
                            state <= RX_IDLE; // False start glitch
                        end
                    end else begin
                        clk_cnt <= clk_cnt + 16'd1;
                    end
                end

                RX_DATA: begin
                    if (clk_cnt < (CLKS_PER_BIT - 1)) begin
                        clk_cnt <= clk_cnt + 16'd1;
                    end else begin
                        clk_cnt            <= 16'd0;
                        shift_reg[bit_idx] <= rx_sync2;
                        if (bit_idx < 3'd7) begin
                            bit_idx <= bit_idx + 3'd1;
                        end else begin
                            bit_idx <= 3'd0;
                            state   <= RX_STOP;
                        end
                    end
                end

                RX_STOP: begin
                    if (clk_cnt < (CLKS_PER_BIT - 1)) begin
                        clk_cnt <= clk_cnt + 16'd1;
                    end else begin
                        clk_cnt <= 16'd0;
                        if (rx_sync2 == 1'b1) begin
                            rx_data  <= shift_reg;
                            rx_valid <= 1'b1;
                        end else begin
                            rx_frame_err <= 1'b1;
                        end
                        state <= RX_IDLE;
                    end
                end

                default: state <= RX_IDLE;
            endcase
        end
    end

endmodule
