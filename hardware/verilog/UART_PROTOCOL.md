# FPGA Access-Control Controller — UART Hardware Interface Specification

## 1. Architecture Overview

The SHPE Texas State Access-Control System separates high-level perception/cloud workflows from deterministic hardware access-control logic:

- **React Dashboard (`AdminScanner`, `AdminHub`, `CheckInPage`, `ProfileDashboard`)**: Webcam video capture, QR decoding (`html5-qrcode`), QR generation (`qrcode.react`), real-time Firestore status sync, and NetID OTP verification UI.
- **Node.js Backend (`server.ts` + `server/fpgaBridge.ts`)**: Firebase ID token & membership verification, UART packet framing/checksum validation, and hardware transport (`iverilog`/`vvp` simulation or physical USB-UART serial device).
- **Verilog FPGA Controller (`hardware/verilog/`)**:
  - `uart_rx.v`: 8N1 serial receiver (`115200` baud @ `50 MHz` default, `CLKS_PER_BIT = 434`).
  - `uart_tx.v`: 8N1 serial transmitter.
  - `access_control_fsm.v`: Core Finite State Machine (FSM), duplicate-admission Content-Addressable Memory (CAM) table (`128` entries), admission/denial/duplicate counters, status register, and physical actuator pulse generator.
  - `fpga_access_top.v`: Top-level FPGA pinout wrapper.

---

## 2. UART Serial Parameters

| Parameter | Value |
|---|---|
| Baud Rate | `115200 bps` |
| Data Bits | `8` (LSB first) |
| Parity | `None` |
| Stop Bits | `1` |
| Frame Format | Fixed 8-byte binary packet (`8N1`) |
| Integrity Check | Byte 7 = XOR of Bytes 1..6 |

---

## 3. Host -> FPGA Command Frame (8 Bytes)

| Byte | Field | Description |
|---|---|---|
| `0` | `SOF` | Start of Frame (`0xAA`) |
| `1` | `CMD` | `0x01` = Auth & Admit, `0x02` = Status Query, `0x03` = Reset Session, `0x04` = Officer Door Override |
| `2..5` | `MEMBER_TAG[31:0]` | Big-endian 32-bit FNV-1a tag derived from student UID/NetID for hardware duplicate CAM lookup |
| `6` | `AUTH_FLAGS[7:0]` | Bit 0: `backend_auth_valid`, Bit 1: `is_due_paying_member`, Bit 2: `is_netid_verified`, Bit 3: `officer_override`, Bit 4: `event_active` |
| `7` | `CHECKSUM` | `Byte[1] ^ Byte[2] ^ Byte[3] ^ Byte[4] ^ Byte[5] ^ Byte[6]` |

---

## 4. FPGA -> Host Response Frame (8 Bytes)

| Byte | Field | Description |
|---|---|---|
| `0` | `SOF` | Response Start of Frame (`0x55`) |
| `1` | `DECISION` | `0x01` Granted, `0x02` Denied (Unpaid Membership), `0x03` Denied (Duplicate Admission), `0x04` Denied (Invalid Auth/Event), `0x05` Status OK, `0x06` Reset OK, `0x07` Override OK, `0xEE` UART Checksum Error |
| `2` | `STATUS_REG` | `[2:0]` FSM state, `[3]` `lock_unlock`, `[4]` `led_green`, `[5]` `led_red`, `[6]` `led_amber`, `[7]` `buzzer_out` |
| `3..4` | `GRANTED_CNT[15:0]` | Big-endian 16-bit admitted member count |
| `5` | `DENIED_CNT[7:0]` | 8-bit saturating denied count |
| `6` | `DUPLICATE_CNT[7:0]` | 8-bit saturating duplicate admissions blocked count |
| `7` | `CHECKSUM` | `Byte[1] ^ Byte[2] ^ Byte[3] ^ Byte[4] ^ Byte[5] ^ Byte[6]` |

---

## 5. Finite State Machine (FSM) States

| State | Code | Behavior |
|---|---|---|
| `ST_IDLE` | `0` | Waits for `0xAA` SOF on UART RX; keeps `lock_unlock = 0`, `buzzer_out = 0`. |
| `ST_RX_FRAME` | `1` | Receives remaining 7 bytes of command packet. |
| `ST_PARSE_CHECK` | `2` | Verifies XOR checksum and routes `CMD_AUTH_CHECK`, `CMD_STATUS_QUERY`, `CMD_RESET_SESSION`, or `CMD_DOOR_OVERRIDE`. |
| `ST_DUP_SCAN` | `3` | Sequentially searches hardware `dup_table_tag[0..MAX_MEMBERS-1]` CAM for `MEMBER_TAG`. |
| `ST_AUTHORIZE` | `4` | Evaluates backend auth flags, membership flag, and duplicate flag; updates counters and CAM. |
| `ST_ACTUATE` | `5` | Drives `lock_relay`, `led_green`, `led_red`, `led_amber`, and `buzzer_out` pulse waveform; updates `status_reg`. |
| `ST_TX_RESP` | `6` | Streams 8-byte response frame via `uart_tx`. |
| `ST_RESET_MEM` | `7` | Clears hardware duplicate CAM and resets all admission/denial counters. |

---

## 6. Physical FPGA Integration & Pinout

When deploying `fpga_access_top.v` to a physical FPGA board (e.g., Xilinx Artix-7 Basys3, Lattice iCE40, or Intel MAX 10):

1. Set `CLKS_PER_BIT = CLK_FREQ_HZ / 115200` (e.g., `434` for 50 MHz, `868` for 100 MHz) and `ACTUATE_CYCLES = CLK_FREQ_HZ * 3` for a 3-second door strike unlock pulse.
2. Connect physical pins in your board constraints file (`.xdc` / `.pcf` / `.qsf`):
   - `clk`: On-board oscillator
   - `rst_n`: Active-low reset push-button
   - `uart_rx_pin` / `uart_tx_pin`: On-board USB-UART bridge (`/dev/ttyUSB0` or `/dev/ttyACM0`)
   - `lock_relay`: MOSFET / opto-isolated relay driver for 12V electronic door strike
   - `led_green`, `led_red`, `led_amber`: Status LEDs
   - `buzzer_out`: Piezo buzzer / transistor driver
3. Configure environment variables on the host server:
   ```env
   VERILOG_TRANSPORT=serial
   FPGA_UART_DEVICE=/dev/ttyUSB0
   FPGA_UART_BAUD=115200
   ```
4. Run Icarus Verilog simulation testbench anytime with:
   ```bash
   iverilog -g2005 -o hardware/verilog/build/tb.vvp hardware/verilog/uart_rx.v hardware/verilog/uart_tx.v hardware/verilog/access_control_fsm.v hardware/verilog/fpga_access_top.v hardware/verilog/tb_access_control.v
   vvp hardware/verilog/build/tb.vvp
   ```
