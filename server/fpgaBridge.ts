import { execFile } from 'child_process';
import fs from 'fs';
import path from 'path';
import { promisify } from 'util';

const execFileAsync = promisify(execFile);

const VERILOG_DIR = path.resolve(process.cwd(), 'hardware', 'verilog');
const BUILD_DIR = path.join(VERILOG_DIR, 'build');
const SIM_VVP_PATH = path.join(BUILD_DIR, 'fpga_sim.vvp');
const TB_VVP_PATH = path.join(BUILD_DIR, 'tb.vvp');
const STATE_FILE_PATH = path.join(BUILD_DIR, 'fpga_runtime.state');

const RTL_SOURCES = [
  'uart_rx.v',
  'uart_tx.v',
  'access_control_fsm.v',
  'fpga_access_top.v',
];

export type FpgaDecisionLabel =
  | 'GRANTED'
  | 'DENIED_MEMBERSHIP'
  | 'DENIED_DUPLICATE'
  | 'DENIED_INVALID_AUTH'
  | 'STATUS_OK'
  | 'RESET_OK'
  | 'OVERRIDE_OK'
  | 'ERR_CHECKSUM';

export interface FpgaHardwareResponse {
  decisionCode: number;
  decisionLabel: FpgaDecisionLabel;
  granted: boolean;
  duplicateBlocked: boolean;
  hardwareSignals: {
    lockUnlocked: boolean;
    ledGreen: boolean;
    ledRed: boolean;
    ledAmber: boolean;
    buzzerActive: boolean;
    buzzerPulses: number;
    buzzerPattern: 'none' | 'grant_chime' | 'duplicate_double_beep' | 'deny_alarm';
  };
  registers: {
    statusRegHex: string;
    grantedCount: number;
    deniedCount: number;
    duplicateCount: number;
    camEntries: number;
    lastDecisionHex: string;
  };
  uart: {
    txFrameHex: string;
    rxFrameHex: string;
    checksumValid: boolean;
    baudRate: number;
    transport: 'iverilog-uart' | 'physical-uart';
  };
  fsmTrace: string[];
  memberTagHex: string;
  timestamp: string;
}

const FSM_STATE_NAMES: Record<number, string> = {
  0: 'ST_IDLE',
  1: 'ST_RX_FRAME',
  2: 'ST_PARSE_CHECK',
  3: 'ST_DUP_SCAN',
  4: 'ST_AUTHORIZE',
  5: 'ST_ACTUATE',
  6: 'ST_TX_RESP',
  7: 'ST_RESET_MEM',
};

const DECISION_MAP: Record<number, FpgaDecisionLabel> = {
  0x01: 'GRANTED',
  0x02: 'DENIED_MEMBERSHIP',
  0x03: 'DENIED_DUPLICATE',
  0x04: 'DENIED_INVALID_AUTH',
  0x05: 'STATUS_OK',
  0x06: 'RESET_OK',
  0x07: 'OVERRIDE_OK',
  0xee: 'ERR_CHECKSUM',
};

// Serializes all hardware/simulation UART transactions to prevent state corruption
let hardwareQueue: Promise<unknown> = Promise.resolve();

function withHardwareLock<T>(task: () => Promise<T>): Promise<T> {
  const next = hardwareQueue.then(task, task);
  hardwareQueue = next.then(
    () => undefined,
    () => undefined
  );
  return next;
}

/**
 * Deterministic 32-bit FNV-1a hash mapping (eventScope + memberKey) to a 32-bit hardware tag
 * stored in the Verilog duplicate-admission CAM table.
 */
export function computeMemberHardwareTag(memberKey: string, eventScope = 'default'): number {
  const input = `${eventScope.trim().toLowerCase()}::${memberKey.trim().toLowerCase()}`;
  let hash = 0x811c9dc5;
  for (let i = 0; i < input.length; i++) {
    hash ^= input.charCodeAt(i);
    hash = Math.imul(hash, 0x01000193);
  }
  return hash >>> 0;
}

export function buildUartCommandFrame(params: {
  cmd: 0x01 | 0x02 | 0x03 | 0x04;
  memberTag: number;
  flags: number;
}): Uint8Array {
  const frame = new Uint8Array(8);
  frame[0] = 0xaa; // SOF
  frame[1] = params.cmd & 0xff;
  frame[2] = (params.memberTag >>> 24) & 0xff;
  frame[3] = (params.memberTag >>> 16) & 0xff;
  frame[4] = (params.memberTag >>> 8) & 0xff;
  frame[5] = params.memberTag & 0xff;
  frame[6] = params.flags & 0xff;
  frame[7] =
    (frame[1] ^ frame[2] ^ frame[3] ^ frame[4] ^ frame[5] ^ frame[6]) & 0xff;
  return frame;
}

