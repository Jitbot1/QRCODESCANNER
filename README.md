# SHPE Texas State University — Portal & FPGA Verilog Access-Control System

Full-stack web portal for the SHPE Texas State University chapter featuring Firebase Authentication & Firestore, QR-code event check-in (`html5-qrcode` / `qrcode.react`), NetID OTP verification (EmailJS + Firestore), and an FPGA Verilog hardware access-control controller bridged over UART.

---

## Architecture Overview

1. **React Frontend (`src/`)**
   - Webcam QR scanning (`AdminScanner.tsx`), QR pass generation (`ProfileDashboard.tsx`), membership & merit tracking (`Merits.tsx`, `MembershipDuesPage.tsx`), and NetID OTP verification (`otpVerificationService.ts` using EmailJS + Firestore).
   - `FpgaControllerPanel.tsx` displays live hardware registers, electronic lock/LED/buzzer states, UART TX/RX frames, FSM state transitions, and officer hardware controls.

2. **Express + Vite Backend (`server.ts` & `server/fpgaBridge.ts`)**
   - Verifies Firebase ID tokens and chapter membership/admin privileges.
   - Maps `(eventScope, memberKey)` to a deterministic 32-bit FNV-1a hardware tag (`MEMBER_TAG`) and packs an **8-byte 8N1 UART command frame** with XOR checksum.
   - Dispatches the UART frame over either:
     - **Default (`VERILOG_TRANSPORT=iverilog`)**: Icarus Verilog (`iverilog` + `vvp`) UART co-simulation (`sim_uart_host.v`). **No physical FPGA board or `FPGA_UART_DEVICE` required.**
     - **Hardware (`VERILOG_TRANSPORT=serial`)**: Physical USB-UART serial device (`FPGA_UART_DEVICE`, e.g., `/dev/ttyUSB0`).

3. **Verilog RTL Controller (`hardware/verilog/`)**
   - `uart_rx.v` / `uart_tx.v`: 8N1 serial receiver & transmitter.
   - `access_control_fsm.v`: 8-state FSM (`ST_IDLE` -> `ST_RX_FRAME` -> `ST_PARSE_CHECK` -> `ST_DUP_SCAN` -> `ST_AUTHORIZE` -> `ST_ACTUATE` -> `ST_TX_RESP`), 128-entry duplicate-admission CAM table, admission/denial/duplicate counters, `status_reg`, and actuator waveform generator (`lock_unlock`, `led_green`, `led_red`, `led_amber`, `buzzer_out`).
   - `fpga_access_top.v`: Top-level synthesizable FPGA pin wrapper.
   - `sim_uart_host.v`: Icarus Verilog simulation harness that bit-bangs the 8N1 serial stream into `fpga_access_top.uart_rx_pin`, persists registers & CAM entries between backend requests (`hardware/verilog/build/fpga_runtime.state`), and decodes the response from `fpga_access_top.uart_tx_pin`.

---

## How Express Communicates with the Verilog Simulation

1. A frontend scan or officer action calls `/api/access-control/authorize`, `/api/access-control/status`, `/api/access-control/override`, or `/api/access-control/reset`.
2. `server/fpgaBridge.ts` acquires an in-process mutex (`withHardwareLock`), ensures `hardware/verilog/build/fpga_sim.vvp` is compiled with `iverilog`, and builds the 8-byte UART TX frame (e.g., `0xAA CMD TAG[31:0] FLAGS CSUM`).
3. Express invokes `vvp` via `execFile` on `fpga_sim.vvp` with:
   - `+TX_HEX=<16 hex chars>`
   - `+STATE_IN=hardware/verilog/build/fpga_runtime.state`
   - `+STATE_OUT=hardware/verilog/build/fpga_runtime.state`
4. `sim_uart_host.v` restores FPGA CAM/counter state, bit-bangs the 8 bytes into `fpga_access_top.uart_rx_pin`, lets the Verilog FSM execute and drive `lock_relay`/`led_*`/`buzzer_out`, reads the 8-byte response off `uart_tx_pin`, saves updated state, and prints structured telemetry back to Express.

---

## Running Locally (Without Physical FPGA Hardware)

### 1. Prerequisites
- **Node.js** `>= 20` (tested on Node 22)
- **Icarus Verilog** (`iverilog` and `vvp` on your `PATH`):
  - **Ubuntu / Debian**: `sudo apt-get update && sudo apt-get install -y iverilog`
  - **macOS (Homebrew)**: `brew install icarus-verilog`
  - **Windows**: Install Icarus Verilog and ensure its `bin` folder is in `PATH`.

### 2. Install & Configure
```bash
npm install
cp .env.example .env   # Optional; defaults already use VERILOG_TRANSPORT=iverilog
```
> Note: `FPGA_UART_DEVICE` and `RESEND_API_KEY` are **not** required for local development. Firebase and EmailJS OTP work as configured.

### 3. Run the Verilog Testbenches (Optional Sanity Check)
```bash
npm run verilog:test
npm run verilog:test:src
```
Expected summaries:
- `npm run verilog:test`: `TEST SUMMARY: 54 PASSED, 0 FAILED`
- `npm run verilog:test:src`: `TEST SUMMARY: 111 PASSED, 0 FAILED`

> **Duplicate-Prevention CAM Capacity & Persistence:** `access_control_fsm.v` tracks admitted 32-bit FNV-1a `(eventScope, memberKey)` tags in a fixed **128-entry CAM** (`MAX_MEMBERS = 128`). Between Express requests and server restarts, `sim_uart_host.v` saves and reloads all 128 CAM slots and counters via `hardware/verilog/build/fpga_runtime.state`. Once 128 unique admissions are stored, new distinct tags are still granted if eligible, but additional CAM slots cannot be recorded until an admin triggers `POST /api/access-control/reset` (`CMD_RESET_SESSION`).

### 4. Start the Full-Stack Dev Server (Option A — Direct Simulation)
```bash
npm run dev
```
Open `http://localhost:3000` in your browser. Express executes `iverilog`/`vvp` directly on your machine.

### 5. Optional: Run Standalone Local Simulation Service (Option B — Separate Process)
If you prefer running the Verilog simulator as an independent local daemon on your MacBook:
1. Terminal 1 — Start the Verilog simulation service (`http://127.0.0.1:4001`):
   ```bash
   npm run sim:service
   ```
2. Terminal 2 — Point Express at the simulation service and start the web app:
   ```bash
   VERILOG_SIM_URL=http://127.0.0.1:4001 npm run dev
   ```

### 6. Production Build & Run
```bash
npm run build
npm start
```

---

## Switching to a Physical FPGA Board Later

When you synthesize and flash `hardware/verilog/fpga_access_top.v` onto an FPGA board connected over USB-UART:

1. Configure your board serial device at `115200` baud `8N1` raw mode:
   - Linux: `stty -F /dev/ttyUSB0 115200 raw -echo`
   - macOS: `stty -f /dev/cu.usbserial-* 115200 raw -echo`
2. Set environment variables (e.g., in `.env`):
   ```env
   VERILOG_TRANSPORT=serial
   FPGA_UART_DEVICE=/dev/ttyUSB0
   FPGA_UART_BAUD=115200
   ```
3. Restart `npm run dev` or `npm start`. `server/fpgaBridge.ts` will route the exact same 8-byte UART frames to your physical FPGA board without changing any frontend or Verilog FSM logic. See `hardware/verilog/UART_PROTOCOL.md` for full frame & pinout details.
