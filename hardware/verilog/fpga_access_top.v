// ============================================================================
// Module: fpga_access_top
// Description: Top-level FPGA Access-Control Controller
//   Integrates uart_rx, access_control_fsm, and uart_tx with physical FPGA
//   board I/O pins (electronic lock relay, status LEDs, buzzer, debug regs).
// ============================================================================
`timescale 1ns / 1ps

module fpga_access_top #(
    parameter integer CLKS_PER_BIT        = 434, // 50 MHz / 115200 baud
    parameter integer MAX_MEMBERS         = 128,
    parameter integer ACTUATE_CYCLES      = 24,
    parameter integer BUZZER_PULSE_CYCLES = 4
) (
    input  wire        clk,
    input  wire        rst_n,

    // Hardware UART interface (connects to host/USB-UART bridge)
    input  wire        uart_rx_pin,
    output wire        uart_tx_pin,

    // Physical Access-Control Actuators
    output wire        lock_relay,     // Active-high electronic lock unlock signal
    output wire        led_green,      // Access granted indicator
    output wire        led_red,        // Access denied indicator
    output wire        led_amber,      // Duplicate / override / warning LED
    output wire        buzzer_out,     // Piezo buzzer control signal

    // Hardware Status & Counter Register Buses
    output wire [2:0]  dbg_fsm_state,
    output wire [7:0]  dbg_status_reg,
    output wire [15:0] dbg_granted_count,
    output wire [7:0]  dbg_denied_count,
    output wire [7:0]  dbg_duplicate_count,
    output wire [7:0]  dbg_last_decision
);

    wire       rx_valid;
    wire [7:0] rx_data;
    wire       rx_frame_err;

    wire       tx_start;
    wire [7:0] tx_data;
    wire       tx_busy;

    uart_rx #(
        .CLKS_PER_BIT(CLKS_PER_BIT)
    ) u_uart_rx (
        .clk          (clk),
        .rst_n        (rst_n),
        .rx_in        (uart_rx_pin),
        .rx_data      (rx_data),
        .rx_valid     (rx_valid),
        .rx_frame_err (rx_frame_err)
    );

    access_control_fsm #(
        .MAX_MEMBERS        (MAX_MEMBERS),
        .ACTUATE_CYCLES     (ACTUATE_CYCLES),
        .BUZZER_PULSE_CYCLES(BUZZER_PULSE_CYCLES)
    ) u_access_fsm (
        .clk             (clk),
        .rst_n           (rst_n),
        .rx_valid        (rx_valid),
        .rx_data         (rx_data),
        .rx_frame_err    (rx_frame_err),
        .tx_busy         (tx_busy),
        .tx_start        (tx_start),
        .tx_data         (tx_data),
        .lock_unlock     (lock_relay),
        .led_green       (led_green),
        .led_red         (led_red),
        .led_amber       (led_amber),
        .buzzer_out      (buzzer_out),
        .fsm_state       (dbg_fsm_state),
        .status_reg      (dbg_status_reg),
        .granted_count   (dbg_granted_count),
        .denied_count    (dbg_denied_count),
        .duplicate_count (dbg_duplicate_count),
        .last_decision   (dbg_last_decision)
    );

    uart_tx #(
        .CLKS_PER_BIT(CLKS_PER_BIT)
    ) u_uart_tx (
        .clk      (clk),
        .rst_n    (rst_n),
        .tx_start (tx_start),
        .tx_data  (tx_data),
        .tx_out   (uart_tx_pin),
        .tx_busy  (tx_busy)
    );

endmodule
