// ============================================================================
// Module: sim_uart_host
// Description: Icarus Verilog UART Co-Simulation Harness for Backend Integration.
//   - Restores FPGA hardware registers & duplicate-admission CAM state from
//     +STATE_IN=<path> (if present) so FPGA hardware memory persists across
//     backend transactions.
//   - Bit-bangs an 8-byte UART command frame (+TX_HEX=16hexchars) into
//     fpga_access_top.uart_rx_pin at real 8N1 serial timing.
//   - Captures FSM transitions, actuator waveforms (lock, LEDs, buzzer), and
//     decodes the 8-byte UART response frame from fpga_access_top.uart_tx_pin.
//   - Persists updated FPGA registers & CAM state to +STATE_OUT=<path>.
// ============================================================================
`timescale 1ns / 1ps

module sim_uart_host;

    localparam integer CLKS_PER_BIT        = 4;
    localparam integer MAX_MEMBERS         = 128;
    localparam integer ACTUATE_CYCLES      = 24;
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

    initial clk = 1'b0;
    always #10 clk = ~clk;

    reg [1023:0] state_in_path;
    reg [1023:0] state_out_path;
    reg [63:0]   tx_frame_hex;
    reg [7:0]    rx_pkt [0:7];

    // Waveform & FSM trace capture
    reg [2:0] prev_fsm_state;
    reg       seen_lock;
    reg       seen_green;
    reg       seen_red;
    reg       seen_amber;
    reg       seen_buzzer;
    integer   buzzer_edges;
    reg       prev_buzzer;
    integer   trace_len;
    reg [2:0] trace_states [0:31];

    always @(posedge clk) begin
        if (rst_n) begin
            if (lock_relay) seen_lock   <= 1'b1;
            if (led_green)  seen_green  <= 1'b1;
            if (led_red)    seen_red    <= 1'b1;
            if (led_amber)  seen_amber  <= 1'b1;
            if (buzzer_out) seen_buzzer <= 1'b1;
            if (buzzer_out && !prev_buzzer) buzzer_edges <= buzzer_edges + 1;
            prev_buzzer <= buzzer_out;

            if (dbg_fsm_state != prev_fsm_state) begin
                if (trace_len < 32) begin
                    trace_states[trace_len] <= dbg_fsm_state;
                    trace_len <= trace_len + 1;
                end
                prev_fsm_state <= dbg_fsm_state;
            end
        end
    end

    task uart_send_byte(input [7:0] data);
        integer b;
        begin
            uart_rx_pin = 1'b0;
            repeat (CLKS_PER_BIT) @(posedge clk);
            for (b = 0; b < 8; b = b + 1) begin
                uart_rx_pin = data[b];
                repeat (CLKS_PER_BIT) @(posedge clk);
            end
            uart_rx_pin = 1'b1;
            repeat (CLKS_PER_BIT) @(posedge clk);
        end
    endtask

    task uart_recv_byte(output [7:0] data);
        integer b;
        integer timeout;
        begin
            timeout = 0;
            while (uart_tx_pin == 1'b1 && timeout < 10000) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            if (timeout >= 10000) begin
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

    integer fd;
    integer scan_rc;
    integer idx;
    integer tmp_granted, tmp_denied, tmp_dup, tmp_status, tmp_last, tmp_entries;
    reg [31:0] tmp_tag;
    integer tmp_valid;

    initial begin
        rst_n          = 1'b0;
        uart_rx_pin    = 1'b1;
        seen_lock      = 1'b0;
        seen_green     = 1'b0;
        seen_red       = 1'b0;
        seen_amber     = 1'b0;
        seen_buzzer    = 1'b0;
        buzzer_edges   = 0;
        prev_buzzer    = 1'b0;
        trace_len      = 0;
        prev_fsm_state = 3'd0;
        tx_frame_hex   = 64'd0;
        state_in_path  = "";
        state_out_path = "";

        if (!$value$plusargs("TX_HEX=%h", tx_frame_hex)) begin
            $display("ERR: Missing +TX_HEX");
            $finish;
        end
        if ($value$plusargs("STATE_IN=%s", state_in_path)) begin end
        if ($value$plusargs("STATE_OUT=%s", state_out_path)) begin end

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        // Restore persistent FPGA hardware state registers & duplicate CAM if file exists
        if (state_in_path != "") begin
            fd = $fopen(state_in_path, "r");
            if (fd != 0) begin
                scan_rc = $fscanf(fd, "%h %h %h %h %h %h\n",
                                  tmp_granted, tmp_denied, tmp_dup,
                                  tmp_status, tmp_last, tmp_entries);
                if (scan_rc == 6) begin
                    dut.u_access_fsm.granted_count   = tmp_granted[15:0];
                    dut.u_access_fsm.denied_count    = tmp_denied[7:0];
                    dut.u_access_fsm.duplicate_count = tmp_dup[7:0];
                    dut.u_access_fsm.status_reg      = tmp_status[7:0];
                    dut.u_access_fsm.last_decision   = tmp_last[7:0];
                    dut.u_access_fsm.dup_entry_count = tmp_entries[7:0];
                    for (idx = 0; idx < MAX_MEMBERS; idx = idx + 1) begin
                        scan_rc = $fscanf(fd, "%h %d\n", tmp_tag, tmp_valid);
                        if (scan_rc == 2) begin
                            dut.u_access_fsm.dup_table_tag[idx]   = tmp_tag;
                            dut.u_access_fsm.dup_table_valid[idx] = tmp_valid[0];
                        end
                    end
                end
                $fclose(fd);
            end
        end

        // Bit-bang 8-byte UART frame to FPGA uart_rx_pin
        uart_send_byte(tx_frame_hex[63:56]);
        uart_send_byte(tx_frame_hex[55:48]);
        uart_send_byte(tx_frame_hex[47:40]);
        uart_send_byte(tx_frame_hex[39:32]);
        uart_send_byte(tx_frame_hex[31:24]);
        uart_send_byte(tx_frame_hex[23:16]);
        uart_send_byte(tx_frame_hex[15:8]);
        uart_send_byte(tx_frame_hex[7:0]);

        // Receive 8-byte UART response from FPGA uart_tx_pin
        for (idx = 0; idx < 8; idx = idx + 1) begin
            uart_recv_byte(rx_pkt[idx]);
        end
        repeat (4) @(posedge clk);

        // Save updated persistent FPGA hardware state
        if (state_out_path != "") begin
            fd = $fopen(state_out_path, "w");
            if (fd != 0) begin
                $fwrite(fd, "%04x %02x %02x %02x %02x %02x\n",
                        dut.u_access_fsm.granted_count,
                        dut.u_access_fsm.denied_count,
                        dut.u_access_fsm.duplicate_count,
                        dut.u_access_fsm.status_reg,
                        dut.u_access_fsm.last_decision,
                        dut.u_access_fsm.dup_entry_count);
                for (idx = 0; idx < MAX_MEMBERS; idx = idx + 1) begin
                    $fwrite(fd, "%08x %0d\n",
                            dut.u_access_fsm.dup_table_tag[idx],
                            dut.u_access_fsm.dup_table_valid[idx]);
                end
                $fclose(fd);
            end
        end

        // Emit structured telemetry line for backend parser
        $write("UART_RX_HEX=%02x%02x%02x%02x%02x%02x%02x%02x ",
               rx_pkt[0], rx_pkt[1], rx_pkt[2], rx_pkt[3],
               rx_pkt[4], rx_pkt[5], rx_pkt[6], rx_pkt[7]);
        $write("LOCK=%0d GREEN=%0d RED=%0d AMBER=%0d BUZZER=%0d BUZZER_PULSES=%0d ",
               seen_lock, seen_green, seen_red, seen_amber, seen_buzzer, buzzer_edges);
        $write("GRANTED=%0d DENIED=%0d DUP=%0d STATUS=0x%02x DECISION=0x%02x CAM_ENTRIES=%0d TRACE=",
               dbg_granted_count, dbg_denied_count, dbg_duplicate_count,
               dbg_status_reg, dbg_last_decision, dut.u_access_fsm.dup_entry_count);
        for (idx = 0; idx < trace_len; idx = idx + 1) begin
            if (idx > 0) $write(",");
            $write("%0d", trace_states[idx]);
        end
        $write("\n");

        $finish;
    end

endmodule
