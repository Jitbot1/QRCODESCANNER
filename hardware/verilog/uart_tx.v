// ============================================================================
// Module: uart_tx
// Description: Synthesizable 8N1 UART Transmitter for FPGA Access Control
//              Controller telemetry & response packet transmission.
// ============================================================================
`timescale 1ns / 1ps

module uart_tx #(
    parameter integer CLKS_PER_BIT = 434 // Default: 50 MHz / 115200 baud
) (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       tx_start,
    input  wire [7:0] tx_data,
    output reg        tx_out,
    output reg        tx_busy
);

    localparam [1:0] TX_IDLE  = 2'd0,
                     TX_START = 2'd1,
                     TX_DATA  = 2'd2,
                     TX_STOP  = 2'd3;

    reg [1:0]  state;
    reg [15:0] clk_cnt;
    reg [2:0]  bit_idx;
    reg [7:0]  shift_reg;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state     <= TX_IDLE;
            clk_cnt   <= 16'd0;
            bit_idx   <= 3'd0;
            shift_reg <= 8'd0;
            tx_out    <= 1'b1;
            tx_busy   <= 1'b0;
        end else begin
            case (state)
                TX_IDLE: begin
                    tx_out  <= 1'b1;
                    clk_cnt <= 16'd0;
                    bit_idx <= 3'd0;
                    if (tx_start) begin
                        tx_busy   <= 1'b1;
                        shift_reg <= tx_data;
                        state     <= TX_START;
                    end else begin
                        tx_busy <= 1'b0;
                    end
                end

                TX_START: begin
                    tx_out <= 1'b0; // Start bit
                    if (clk_cnt < (CLKS_PER_BIT - 1)) begin
                        clk_cnt <= clk_cnt + 16'd1;
                    end else begin
                        clk_cnt <= 16'd0;
                        state   <= TX_DATA;
                    end
                end

                TX_DATA: begin
                    tx_out <= shift_reg[bit_idx];
                    if (clk_cnt < (CLKS_PER_BIT - 1)) begin
                        clk_cnt <= clk_cnt + 16'd1;
                    end else begin
                        clk_cnt <= 16'd0;
                        if (bit_idx < 3'd7) begin
                            bit_idx <= bit_idx + 3'd1;
                        end else begin
                            bit_idx <= 3'd0;
                            state   <= TX_STOP;
                        end
                    end
                end

                TX_STOP: begin
                    tx_out <= 1'b1; // Stop bit
                    if (clk_cnt < (CLKS_PER_BIT - 1)) begin
                        clk_cnt <= clk_cnt + 16'd1;
                    end else begin
                        clk_cnt <= 16'd0;
                        tx_busy <= 1'b0;
                        state   <= TX_IDLE;
                    end
                end

                default: begin
                    tx_out  <= 1'b1;
                    tx_busy <= 1'b0;
                    state   <= TX_IDLE;
                end
            endcase
        end
    end

endmodule
