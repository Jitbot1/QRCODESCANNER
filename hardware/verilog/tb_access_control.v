// ============================================================================
// Testbench: tb_access_control
// Description: Self-checking Icarus Verilog testbench for fpga_access_top.
//   Simulates full 8N1 UART serial bitstreams (host -> FPGA -> host) across
//   all FSM transitions, membership checks, duplicate prevention, counters,
//   hardware lock/LED/buzzer signals, status queries, and session reset.
// ============================================================================
`timescale 1ns / 1ps

module tb_access_control;

    localparam integer CLKS_PER_BIT        = 4;
    localparam integer MAX_MEMBERS         = 16;
    localparam integer ACTUATE_CYCLES      = 16;
    localparam integer BUZZER_PULSE_CYCLES = 4;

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

    // Track peak actuator signals during each transaction
    reg seen_lock_high;
    reg seen_green_high;
    reg seen_red_high;
    reg seen_amber_high;
    reg seen_buzzer_high;

    fpga_access_top #(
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

    // Monitor actuator signals
    always @(posedge clk) begin
        if (lock_relay) seen_lock_high   <= 1'b1;
        if (led_green)  seen_green_high  <= 1'b1;
        if (led_red)    seen_red_high    <= 1'b1;
        if (led_amber)  seen_amber_high  <= 1'b1;
        if (buzzer_out) seen_buzzer_high <= 1'b1;
    end

    task reset_monitors;
        begin
            seen_lock_high   = 1'b0;
            seen_green_high  = 1'b0;
            seen_red_high    = 1'b0;
            seen_amber_high  = 1'b0;
            seen_buzzer_high = 1'b0;
        end
    endtask

    // Transmit a single 8N1 UART byte onto uart_rx_pin
    task uart_send_byte(input [7:0] data);
        integer b;
        begin
            // Start bit
            uart_rx_pin = 1'b0;
            repeat (CLKS_PER_BIT) @(posedge clk);

            // 8 data bits LSB first
            for (b = 0; b < 8; b = b + 1) begin
                uart_rx_pin = data[b];
                repeat (CLKS_PER_BIT) @(posedge clk);
            end

            // Stop bit
            uart_rx_pin = 1'b1;
            repeat (CLKS_PER_BIT) @(posedge clk);
        end
    endtask

    // Receive a single 8N1 UART byte from uart_tx_pin
    task uart_recv_byte(output [7:0] data);
        integer b;
        integer timeout;
        begin
            timeout = 0;
            while (uart_tx_pin == 1'b1 && timeout < 5000) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            if (timeout >= 5000) begin
                $display("FAIL: UART TX response timeout waiting for start bit");
                fail_count = fail_count + 1;
                data = 8'hFF;
            end else begin
                // Advance to center of start bit
                repeat (CLKS_PER_BIT / 2) @(posedge clk);
                // Sample 8 data bits at center of each bit
                for (b = 0; b < 8; b = b + 1) begin
                    repeat (CLKS_PER_BIT) @(posedge clk);
                    data[b] = uart_tx_pin;
                end
                // Wait through stop bit
                repeat (CLKS_PER_BIT) @(posedge clk);
            end
        end
    endtask

    reg [7:0] resp_pkt [0:7];

    // Send an 8-byte command frame and receive the 8-byte UART response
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
            repeat (10) @(posedge clk);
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

    initial begin
        rst_n       = 1'b0;
        uart_rx_pin = 1'b1;
        reset_monitors();

        repeat (10) @(posedge clk);
        rst_n = 1'b1;
        repeat (5) @(posedge clk);

        $display("=== TEST 1: Initial Reset State ===");
        assert_eq("fsm_state", dbg_fsm_state, 0);
        assert_eq("granted_count", dbg_granted_count, 0);
        assert_eq("denied_count", dbg_denied_count, 0);
        assert_eq("duplicate_count", dbg_duplicate_count, 0);
        assert_eq("lock_relay", lock_relay, 0);

        $display("=== TEST 2: Admit Verified Paid Member #1 (tag=0x1234ABCD) ===");
        // flags: bit0=auth_valid(1), bit1=paid_member(1), bit2=netid_ver(1), bit4=event_active(1) => 0x17
        send_uart_command(8'h01, 32'h1234ABCD, 8'h17, 1'b0);
        assert_eq("resp_sof", resp_pkt[0], 8'h55);
        assert_eq("resp_decision_GRANTED", resp_pkt[1], 8'h01);
        assert_eq("granted_count", dbg_granted_count, 1);
        assert_eq("seen_lock_high", seen_lock_high, 1);
        assert_eq("seen_green_high", seen_green_high, 1);
        assert_eq("seen_red_high", seen_red_high, 0);
        assert_eq("seen_buzzer_high", seen_buzzer_high, 1);

        $display("=== TEST 3: Block Duplicate Admission for Member #1 (tag=0x1234ABCD) ===");
        send_uart_command(8'h01, 32'h1234ABCD, 8'h17, 1'b0);
        assert_eq("resp_decision_DUP_BLOCKED", resp_pkt[1], 8'h03);
        assert_eq("granted_count_unchanged", dbg_granted_count, 1);
        assert_eq("duplicate_count", dbg_duplicate_count, 1);
        assert_eq("seen_lock_high_blocked", seen_lock_high, 0);
        assert_eq("seen_red_high", seen_red_high, 1);
        assert_eq("seen_amber_high", seen_amber_high, 1);
        assert_eq("seen_buzzer_high", seen_buzzer_high, 1);

        $display("=== TEST 4: Deny Unpaid / Guest Member (tag=0xCAFE0001) ===");
        // flags: auth_valid=1, paid_member=0, netid_ver=1, event_active=1 => 0x15
        send_uart_command(8'h01, 32'hCAFE0001, 8'h15, 1'b0);
        assert_eq("resp_decision_DENIED_MEMBERSHIP", resp_pkt[1], 8'h02);
        assert_eq("denied_count", dbg_denied_count, 1);
        assert_eq("seen_lock_high_denied", seen_lock_high, 0);
        assert_eq("seen_red_high", seen_red_high, 1);
        assert_eq("seen_green_high", seen_green_high, 0);

        $display("=== TEST 5: Deny Invalid Backend Auth ===");
        send_uart_command(8'h01, 32'hDEAD0002, 8'h16, 1'b0); // auth_valid=0, paid=1, netid=1, active=1
        assert_eq("resp_decision_INVALID_AUTH", resp_pkt[1], 8'h04);
        assert_eq("denied_count", dbg_denied_count, 2);
        assert_eq("seen_lock_high_invalid", seen_lock_high, 0);

        $display("=== TEST 6: Deny Paid Member with Unverified NetID ===");
        send_uart_command(8'h01, 32'hDEAD0003, 8'h13, 1'b0); // auth_valid=1, paid=1, netid=0, active=1
        assert_eq("resp_decision_UNVERIFIED_NETID", resp_pkt[1], 8'h04);
        assert_eq("denied_count", dbg_denied_count, 3);
        assert_eq("seen_lock_high_unverified", seen_lock_high, 0);

        $display("=== TEST 7: Deny Inactive Event ===");
        send_uart_command(8'h01, 32'hDEAD0004, 8'h07, 1'b0); // auth_valid=1, paid=1, netid=1, active=0
        assert_eq("resp_decision_INACTIVE_EVENT", resp_pkt[1], 8'h04);
        assert_eq("denied_count", dbg_denied_count, 4);
        assert_eq("seen_lock_high_inactive", seen_lock_high, 0);

        $display("=== TEST 8: Admit Distinct Verified Paid Member #2 (tag=0xBEEF2026) ===");
        send_uart_command(8'h01, 32'hBEEF2026, 8'h17, 1'b0);
        assert_eq("resp_decision_GRANTED", resp_pkt[1], 8'h01);
        assert_eq("granted_count", dbg_granted_count, 2);
        assert_eq("seen_lock_high", seen_lock_high, 1);

        $display("=== TEST 9: Query Hardware Status & Counters ===");
        send_uart_command(8'h02, 32'h00000000, 8'h00, 1'b0);
        assert_eq("resp_decision_STATUS_OK", resp_pkt[1], 8'h05);
        assert_eq("resp_granted_lo", resp_pkt[4], 2);
        assert_eq("resp_denied", resp_pkt[5], 4);
        assert_eq("resp_dup", resp_pkt[6], 1);

        $display("=== TEST 10: Officer Door Lock Override & Auth Override Flag ===");
        send_uart_command(8'h04, 32'h00000000, 8'h08, 1'b0);
        assert_eq("resp_decision_OVERRIDE_OK", resp_pkt[1], 8'h07);
        assert_eq("seen_lock_high_override", seen_lock_high, 1);
        assert_eq("seen_amber_high_override", seen_amber_high, 1);

        // Auth check with FLAG_OFFICER_OVERRIDE=1 (bit3) on previously admitted tag
        send_uart_command(8'h01, 32'h1234ABCD, 8'h1F, 1'b0);
        assert_eq("resp_decision_AUTH_OVERRIDE_GRANTED", resp_pkt[1], 8'h01);
        assert_eq("granted_count_after_override", dbg_granted_count, 3);
        assert_eq("seen_lock_high_auth_override", seen_lock_high, 1);

        $display("=== TEST 11: Reject Corrupted UART Checksum ===");
        send_uart_command(8'h01, 32'h99998888, 8'h17, 1'b1);
        assert_eq("resp_decision_ERR_CHECKSUM", resp_pkt[1], 8'hEE);
        assert_eq("granted_count_unchanged", dbg_granted_count, 3);

        $display("=== TEST 12: Session Reset & Re-admit Member #1 ===");
        send_uart_command(8'h03, 32'h00000000, 8'h00, 1'b0);
        assert_eq("resp_decision_RESET_OK", resp_pkt[1], 8'h06);
        assert_eq("granted_count_reset", dbg_granted_count, 0);
        assert_eq("denied_count_reset", dbg_denied_count, 0);
        assert_eq("duplicate_count_reset", dbg_duplicate_count, 0);

        send_uart_command(8'h01, 32'h1234ABCD, 8'h17, 1'b0);
        assert_eq("resp_decision_READMIT_GRANTED", resp_pkt[1], 8'h01);
        assert_eq("granted_count_after_reset", dbg_granted_count, 1);

        $display("=============================================");
        $display("TEST SUMMARY: %0d PASSED, %0d FAILED", pass_count, fail_count);
        $display("=============================================");
        if (fail_count > 0) $fatal(1, "Verilog access control testbench failed");
        $finish;
    end

endmodule
