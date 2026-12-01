// ============================================================================
// File: src/verilog/access_controller.v
// Description:
//   Complete synthesizable Verilog-2005 FPGA Access-Control Controller
//   implementing the SHPE Texas State UART Hardware Interface Specification:
//     1. uart_rx            : 8N1 UART receiver with 2-FF synchronizer
//     2. uart_tx            : 8N1 UART transmitter
//     3. access_control_fsm : 8-state FSM, XOR checksum validation, 128-entry
//                             duplicate-detection CAM, admission/denial/dup
//                             counters, status register, and lock/LED/buzzer
//                             actuator driver
//     4. access_controller  : Top-level module wiring UART transceiver + FSM
// ============================================================================
`timescale 1ns / 1ps

// ----------------------------------------------------------------------------
// 1. UART Receiver (8N1, LSB-first, mid-bit sampling, 2-stage metastability FF)
// ----------------------------------------------------------------------------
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

    // 2-stage input synchronizer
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

// ----------------------------------------------------------------------------
// 2. UART Transmitter (8N1, LSB-first)
// ----------------------------------------------------------------------------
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

// ----------------------------------------------------------------------------
// 3. Access-Control Finite State Machine & 128-Entry Duplicate CAM
// ----------------------------------------------------------------------------
module access_control_fsm #(
    parameter integer MAX_MEMBERS         = 128,
    parameter integer ACTUATE_CYCLES      = 24,
    parameter integer BUZZER_PULSE_CYCLES = 4
) (
    input  wire        clk,
    input  wire        rst_n,

    // UART RX byte stream
    input  wire        rx_valid,
    input  wire [7:0]  rx_data,
    input  wire        rx_frame_err,

    // UART TX byte stream
    input  wire        tx_busy,
    output reg         tx_start,
    output reg  [7:0]  tx_data,

    // Physical Hardware Control Signals
    output reg         lock_unlock,
    output reg         led_green,
    output reg         led_red,
    output reg         led_amber,
    output reg         buzzer_out,

    // Status Registers & Counters
    output reg  [2:0]  fsm_state,
    output reg  [7:0]  status_reg,
    output reg  [15:0] granted_count,
    output reg  [7:0]  denied_count,
    output reg  [7:0]  duplicate_count,
    output reg  [7:0]  last_decision
);

    // FSM States
    localparam [2:0] ST_IDLE        = 3'd0,
                     ST_RX_FRAME    = 3'd1,
                     ST_PARSE_CHECK = 3'd2,
                     ST_DUP_SCAN    = 3'd3,
                     ST_AUTHORIZE   = 3'd4,
                     ST_ACTUATE     = 3'd5,
                     ST_TX_RESP     = 3'd6,
                     ST_RESET_MEM   = 3'd7;

    // Frame Start-of-Frame Markers
    localparam [7:0] RX_SOF = 8'hAA;
    localparam [7:0] TX_SOF = 8'h55;

    // Host Commands
    localparam [7:0] CMD_AUTH_CHECK    = 8'h01,
                     CMD_STATUS_QUERY  = 8'h02,
                     CMD_RESET_SESSION = 8'h03,
                     CMD_DOOR_OVERRIDE = 8'h04;

    // Decision Codes
    localparam [7:0] DEC_GRANTED             = 8'h01,
                     DEC_DENIED_MEMBERSHIP   = 8'h02,
                     DEC_DENIED_DUPLICATE    = 8'h03,
                     DEC_DENIED_INVALID_AUTH = 8'h04,
                     DEC_STATUS_OK           = 8'h05,
                     DEC_RESET_OK            = 8'h06,
                     DEC_OVERRIDE_OK         = 8'h07,
                     DEC_ERR_CHECKSUM        = 8'hEE;

    // Auth Flag Bit Positions in rx_buf[6]
    localparam integer FLAG_BACKEND_AUTH_VALID = 0;
    localparam integer FLAG_DUE_PAYING_MEMBER  = 1;
    localparam integer FLAG_NETID_VERIFIED     = 2;
    localparam integer FLAG_OFFICER_OVERRIDE   = 3;
    localparam integer FLAG_EVENT_ACTIVE       = 4;

    // Frame Buffers
    reg [7:0] rx_buf [0:7];
    reg [2:0] rx_byte_idx;

    reg [7:0] tx_buf [0:7];
    reg [3:0] tx_byte_idx;
    reg       tx_wait_ack;

    // 128-Entry Content-Addressable Memory (CAM) for Duplicate Detection
    reg [31:0] dup_table_tag   [0:MAX_MEMBERS-1];
    reg        dup_table_valid [0:MAX_MEMBERS-1];
    reg [7:0]  dup_entry_count;
    reg [7:0]  dup_scan_idx;
    reg        dup_found;

    // Active Request Latches & Timers
    reg [31:0] active_member_tag;
    reg [7:0]  active_cmd;
    reg [7:0]  active_flags;
    reg [15:0] actuate_timer;
    reg [1:0]  buzzer_mode; // 0=off, 1=grant_chime, 2=dup_double, 3=deny_alarm
    reg [7:0]  reset_idx;

    wire [7:0] rx_checksum_calc;
    assign rx_checksum_calc = rx_buf[1] ^ rx_buf[2] ^ rx_buf[3] ^
                              rx_buf[4] ^ rx_buf[5] ^ rx_buf[6];

    integer i;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fsm_state         <= ST_IDLE;
            rx_byte_idx       <= 3'd0;
            tx_byte_idx       <= 4'd0;
            tx_start          <= 1'b0;
            tx_data           <= 8'd0;
            tx_wait_ack       <= 1'b0;

            lock_unlock       <= 1'b0;
            led_green         <= 1'b0;
            led_red           <= 1'b0;
            led_amber         <= 1'b0;
            buzzer_out        <= 1'b0;

            status_reg        <= 8'd0;
            granted_count     <= 16'd0;
            denied_count      <= 8'd0;
            duplicate_count   <= 8'd0;
            last_decision     <= 8'd0;

            dup_entry_count   <= 8'd0;
            dup_scan_idx      <= 8'd0;
            dup_found         <= 1'b0;

            active_member_tag <= 32'd0;
            active_cmd        <= 8'd0;
            active_flags      <= 8'd0;
            actuate_timer     <= 16'd0;
            buzzer_mode       <= 2'd0;
            reset_idx         <= 8'd0;

            for (i = 0; i < 8; i = i + 1) begin
                rx_buf[i] <= 8'd0;
                tx_buf[i] <= 8'd0;
            end
            for (i = 0; i < MAX_MEMBERS; i = i + 1) begin
                dup_table_tag[i]   <= 32'd0;
                dup_table_valid[i] <= 1'b0;
            end
        end else begin
            tx_start <= 1'b0;

            case (fsm_state)
                // Wait for Start-of-Frame (0xAA) on UART RX
                ST_IDLE: begin
                    lock_unlock <= 1'b0;
                    buzzer_out  <= 1'b0;
                    if (rx_valid && !rx_frame_err) begin
                        if (rx_data == RX_SOF) begin
                            rx_buf[0]   <= rx_data;
                            rx_byte_idx <= 3'd1;
                            fsm_state   <= ST_RX_FRAME;
                        end
                    end
                end

                // Receive remaining 7 bytes of 8-byte UART command packet
                ST_RX_FRAME: begin
                    if (rx_valid) begin
                        if (rx_frame_err) begin
                            fsm_state <= ST_IDLE;
                        end else begin
                            rx_buf[rx_byte_idx] <= rx_data;
                            if (rx_byte_idx == 3'd7) begin
                                rx_byte_idx <= 3'd0;
                                fsm_state   <= ST_PARSE_CHECK;
                            end else begin
                                rx_byte_idx <= rx_byte_idx + 3'd1;
                            end
                        end
                    end
                end

                // Validate XOR checksum and dispatch command
                ST_PARSE_CHECK: begin
                    active_cmd        <= rx_buf[1];
                    active_member_tag <= {rx_buf[2], rx_buf[3], rx_buf[4], rx_buf[5]};
                    active_flags      <= rx_buf[6];

                    if (rx_buf[7] != rx_checksum_calc) begin
                        last_decision <= DEC_ERR_CHECKSUM;
                        led_green     <= 1'b0;
                        led_red       <= 1'b1;
                        led_amber     <= 1'b1;
                        lock_unlock   <= 1'b0;
                        buzzer_mode   <= 2'd3;
                        actuate_timer <= ACTUATE_CYCLES[15:0];
                        fsm_state     <= ST_ACTUATE;
                    end else begin
                        case (rx_buf[1])
                            CMD_AUTH_CHECK: begin
                                dup_scan_idx <= 8'd0;
                                dup_found    <= 1'b0;
                                fsm_state    <= ST_DUP_SCAN;
                            end

                            CMD_STATUS_QUERY: begin
                                last_decision <= DEC_STATUS_OK;
                                tx_buf[0]     <= TX_SOF;
                                tx_buf[1]     <= DEC_STATUS_OK;
                                tx_buf[2]     <= status_reg;
                                tx_buf[3]     <= granted_count[15:8];
                                tx_buf[4]     <= granted_count[7:0];
                                tx_buf[5]     <= denied_count;
                                tx_buf[6]     <= duplicate_count;
                                tx_buf[7]     <= DEC_STATUS_OK ^ status_reg ^
                                                 granted_count[15:8] ^ granted_count[7:0] ^
                                                 denied_count ^ duplicate_count;
                                tx_byte_idx   <= 4'd0;
                                tx_wait_ack   <= 1'b0;
                                fsm_state     <= ST_TX_RESP;
                            end

                            CMD_RESET_SESSION: begin
                                reset_idx <= 8'd0;
                                fsm_state <= ST_RESET_MEM;
                            end

                            CMD_DOOR_OVERRIDE: begin
                                last_decision <= DEC_OVERRIDE_OK;
                                lock_unlock   <= 1'b1;
                                led_green     <= 1'b1;
                                led_red       <= 1'b0;
                                led_amber     <= 1'b1;
                                buzzer_mode   <= 2'd1;
                                actuate_timer <= ACTUATE_CYCLES[15:0];
                                fsm_state     <= ST_ACTUATE;
                            end

                            default: begin
                                last_decision <= DEC_DENIED_INVALID_AUTH;
                                lock_unlock   <= 1'b0;
                                led_green     <= 1'b0;
                                led_red       <= 1'b1;
                                led_amber     <= 1'b0;
                                buzzer_mode   <= 2'd3;
                                actuate_timer <= ACTUATE_CYCLES[15:0];
                                fsm_state     <= ST_ACTUATE;
                            end
                        endcase
                    end
                end

                // Scan 128-entry hardware CAM for duplicate member tag
                ST_DUP_SCAN: begin
                    if (dup_scan_idx < dup_entry_count && dup_scan_idx < MAX_MEMBERS[7:0]) begin
                        if (dup_table_valid[dup_scan_idx] &&
                            dup_table_tag[dup_scan_idx] == active_member_tag) begin
                            dup_found <= 1'b1;
                            fsm_state <= ST_AUTHORIZE;
                        end else begin
                            dup_scan_idx <= dup_scan_idx + 8'd1;
                        end
                    end else begin
                        fsm_state <= ST_AUTHORIZE;
                    end
                end

                // Deterministic admission authorization & counter updates
                ST_AUTHORIZE: begin
                    if (!active_flags[FLAG_BACKEND_AUTH_VALID] || !active_flags[FLAG_EVENT_ACTIVE]) begin
                        last_decision <= DEC_DENIED_INVALID_AUTH;
                        lock_unlock   <= 1'b0;
                        led_green     <= 1'b0;
                        led_red       <= 1'b1;
                        led_amber     <= 1'b0;
                        buzzer_mode   <= 2'd3;
                        if (denied_count != 8'hFF)
                            denied_count <= denied_count + 8'd1;
                    end else if (dup_found && !active_flags[FLAG_OFFICER_OVERRIDE]) begin
                        last_decision <= DEC_DENIED_DUPLICATE;
                        lock_unlock   <= 1'b0;
                        led_green     <= 1'b0;
                        led_red       <= 1'b1;
                        led_amber     <= 1'b1;
                        buzzer_mode   <= 2'd2;
                        if (duplicate_count != 8'hFF)
                            duplicate_count <= duplicate_count + 8'd1;
                    end else if (!active_flags[FLAG_DUE_PAYING_MEMBER] && !active_flags[FLAG_OFFICER_OVERRIDE]) begin
                        last_decision <= DEC_DENIED_MEMBERSHIP;
                        lock_unlock   <= 1'b0;
                        led_green     <= 1'b0;
                        led_red       <= 1'b1;
                        led_amber     <= 1'b0;
                        buzzer_mode   <= 2'd3;
                        if (denied_count != 8'hFF)
                            denied_count <= denied_count + 8'd1;
                    end else if (!active_flags[FLAG_NETID_VERIFIED] && !active_flags[FLAG_OFFICER_OVERRIDE]) begin
                        last_decision <= DEC_DENIED_INVALID_AUTH;
                        lock_unlock   <= 1'b0;
                        led_green     <= 1'b0;
                        led_red       <= 1'b1;
                        led_amber     <= 1'b0;
                        buzzer_mode   <= 2'd3;
                        if (denied_count != 8'hFF)
                            denied_count <= denied_count + 8'd1;
                    end else begin
                        last_decision <= DEC_GRANTED;
                        lock_unlock   <= 1'b1;
                        led_green     <= 1'b1;
                        led_red       <= 1'b0;
                        led_amber     <= active_flags[FLAG_OFFICER_OVERRIDE];
                        buzzer_mode   <= 2'd1;
                        granted_count <= granted_count + 16'd1;

                        if (!dup_found && (dup_entry_count < MAX_MEMBERS[7:0])) begin
                            dup_table_tag[dup_entry_count]   <= active_member_tag;
                            dup_table_valid[dup_entry_count] <= 1'b1;
                            dup_entry_count                  <= dup_entry_count + 8'd1;
                        end
                    end

                    actuate_timer <= ACTUATE_CYCLES[15:0];
                    fsm_state     <= ST_ACTUATE;
                end

                // Drive lock relay, LEDs, and buzzer waveforms; prepare TX packet
                ST_ACTUATE: begin
                    status_reg <= {
                        (buzzer_mode != 2'd0),
                        led_amber,
                        led_red,
                        led_green,
                        lock_unlock,
                        ST_ACTUATE
                    };

                    case (buzzer_mode)
                        2'd1: buzzer_out <= (actuate_timer > (ACTUATE_CYCLES - BUZZER_PULSE_CYCLES));
                        2'd2: buzzer_out <= ((actuate_timer % 8) < 4);
                        2'd3: buzzer_out <= (actuate_timer > (ACTUATE_CYCLES >> 1));
                        default: buzzer_out <= 1'b0;
                    endcase

                    if (actuate_timer > 16'd1) begin
                        actuate_timer <= actuate_timer - 16'd1;
                    end else begin
                        tx_buf[0] <= TX_SOF;
                        tx_buf[1] <= last_decision;
                        tx_buf[2] <= {
                            (buzzer_mode != 2'd0),
                            led_amber,
                            led_red,
                            led_green,
                            lock_unlock,
                            ST_ACTUATE
                        };
                        tx_buf[3] <= granted_count[15:8];
                        tx_buf[4] <= granted_count[7:0];
                        tx_buf[5] <= denied_count;
                        tx_buf[6] <= duplicate_count;
                        tx_buf[7] <= last_decision ^
                                     {
                                         (buzzer_mode != 2'd0),
                                         led_amber,
                                         led_red,
                                         led_green,
                                         lock_unlock,
                                         ST_ACTUATE
                                     } ^
                                     granted_count[15:8] ^
                                     granted_count[7:0] ^
                                     denied_count ^
                                     duplicate_count;

                        tx_byte_idx <= 4'd0;
                        tx_wait_ack <= 1'b0;
                        lock_unlock <= 1'b0;
                        buzzer_out  <= 1'b0;
                        fsm_state   <= ST_TX_RESP;
                    end
                end

                // Clear 128-entry CAM and reset counters
                ST_RESET_MEM: begin
                    if (reset_idx < MAX_MEMBERS[7:0]) begin
                        dup_table_tag[reset_idx]   <= 32'd0;
                        dup_table_valid[reset_idx] <= 1'b0;
                        reset_idx                  <= reset_idx + 8'd1;
                    end else begin
                        dup_entry_count <= 8'd0;
                        granted_count   <= 16'd0;
                        denied_count    <= 8'd0;
                        duplicate_count <= 8'd0;
                        lock_unlock     <= 1'b0;
                        led_green       <= 1'b0;
                        led_red         <= 1'b0;
                        led_amber       <= 1'b0;
                        buzzer_out      <= 1'b0;
                        last_decision   <= DEC_RESET_OK;
                        status_reg      <= {5'b00000, ST_RESET_MEM};

                        tx_buf[0]   <= TX_SOF;
                        tx_buf[1]   <= DEC_RESET_OK;
                        tx_buf[2]   <= {5'b00000, ST_RESET_MEM};
                        tx_buf[3]   <= 8'd0;
                        tx_buf[4]   <= 8'd0;
                        tx_buf[5]   <= 8'd0;
                        tx_buf[6]   <= 8'd0;
                        tx_buf[7]   <= DEC_RESET_OK ^ {5'b00000, ST_RESET_MEM};
                        tx_byte_idx <= 4'd0;
                        tx_wait_ack <= 1'b0;
                        fsm_state   <= ST_TX_RESP;
                    end
                end

                // Stream 8-byte response frame via UART TX
                ST_TX_RESP: begin
                    if (!tx_wait_ack) begin
                        if (!tx_busy) begin
                            if (tx_byte_idx < 4'd8) begin
                                tx_data     <= tx_buf[tx_byte_idx[2:0]];
                                tx_start    <= 1'b1;
                                tx_wait_ack <= 1'b1;
                            end else begin
                                lock_unlock <= 1'b0;
                                buzzer_out  <= 1'b0;
                                tx_byte_idx <= 4'd0;
                                tx_wait_ack <= 1'b0;
                                fsm_state   <= ST_IDLE;
                            end
                        end
                    end else begin
                        if (!tx_busy && !tx_start) begin
                            tx_wait_ack <= 1'b0;
                            tx_byte_idx <= tx_byte_idx + 4'd1;
                        end
                    end
                end

                default: fsm_state <= ST_IDLE;
            endcase
        end
    end

endmodule

// ----------------------------------------------------------------------------
// 4. Top-Level FPGA Access-Control Controller
// ----------------------------------------------------------------------------
module access_controller #(
    parameter integer CLKS_PER_BIT        = 434, // 50 MHz / 115200 baud
    parameter integer MAX_MEMBERS         = 128,
    parameter integer ACTUATE_CYCLES      = 24,
    parameter integer BUZZER_PULSE_CYCLES = 4
) (
    input  wire        clk,
    input  wire        rst_n,

    // Serial UART Interface (8N1)
    input  wire        uart_rx_pin,
    output wire        uart_tx_pin,

    // Hardware Actuator Outputs
    output wire        lock_relay,
    output wire        led_green,
    output wire        led_red,
    output wire        led_amber,
    output wire        buzzer_out,

    // Hardware Status & Telemetry Registers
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