function bytesToHex(bytes: Uint8Array): string {
  return Array.from(bytes)
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('')
    .toUpperCase();
}

function hexToBytes(hex: string): Uint8Array {
  const clean = hex.replace(/[^0-9a-fA-F]/g, '');
  const out = new Uint8Array(clean.length / 2);
  for (let i = 0; i < out.length; i++) {
    out[i] = parseInt(clean.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

export async function ensureVerilogBuilt(): Promise<void> {
  fs.mkdirSync(BUILD_DIR, { recursive: true });
  const sourcePaths = [
    ...RTL_SOURCES.map((f) => path.join(VERILOG_DIR, f)),
    path.join(VERILOG_DIR, 'sim_uart_host.v'),
  ];

  let needsCompile = !fs.existsSync(SIM_VVP_PATH);
  if (!needsCompile) {
    const simMtime = fs.statSync(SIM_VVP_PATH).mtimeMs;
    needsCompile = sourcePaths.some(
      (src) => fs.existsSync(src) && fs.statSync(src).mtimeMs > simMtime
    );
  }

  if (needsCompile) {
    await execFileAsync(
      'iverilog',
      ['-g2005', '-Wall', '-o', SIM_VVP_PATH, ...sourcePaths],
      { cwd: process.cwd(), timeout: 15000 }
    );
  }
}

export interface RawIverilogSimOutput {
  rxHex: string;
  lockUnlocked: boolean;
  ledGreen: boolean;
  ledRed: boolean;
  ledAmber: boolean;
  buzzerActive: boolean;
  buzzerPulses: number;
  statusRegHex?: string;
  grantedCount?: number;
  deniedCount?: number;
  duplicateCount?: number;
  camEntries: number;
  lastDecisionHex?: string;
  traceNums: string[];
}

export async function runIverilogUartSimulation(
  txHex: string
): Promise<RawIverilogSimOutput> {
  if (!/^[0-9a-fA-F]{16}$/.test(txHex)) {
    throw new Error('Invalid UART TX frame hex: expected 16 hex characters (8 bytes).');
  }

  await ensureVerilogBuilt();

  const { stdout } = await execFileAsync(
    'vvp',
    [
      SIM_VVP_PATH,
      `+TX_HEX=${txHex.toUpperCase()}`,
      `+STATE_IN=${STATE_FILE_PATH}`,
      `+STATE_OUT=${STATE_FILE_PATH}`,
    ],
    { cwd: process.cwd(), timeout: 10000 }
  );

  const line = stdout.trim().split('\n').pop() || '';
  const kv: Record<string, string> = {};
  for (const token of line.split(/\s+/)) {
    const eqIdx = token.indexOf('=');
    if (eqIdx > 0) {
      kv[token.slice(0, eqIdx)] = token.slice(eqIdx + 1);
    }
  }

  const rxHex = (kv.UART_RX_HEX || '0000000000000000').toUpperCase();
  const traceNums = (kv.TRACE || '')
    .split(',')
    .filter((s) => s.length > 0)
    .map((s) => FSM_STATE_NAMES[Number(s)] || `STATE_${s}`);

  return {
    rxHex,
    lockUnlocked: kv.LOCK === '1',
    ledGreen: kv.GREEN === '1',
    ledRed: kv.RED === '1',
    ledAmber: kv.AMBER === '1',
    buzzerActive: kv.BUZZER === '1',
    buzzerPulses: Number(kv.BUZZER_PULSES || 0),
    statusRegHex: kv.STATUS,
    grantedCount: kv.GRANTED !== undefined ? Number(kv.GRANTED) : undefined,
    deniedCount: kv.DENIED !== undefined ? Number(kv.DENIED) : undefined,
    duplicateCount: kv.DUP !== undefined ? Number(kv.DUP) : undefined,
    camEntries: Number(kv.CAM_ENTRIES || 0),
    lastDecisionHex: kv.DECISION,
    traceNums,
  };
}

async function transmitOverPhysicalUart(
  txFrame: Uint8Array,
  devicePath: string
): Promise<Uint8Array> {
  // Open UART character device (e.g. /dev/ttyUSB0 configured at 115200 8N1)
  const fd = fs.openSync(devicePath, 'r+');
  try {
    fs.writeSync(fd, txFrame);
    const rxBuf = Buffer.alloc(8);
    let totalRead = 0;
    const deadline = Date.now() + 2000;
    while (totalRead < 8 && Date.now() < deadline) {
      const n = fs.readSync(fd, rxBuf, totalRead, 8 - totalRead, null);
      if (n > 0) {
        totalRead += n;
      } else {
        await new Promise((r) => setTimeout(r, 10));
      }
    }
    if (totalRead < 8) {
      throw new Error(`Physical UART timeout reading response from ${devicePath}`);
    }
    return new Uint8Array(rxBuf);
  } finally {
    fs.closeSync(fd);
  }
}

async function transmitOverSimService(
  txHex: string,
  simUrl: string
): Promise<RawIverilogSimOutput> {
  const endpoint = `${simUrl.replace(/\/+$/, '')}/uart/transact`;
  const resp = await fetch(endpoint, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ txFrameHex: txHex }),
  });
  const raw = await resp.text();
  if (!raw.trim()) {
    throw new Error(
      `Local Verilog simulation service returned an empty response (HTTP ${resp.status}) at ${endpoint}`
    );
  }
  let data: { ok?: boolean; error?: string; simulation?: RawIverilogSimOutput };
  try {
    data = JSON.parse(raw) as { ok?: boolean; error?: string; simulation?: RawIverilogSimOutput };
  } catch {
    throw new Error(
      `Local Verilog simulation service returned invalid JSON (HTTP ${resp.status}) at ${endpoint}`
    );
  }
  if (!resp.ok || !data.ok || !data.simulation) {
    throw new Error(
      data.error || `Local Verilog simulation service error (${resp.status}) at ${endpoint}`
    );
  }
  return data.simulation;
}

