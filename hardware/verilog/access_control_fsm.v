// ============================================================================
// Module: access_control_fsm
// Description: Core FPGA Access-Control Finite State Machine (FSM)
//   - Receives 8-byte framed UART commands from backend controller
//   - Validates XOR frame checksum
//   - Scans hardware duplicate-admission CAM table (MAX_MEMBERS entries)
//   - Evaluates membership & backend authorization flags
//   - Grants or denies admission and updates hardware counters & status regs
//   - Drives physical actuator outputs: electronic lock, LEDs, and buzzer
//   - Transmits 8-byte UART response & telemetry frame back to host
// ============================================================================
`timescale 1ns / 1ps

module access_control_fsm #(
    parameter integer MAX_MEMBERS        = 128,
    parameter integer ACTUATE_CYCLES     = 24,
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

    // ------------------------------------------------------------------------
    // FSM States
    // ------------------------------------------------------------------------
    localparam [2:0] ST_IDLE        = 3'd0,
                     ST_RX_FRAME    = 3'd1,
                     ST_PARSE_CHECK = 3'd2,
                     ST_DUP_SCAN    = 3'd3,
                     ST_AUTHORIZE   = 3'd4,
                     ST_ACTUATE     = 3'd5,
                     ST_TX_RESP     = 3'd6,
                     ST_RESET_MEM   = 3'd7;

    // ------------------------------------------------------------------------
    // UART Frame & Command Definitions
    // ------------------------------------------------------------------------
    localparam [7:0] RX_SOF = 8'hAA;
    localparam [7:0] TX_SOF = 8'h55;

    localparam [7:0] CMD_AUTH_CHECK    = 8'h01,
                     CMD_STATUS_QUERY  = 8'h02,
                     CMD_RESET_SESSION = 8'h03,
                     CMD_DOOR_OVERRIDE = 8'h04;

    localparam [7:0] DEC_GRANTED             = 8'h01,
                     DEC_DENIED_MEMBERSHIP   = 8'h02,
                     DEC_DENIED_DUPLICATE    = 8'h03,
                     DEC_DENIED_INVALID_AUTH = 8'h04,
                     DEC_STATUS_OK           = 8'h05,
                     DEC_RESET_OK            = 8'h06,
                     DEC_OVERRIDE_OK         = 8'h07,
                     DEC_ERR_CHECKSUM        = 8'hEE;

    // Auth flag bit positions in rx_buf[6]
    localparam integer FLAG_BACKEND_AUTH_VALID = 0;
    localparam integer FLAG_DUE_PAYING_MEMBER  = 1;
    localparam integer FLAG_NETID_VERIFIED     = 2;
    localparam integer FLAG_OFFICER_OVERRIDE   = 3;
    localparam integer FLAG_EVENT_ACTIVE       = 4;

    // ------------------------------------------------------------------------
    // Internal Registers & Hardware Duplicate-Prevention CAM Table
    // ------------------------------------------------------------------------
    reg [7:0]  rx_buf [0:7];
    reg [2:0]  rx_byte_idx;

    reg [7:0]  tx_buf [0:7];
    reg [3:0]  tx_byte_idx;
    reg        tx_wait_ack;

    reg [31:0] dup_table_tag   [0:MAX_MEMBERS-1];
    reg        dup_table_valid [0:MAX_MEMBERS-1];
    reg [7:0]  dup_entry_count;
    reg [7:0]  dup_scan_idx;
    reg        dup_found;

    reg [31:0] active_member_tag;
    reg [7:0]  active_cmd;
    reg [7:0]  active_flags;

    reg [15:0] actuate_timer;
    reg [1:0]  buzzer_mode; // 0=off, 1=chime(grant), 2=double(dup), 3=alarm(deny)
    reg [2:0]  reset_idx_hi;
    reg [7:0]  reset_idx;

    wire [7:0] rx_checksum_calc;
    assign rx_checksum_calc = rx_buf[1] ^ rx_buf[2] ^ rx_buf[3] ^
                              rx_buf[4] ^ rx_buf[5] ^ rx_buf[6];

    integer i;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fsm_state       <= ST_IDLE;
            rx_byte_idx     <= 3'd0;
            tx_byte_idx     <= 4'd0;
            tx_start        <= 1'b0;
            tx_data         <= 8'd0;
            tx_wait_ack     <= 1'b0;

            lock_unlock     <= 1'b0;
            led_green       <= 1'b0;
            led_red         <= 1'b0;
            led_amber       <= 1'b0;
            buzzer_out      <= 1'b0;

            status_reg      <= 8'd0;
            granted_count   <= 16'd0;
            denied_count    <= 8'd0;
            duplicate_count <= 8'd0;
            last_decision   <= 8'd0;

            dup_entry_count <= 8'd0;
            dup_scan_idx    <= 8'd0;
            dup_found       <= 1'b0;

            active_member_tag <= 32'd0;
            active_cmd        <= 8'd0;
            active_flags      <= 8'd0;
            actuate_timer     <= 16'd0;
            buzzer_mode       <= 2'd0;
            reset_idx         <= 8'd0;
            reset_idx_hi      <= 3'd0;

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
                // ------------------------------------------------------------
                // ST_IDLE: Wait for SOF (0xAA) byte on UART RX
                // ------------------------------------------------------------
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

                // ------------------------------------------------------------
                // ST_RX_FRAME: Collect remaining 7 bytes of UART command frame
                // ------------------------------------------------------------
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

                // ------------------------------------------------------------
                // ST_PARSE_CHECK: Verify XOR checksum & route command
                // ------------------------------------------------------------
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

                // ------------------------------------------------------------
                // ST_DUP_SCAN: Sequential hardware scan of duplicate-admission CAM
                // ------------------------------------------------------------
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

                // ------------------------------------------------------------
                // ST_AUTHORIZE: Core access-control decision logic
                // ------------------------------------------------------------
                ST_AUTHORIZE: begin
                    if (!active_flags[FLAG_BACKEND_AUTH_VALID] || !active_flags[FLAG_EVENT_ACTIVE]) begin
                        // Backend rejected token/auth or event is inactive
                        last_decision <= DEC_DENIED_INVALID_AUTH;
                        lock_unlock   <= 1'b0;
                        led_green     <= 1'b0;
                        led_red       <= 1'b1;
                        led_amber     <= 1'b0;
                        buzzer_mode   <= 2'd3;
                        if (denied_count != 8'hFF)
                            denied_count <= denied_count + 8'd1;
                    end else if (dup_found && !active_flags[FLAG_OFFICER_OVERRIDE]) begin
                        // Duplicate admission blocked by hardware CAM
                        last_decision <= DEC_DENIED_DUPLICATE;
                        lock_unlock   <= 1'b0;
                        led_green     <= 1'b0;
                        led_red       <= 1'b1;
                        led_amber     <= 1'b1;
                        buzzer_mode   <= 2'd2;
                        if (duplicate_count != 8'hFF)
                            duplicate_count <= duplicate_count + 8'd1;
                    end else if (!active_flags[FLAG_DUE_PAYING_MEMBER] && !active_flags[FLAG_OFFICER_OVERRIDE]) begin
                        // Unpaid / guest membership -> door stays locked
                        last_decision <= DEC_DENIED_MEMBERSHIP;
                        lock_unlock   <= 1'b0;
                        led_green     <= 1'b0;
                        led_red       <= 1'b1;
                        led_amber     <= 1'b0;
                        buzzer_mode   <= 2'd3;
                        if (denied_count != 8'hFF)
                            denied_count <= denied_count + 8'd1;
                    end else if (!active_flags[FLAG_NETID_VERIFIED] && !active_flags[FLAG_OFFICER_OVERRIDE]) begin
                        // Unverified NetID -> door stays locked
                        last_decision <= DEC_DENIED_INVALID_AUTH;
                        lock_unlock   <= 1'b0;
                        led_green     <= 1'b0;
                        led_red       <= 1'b1;
                        led_amber     <= 1'b0;
                        buzzer_mode   <= 2'd3;
                        if (denied_count != 8'hFF)
                            denied_count <= denied_count + 8'd1;
                    end else begin
                        // Verified active due-paying member (or officer override) -> GRANT ACCESS
                        last_decision <= DEC_GRANTED;
                        lock_unlock   <= 1'b1;
                        led_green     <= 1'b1;
                        led_red       <= 1'b0;
                        led_amber     <= active_flags[FLAG_OFFICER_OVERRIDE];
                        buzzer_mode   <= 2'd1;
                        granted_count <= granted_count + 16'd1;

                        // Store member_tag in duplicate-prevention CAM if not already present
                        if (!dup_found && (dup_entry_count < MAX_MEMBERS[7:0])) begin
                            dup_table_tag[dup_entry_count]   <= active_member_tag;
                            dup_table_valid[dup_entry_count] <= 1'b1;
                            dup_entry_count                  <= dup_entry_count + 8'd1;
                        end
                    end

                    actuate_timer <= ACTUATE_CYCLES[15:0];
                    fsm_state     <= ST_ACTUATE;
                end

                // ------------------------------------------------------------
                // ST_ACTUATE: Drive lock, LEDs, and buzzer waveform patterns
                // ------------------------------------------------------------
                ST_ACTUATE: begin
                    // Snapshot hardware I/O + decision state into status_reg
                    status_reg <= {
                        (buzzer_mode != 2'd0),
                        led_amber,
                        led_red,
                        led_green,
                        lock_unlock,
                        ST_ACTUATE
                    };

                    // Deterministic buzzer tone gate pattern
                    case (buzzer_mode)
                        2'd1: buzzer_out <= (actuate_timer > (ACTUATE_CYCLES - BUZZER_PULSE_CYCLES)); // Single grant chime
                        2'd2: buzzer_out <= ((actuate_timer % 8) < 4); // Double-beep duplicate warning
                        2'd3: buzzer_out <= (actuate_timer > (ACTUATE_CYCLES >> 1)); // Long denial tone
                        default: buzzer_out <= 1'b0;
                    endcase

                    if (actuate_timer > 16'd1) begin
                        actuate_timer <= actuate_timer - 16'd1;
                    end else begin
                        // Latch TX response packet before returning outputs to safe state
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

                // ------------------------------------------------------------
                // ST_RESET_MEM: Clear hardware duplicate CAM & reset counters
                // ------------------------------------------------------------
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

                // ------------------------------------------------------------
                // ST_TX_RESP: Transmit 8-byte response frame over UART TX
                // ------------------------------------------------------------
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
                        // Wait for uart_tx to assert and deassert tx_busy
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
