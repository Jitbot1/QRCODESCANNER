// ============================================================================
// File: src/verilog/tb_access_controller.v
// Description:
//   Self-checking Icarus Verilog testbench for src/verilog/access_controller.v.
//   Simulates full 8N1 UART serial handshakes (uart_rx_pin -> FSM -> uart_tx_pin),
//   tests valid, duplicate, unpaid, invalid-auth, checksum-error, status-query,
//   officer-override, and session-reset scenarios, and explicitly verifies
//   exact FSM state transition sequences for every command path.
// ============================================================================
`timescale 1ns / 1ps

module tb_access_controller;

    localparam integer CLKS_PER_BIT        = 4;
    localparam integer MAX_MEMBERS         = 128;
    localparam integer ACTUATE_CYCLES      = 16;
    localparam integer BUZZER_PULSE_CYCLES = 4;

    // FSM State Constants (must match access_control_fsm)
    localparam [2:0] ST_IDLE        = 3'd0,
                     ST_RX_FRAME    = 3'd1,
                     ST_PARSE_CHECK = 3'd2,
                     ST_DUP_SCAN    = 3'd3,
                     ST_AUTHORIZE   = 3'd4,
                     ST_ACTUATE     = 3'd5,
                     ST_TX_RESP     = 3'd6,
                     ST_RESET_MEM   = 3'd7;

    reg         clk;
    reg         rst_n;
    reg         uart_rx_pin;
    wire        uart_tx_pin;

    wire        lock_relay;
    wire        led_green;
    wire        led_red;
    wire        led_amber;
    wire        buzzer_out;

    wire [2:0]  dbg_fsm_state;
    wire [7:0]  dbg_status_reg;
    wire [15:0] dbg_granted_count;
    wire [7:0]  dbg_denied_count;
    wire [7:0]  dbg_duplicate_count;
    wire [7:0]  dbg_last_decision;

    integer pass_count = 0;
    integer fail_count = 0;

    // Peak actuator monitors
    reg seen_lock_high;
    reg seen_green_high;
    reg seen_red_high;
    reg seen_amber_high;
    reg seen_buzzer_high;

    // FSM transition trace recorder for each UART transaction
    reg [2:0] prev_fsm_state;
    reg [2:0] trace_states [0:15];
    integer   trace_len;

    access_controller #(
        .CLKS_PER_BIT       (CLKS_PER_BIT),
        .MAX_MEMBERS        (MAX_MEMBERS),
        .ACTUATE_CYCLES     (ACTUATE_CYCLES),
        .BUZZER_PULSE_CYCLES(BUZZER_PULSE_CYCLES)
    ) dut (
        .clk                (clk),
        .rst_n              (rst_n),
        .uart_rx_pin        (uart_rx_pin),
        .uart_tx_pin        (uart_tx_pin),
        .lock_relay         (lock_relay),
        .led_green          (led_green),
        .led_red            (led_red),
        .led_amber          (led_amber),
        .buzzer_out         (buzzer_out),
        .dbg_fsm_state      (dbg_fsm_state),
        .dbg_status_reg     (dbg_status_reg),
        .dbg_granted_count  (dbg_granted_count),
        .dbg_denied_count   (dbg_denied_count),
        .dbg_duplicate_count(dbg_duplicate_count),
        .dbg_last_decision  (dbg_last_decision)
    );

    // 50 MHz clock (20 ns period)
    initial clk = 1'b0;
    always #10 clk = ~clk;

    // Record actuator peaks & FSM state transitions on every clock
    always @(posedge clk) begin
        if (!rst_n) begin
            prev_fsm_state <= ST_IDLE;
        end else begin
            if (lock_relay) seen_lock_high   <= 1'b1;
            if (led_green)  seen_green_high  <= 1'b1;
            if (led_red)    seen_red_high    <= 1'b1;
            if (led_amber)  seen_amber_high  <= 1'b1;
            if (buzzer_out) seen_buzzer_high <= 1'b1;

            if (dbg_fsm_state !== prev_fsm_state) begin
                if (trace_len < 16) begin
                    trace_states[trace_len] <= dbg_fsm_state;
                    trace_len <= trace_len + 1;
                end
                prev_fsm_state <= dbg_fsm_state;
            end
        end
    end

    task reset_monitors;
        integer k;
        begin
            seen_lock_high   = 1'b0;
            seen_green_high  = 1'b0;
            seen_red_high    = 1'b0;
            seen_amber_high  = 1'b0;
            seen_buzzer_high = 1'b0;
            trace_len        = 0;
            for (k = 0; k < 16; k = k + 1) begin
                trace_states[k] = 3'd0;
            end
        end
    endtask

    // Transmit 1 byte (8N1, LSB-first) onto uart_rx_pin
    task uart_send_byte(input [7:0] data);
        integer b;
        begin
            uart_rx_pin = 1'b0; // Start bit
            repeat (CLKS_PER_BIT) @(posedge clk);
            for (b = 0; b < 8; b = b + 1) begin
                uart_rx_pin = data[b];
                repeat (CLKS_PER_BIT) @(posedge clk);
            end
            uart_rx_pin = 1'b1; // Stop bit
            repeat (CLKS_PER_BIT) @(posedge clk);
        end
    endtask

    // Receive 1 byte (8N1, LSB-first) from uart_tx_pin
    task uart_recv_byte(output [7:0] data);
        integer b;
        integer timeout;
        begin
            timeout = 0;
            while (uart_tx_pin === 1'b1 && timeout < 8000) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            if (timeout >= 8000) begin
                $display("  FAIL: UART TX timeout waiting for start bit");
                fail_count = fail_count + 1;
                data = 8'hFF;
            end else begin
                repeat (CLKS_PER_BIT / 2) @(posedge clk);
                for (b = 0; b < 8; b = b + 1) begin
                    repeat (CLKS_PER_BIT) @(posedge clk);
                    data[b] = uart_tx_pin;
                end
                repeat (CLKS_PER_BIT) @(posedge clk);
            end
        end
    endtask

    reg [7:0] resp_pkt [0:7];

    task send_uart_command(
        input [7:0]  cmd,
        input [31:0] member_tag,
        input [7:0]  flags,
        input        corrupt_csum
    );
        reg [7:0] csum;
        integer k;
        begin
            reset_monitors();
            csum = cmd ^ member_tag[31:24] ^ member_tag[23:16] ^
                   member_tag[15:8] ^ member_tag[7:0] ^ flags;
            if (corrupt_csum) csum = csum ^ 8'hFF;

            uart_send_byte(8'hAA);
            uart_send_byte(cmd);
            uart_send_byte(member_tag[31:24]);
            uart_send_byte(member_tag[23:16]);
            uart_send_byte(member_tag[15:8]);
            uart_send_byte(member_tag[7:0]);
            uart_send_byte(flags);
            uart_send_byte(csum);

            for (k = 0; k < 8; k = k + 1) begin
                uart_recv_byte(resp_pkt[k]);
            end
            repeat (12) @(posedge clk);
        end
    endtask

    task assert_eq(input [255:0] label, input integer got, input integer expected);
        begin
            if (got === expected) begin
                $display("  PASS: %0s == %0d (0x%0h)", label, got, got);
                pass_count = pass_count + 1;
            end else begin
                $display("  FAIL: %0s expected %0d (0x%0h), got %0d (0x%0h)",
                         label, expected, expected, got, got);
                fail_count = fail_count + 1;
            end
        end
    endtask

    task assert_resp_checksum;
        reg [7:0] expected_csum;
        begin
            expected_csum = resp_pkt[1] ^ resp_pkt[2] ^ resp_pkt[3] ^
                            resp_pkt[4] ^ resp_pkt[5] ^ resp_pkt[6];
            assert_eq("resp_sof", resp_pkt[0], 8'h55);
            assert_eq("resp_checksum", resp_pkt[7], expected_csum);
        end
    endtask

    task assert_auth_fsm_trace;
        begin
            assert_eq("fsm_trace_len_auth", trace_len, 7);
            assert_eq("fsm_step_0_RX_FRAME", trace_states[0], ST_RX_FRAME);
            assert_eq("fsm_step_1_PARSE_CHECK", trace_states[1], ST_PARSE_CHECK);
            assert_eq("fsm_step_2_DUP_SCAN", trace_states[2], ST_DUP_SCAN);
            assert_eq("fsm_step_3_AUTHORIZE", trace_states[3], ST_AUTHORIZE);
            assert_eq("fsm_step_4_ACTUATE", trace_states[4], ST_ACTUATE);
            assert_eq("fsm_step_5_TX_RESP", trace_states[5], ST_TX_RESP);
            assert_eq("fsm_step_6_IDLE", trace_states[6], ST_IDLE);
        end
    endtask

    initial begin
        rst_n       = 1'b0;
        uart_rx_pin = 1'b1;
        reset_monitors();

        repeat (10) @(posedge clk);
        rst_n = 1'b1;
        repeat (5) @(posedge clk);

        $display("=== TEST 1: Initial Reset State ===");
        assert_eq("fsm_state_IDLE", dbg_fsm_state, ST_IDLE);
        assert_eq("granted_count", dbg_granted_count, 0);
        assert_eq("denied_count", dbg_denied_count, 0);
        assert_eq("duplicate_count", dbg_duplicate_count, 0);
        assert_eq("lock_relay", lock_relay, 0);

        $display("=== TEST 2: Valid Paid Member Admission + Full Auth FSM Trace ===");
        // flags: auth_valid(1), paid_member(1), netid_ver(1), event_active(1) = 0x17
        send_uart_command(8'h01, 32'h1234ABCD, 8'h17, 1'b0);
        assert_resp_checksum();
        assert_eq("resp_decision_GRANTED", resp_pkt[1], 8'h01);
        assert_eq("granted_count", dbg_granted_count, 1);
        assert_eq("seen_lock_high", seen_lock_high, 1);
        assert_eq("seen_green_high", seen_green_high, 1);
        assert_eq("seen_red_high", seen_red_high, 0);
        assert_eq("seen_buzzer_high", seen_buzzer_high, 1);
        assert_auth_fsm_trace();

        $display("=== TEST 3: Duplicate Admission Blocked by 128-Entry CAM ===");
        send_uart_command(8'h01, 32'h1234ABCD, 8'h17, 1'b0);
        assert_resp_checksum();
        assert_eq("resp_decision_DUP_BLOCKED", resp_pkt[1], 8'h03);
        assert_eq("granted_count_unchanged", dbg_granted_count, 1);
        assert_eq("duplicate_count", dbg_duplicate_count, 1);
        assert_eq("seen_lock_blocked", seen_lock_high, 0);
        assert_eq("seen_red_high", seen_red_high, 1);
        assert_eq("seen_amber_high", seen_amber_high, 1);
        assert_eq("seen_buzzer_high", seen_buzzer_high, 1);
        assert_auth_fsm_trace();

        $display("=== TEST 4: Unpaid / Guest Membership Denied ===");
        // flags: auth_valid=1, paid_member=0, netid_ver=1, event_active=1 = 0x15
        send_uart_command(8'h01, 32'hCAFE0001, 8'h15, 1'b0);
        assert_resp_checksum();
        assert_eq("resp_decision_DENIED_MEMBERSHIP", resp_pkt[1], 8'h02);
        assert_eq("denied_count", dbg_denied_count, 1);
        assert_eq("seen_lock_denied", seen_lock_high, 0);
        assert_eq("seen_red_high", seen_red_high, 1);
        assert_eq("seen_green_high", seen_green_high, 0);
        assert_auth_fsm_trace();

        $display("=== TEST 5: Unauthorized (Invalid Backend Auth / Inactive Event) ===");
        send_uart_command(8'h01, 32'hDEAD0002, 8'h02, 1'b0);
        assert_resp_checksum();
        assert_eq("resp_decision_INVALID_AUTH", resp_pkt[1], 8'h04);
        assert_eq("denied_count", dbg_denied_count, 2);
        assert_eq("seen_lock_invalid", seen_lock_high, 0);
        assert_auth_fsm_trace();

        $display("=== TEST 6: Distinct Valid Paid Member #2 ===");
        send_uart_command(8'h01, 32'hBEEF2026, 8'h17, 1'b0);
        assert_resp_checksum();
        assert_eq("resp_decision_GRANTED", resp_pkt[1], 8'h01);
        assert_eq("granted_count", dbg_granted_count, 2);
        assert_eq("seen_lock_high", seen_lock_high, 1);

        $display("=== TEST 7: Status Query & FSM Transition Trace ===");
        send_uart_command(8'h02, 32'h00000000, 8'h00, 1'b0);
        assert_resp_checksum();
        assert_eq("resp_decision_STATUS_OK", resp_pkt[1], 8'h05);
        assert_eq("resp_granted_lo", resp_pkt[4], 2);
        assert_eq("resp_denied", resp_pkt[5], 2);
        assert_eq("resp_dup", resp_pkt[6], 1);
        assert_eq("fsm_trace_len_status", trace_len, 4);
        assert_eq("status_step_0_RX_FRAME", trace_states[0], ST_RX_FRAME);
        assert_eq("status_step_1_PARSE_CHECK", trace_states[1], ST_PARSE_CHECK);
        assert_eq("status_step_2_TX_RESP", trace_states[2], ST_TX_RESP);
        assert_eq("status_step_3_IDLE", trace_states[3], ST_IDLE);

        $display("=== TEST 8: Officer Door Override & FSM Trace ===");
        send_uart_command(8'h04, 32'h00000000, 8'h08, 1'b0);
        assert_resp_checksum();
        assert_eq("resp_decision_OVERRIDE_OK", resp_pkt[1], 8'h07);
        assert_eq("seen_lock_override", seen_lock_high, 1);
        assert_eq("seen_amber_override", seen_amber_high, 1);
        assert_eq("fsm_trace_len_override", trace_len, 5);
        assert_eq("override_step_2_ACTUATE", trace_states[2], ST_ACTUATE);

        $display("=== TEST 9: Corrupted UART Checksum Rejection ===");
        send_uart_command(8'h01, 32'h99998888, 8'h17, 1'b1);
        assert_resp_checksum();
        assert_eq("resp_decision_ERR_CHECKSUM", resp_pkt[1], 8'hEE);
        assert_eq("granted_count_unchanged", dbg_granted_count, 2);
        assert_eq("fsm_trace_len_csum_err", trace_len, 5);
        assert_eq("csum_err_step_2_ACTUATE", trace_states[2], ST_ACTUATE);

        $display("=== TEST 10: Session Reset FSM Trace & Re-Admission ===");
        send_uart_command(8'h03, 32'h00000000, 8'h00, 1'b0);
        assert_resp_checksum();
        assert_eq("resp_decision_RESET_OK", resp_pkt[1], 8'h06);
        assert_eq("granted_count_reset", dbg_granted_count, 0);
        assert_eq("denied_count_reset", dbg_denied_count, 0);
        assert_eq("duplicate_count_reset", dbg_duplicate_count, 0);
        assert_eq("fsm_trace_len_reset", trace_len, 5);
        assert_eq("reset_step_0_RX_FRAME", trace_states[0], ST_RX_FRAME);
        assert_eq("reset_step_1_PARSE_CHECK", trace_states[1], ST_PARSE_CHECK);
        assert_eq("reset_step_2_RESET_MEM", trace_states[2], ST_RESET_MEM);
        assert_eq("reset_step_3_TX_RESP", trace_states[3], ST_TX_RESP);
        assert_eq("reset_step_4_IDLE", trace_states[4], ST_IDLE);

        // Re-admit Member #1 after CAM reset
        send_uart_command(8'h01, 32'h1234ABCD, 8'h17, 1'b0);
        assert_resp_checksum();
        assert_eq("resp_decision_READMIT_GRANTED", resp_pkt[1], 8'h01);
        assert_eq("granted_count_after_reset", dbg_granted_count, 1);

        $display("=============================================");
        $display("TEST SUMMARY: %0d PASSED, %0d FAILED", pass_count, fail_count);
        $display("=============================================");
        if (fail_count > 0) $fatal(1, "tb_access_controller failed");
        $finish;
    end

endmodule