async function executeUartTransaction(
  txFrame: Uint8Array,
  memberTagHex: string
): Promise<FpgaHardwareResponse> {
  return withHardwareLock(async () => {
    const txHex = bytesToHex(txFrame);
    const requestedTransport = (process.env.VERILOG_TRANSPORT || 'iverilog')
      .trim()
      .toLowerCase();
    const simServiceUrl = (process.env.VERILOG_SIM_URL || '').trim();
    const transportMode =
      requestedTransport === 'serial'
        ? 'physical-uart'
        : requestedTransport === 'sim-service' || Boolean(simServiceUrl)
        ? 'sim-service'
        : 'iverilog-uart';

    const baudRate = Number(process.env.FPGA_UART_BAUD || 115200);

    if (transportMode === 'physical-uart') {
      const devicePath = (process.env.FPGA_UART_DEVICE || '').trim();
      if (!devicePath) {
        throw new Error(
          'VERILOG_TRANSPORT=serial requires FPGA_UART_DEVICE (e.g. /dev/ttyUSB0). Leave VERILOG_TRANSPORT=iverilog (default) for Icarus Verilog simulation.'
        );
      }
      const rxFrame = await transmitOverPhysicalUart(txFrame, devicePath);
      const decisionCode = rxFrame[1];
      const statusReg = rxFrame[2];
      const grantedCount = (rxFrame[3] << 8) | rxFrame[4];
      const deniedCount = rxFrame[5];
      const duplicateCount = rxFrame[6];
      const expectedCsum =
        (rxFrame[1] ^
          rxFrame[2] ^
          rxFrame[3] ^
          rxFrame[4] ^
          rxFrame[5] ^
          rxFrame[6]) &
        0xff;
      const checksumValid = rxFrame[0] === 0x55 && rxFrame[7] === expectedCsum;
      const decisionLabel = DECISION_MAP[decisionCode] || 'DENIED_INVALID_AUTH';

      const lockUnlocked = Boolean((statusReg >> 3) & 1);
      const ledGreen = Boolean((statusReg >> 4) & 1);
      const ledRed = Boolean((statusReg >> 5) & 1);
      const ledAmber = Boolean((statusReg >> 6) & 1);
      const buzzerActive = Boolean((statusReg >> 7) & 1);

      return {
        decisionCode,
        decisionLabel,
        granted: decisionCode === 0x01 || decisionCode === 0x07,
        duplicateBlocked: decisionCode === 0x03,
        hardwareSignals: {
          lockUnlocked,
          ledGreen,
          ledRed,
          ledAmber,
          buzzerActive,
          buzzerPulses: buzzerActive ? (decisionCode === 0x03 ? 2 : 1) : 0,
          buzzerPattern: !buzzerActive
            ? 'none'
            : decisionCode === 0x01 || decisionCode === 0x07
            ? 'grant_chime'
            : decisionCode === 0x03
            ? 'duplicate_double_beep'
            : 'deny_alarm',
        },
        registers: {
          statusRegHex: `0x${statusReg.toString(16).padStart(2, '0').toUpperCase()}`,
          grantedCount,
          deniedCount,
          duplicateCount,
          camEntries: grantedCount,
          lastDecisionHex: `0x${decisionCode.toString(16).padStart(2, '0').toUpperCase()}`,
        },
        uart: {
          txFrameHex: txHex,
          rxFrameHex: bytesToHex(rxFrame),
          checksumValid,
          baudRate,
          transport: 'physical-uart',
        },
        fsmTrace: ['ST_RX_FRAME', 'ST_PARSE_CHECK', 'ST_AUTHORIZE', 'ST_ACTUATE', 'ST_TX_RESP', 'ST_IDLE'],
        memberTagHex,
        timestamp: new Date().toISOString(),
      };
    }

    // Icarus Verilog (iverilog / vvp) UART simulation execution (local or remote sim-service)
    const simResult =
      transportMode === 'sim-service'
        ? await transmitOverSimService(
            txHex,
            simServiceUrl || 'http://127.0.0.1:4001'
          )
        : await runIverilogUartSimulation(txHex);

    const rxHex = simResult.rxHex.toUpperCase();
    const rxBytes = hexToBytes(rxHex);
    const decisionCode = rxBytes[1] ?? 0x04;
    const statusReg = rxBytes[2] ?? 0;
    const grantedCount =
      rxBytes.length >= 5
        ? (rxBytes[3] << 8) | rxBytes[4]
        : Number(simResult.grantedCount || 0);
    const deniedCount =
      rxBytes.length >= 6 ? rxBytes[5] : Number(simResult.deniedCount || 0);
    const duplicateCount =
      rxBytes.length >= 7 ? rxBytes[6] : Number(simResult.duplicateCount || 0);
    const expectedCsum =
      rxBytes.length === 8
        ? (rxBytes[1] ^
            rxBytes[2] ^
            rxBytes[3] ^
            rxBytes[4] ^
            rxBytes[5] ^
            rxBytes[6]) &
          0xff
        : -1;
    const checksumValid = rxBytes.length === 8 && rxBytes[0] === 0x55 && rxBytes[7] === expectedCsum;
    const decisionLabel = DECISION_MAP[decisionCode] || 'DENIED_INVALID_AUTH';

    const lockUnlocked = simResult.lockUnlocked || Boolean((statusReg >> 3) & 1);
    const ledGreen = simResult.ledGreen || Boolean((statusReg >> 4) & 1);
    const ledRed = simResult.ledRed || Boolean((statusReg >> 5) & 1);
    const ledAmber = simResult.ledAmber || Boolean((statusReg >> 6) & 1);
    const buzzerActive = simResult.buzzerActive || Boolean((statusReg >> 7) & 1);
    const buzzerPulses = simResult.buzzerPulses;

    return {
      decisionCode,
      decisionLabel,
      granted: decisionCode === 0x01 || decisionCode === 0x07,
      duplicateBlocked: decisionCode === 0x03,
      hardwareSignals: {
        lockUnlocked,
        ledGreen,
        ledRed,
        ledAmber,
        buzzerActive,
        buzzerPulses,
        buzzerPattern: !buzzerActive
          ? 'none'
          : decisionCode === 0x01 || decisionCode === 0x07
          ? 'grant_chime'
          : decisionCode === 0x03
          ? 'duplicate_double_beep'
          : 'deny_alarm',
      },
      registers: {
        statusRegHex:
          simResult.statusRegHex ||
          `0x${statusReg.toString(16).padStart(2, '0').toUpperCase()}`,
        grantedCount,
        deniedCount,
        duplicateCount,
        camEntries: simResult.camEntries,
        lastDecisionHex:
          simResult.lastDecisionHex ||
          `0x${decisionCode.toString(16).padStart(2, '0').toUpperCase()}`,
      },
      uart: {
        txFrameHex: txHex,
        rxFrameHex: rxHex,
        checksumValid,
        baudRate,
        transport: 'iverilog-uart',
      },
      fsmTrace: simResult.traceNums,
      memberTagHex,
      timestamp: new Date().toISOString(),
    };
  });
}

export async function authorizeAdmissionWithVerilog(params: {
  memberKey: string;
  eventScope?: string;
  backendAuthValid: boolean;
  isDuePayingMember: boolean;
  isNetIdVerified: boolean;
  officerOverride?: boolean;
  eventActive?: boolean;
}): Promise<FpgaHardwareResponse> {
  const memberTag = computeMemberHardwareTag(
    params.memberKey,
    params.eventScope || 'default'
  );
  const flags =
    (params.backendAuthValid ? 1 << 0 : 0) |
    (params.isDuePayingMember ? 1 << 1 : 0) |
    (params.isNetIdVerified ? 1 << 2 : 0) |
    (params.officerOverride ? 1 << 3 : 0) |
    (params.eventActive !== false ? 1 << 4 : 0);

  const txFrame = buildUartCommandFrame({
    cmd: 0x01,
    memberTag,
    flags,
  });

  return executeUartTransaction(
    txFrame,
    `0x${memberTag.toString(16).padStart(8, '0').toUpperCase()}`
  );
}

export async function queryFpgaControllerStatus(): Promise<FpgaHardwareResponse> {
  const txFrame = buildUartCommandFrame({
    cmd: 0x02,
    memberTag: 0,
    flags: 0,
  });
  return executeUartTransaction(txFrame, '0x00000000');
}

export async function resetFpgaControllerSession(): Promise<FpgaHardwareResponse> {
  const txFrame = buildUartCommandFrame({
    cmd: 0x03,
    memberTag: 0,
    flags: 0,
  });
  return executeUartTransaction(txFrame, '0x00000000');
}

export async function triggerOfficerDoorOverride(): Promise<FpgaHardwareResponse> {
  const txFrame = buildUartCommandFrame({
    cmd: 0x04,
    memberTag: 0,
    flags: 1 << 3,
  });
  return executeUartTransaction(txFrame, '0x00000000');
}

export async function runVerilogSelfTestbench(): Promise<{
  success: boolean;
  passed: number;
  failed: number;
  output: string;
}> {
  const simServiceUrl = (process.env.VERILOG_SIM_URL || '').trim();
  const requestedTransport = (process.env.VERILOG_TRANSPORT || 'iverilog')
    .trim()
    .toLowerCase();

  if (simServiceUrl || requestedTransport === 'sim-service') {
    const endpoint = `${(simServiceUrl || 'http://127.0.0.1:4001').replace(/\/+$/, '')}/testbench`;
    const resp = await fetch(endpoint, { method: 'POST' });
    const raw = await resp.text();
    if (!raw.trim()) {
      throw new Error(`Simulation service testbench returned empty response (${resp.status})`);
    }
    const data = JSON.parse(raw) as {
      success?: boolean;
      passed?: number;
      failed?: number;
      output?: string;
      error?: string;
    };
    if (!resp.ok) {
      throw new Error(data.error || `Simulation service testbench error (${resp.status})`);
    }
    return {
      success: Boolean(data.success),
      passed: Number(data.passed || 0),
      failed: Number(data.failed || 0),
      output: String(data.output || ''),
    };
  }

  fs.mkdirSync(BUILD_DIR, { recursive: true });
  await execFileAsync(
    'iverilog',
    [
      '-g2005',
      '-Wall',
      '-o',
      TB_VVP_PATH,
      ...RTL_SOURCES.map((f) => path.join(VERILOG_DIR, f)),
      path.join(VERILOG_DIR, 'tb_access_control.v'),
    ],
    { cwd: process.cwd(), timeout: 15000 }
  );

  const { stdout } = await execFileAsync('vvp', [TB_VVP_PATH], {
    cwd: process.cwd(),
    timeout: 15000,
  });

  const match = stdout.match(/TEST SUMMARY:\s*(\d+)\s+PASSED,\s*(\d+)\s+FAILED/i);
  const passed = match ? Number(match[1]) : 0;
  const failed = match ? Number(match[2]) : 0;

  return {
    success: failed === 0 && passed > 0,
    passed,
    failed,
    output: stdout,
  };
}
