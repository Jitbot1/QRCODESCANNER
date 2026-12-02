import { auth } from '../firebase';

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

async function getAuthHeaders(): Promise<Record<string, string>> {
  const headers: Record<string, string> = {
    'Content-Type': 'application/json',
  };
  try {
    if (auth.currentUser) {
      const token = await auth.currentUser.getIdToken();
      headers.Authorization = `Bearer ${token}`;
    }
  } catch {
    // Proceed without token if unavailable
  }
  return headers;
}

async function parseJsonResponse<T extends Record<string, unknown>>(
  res: Response,
  endpoint: string
): Promise<T> {
  const rawText = await res.text();
  if (!rawText || !rawText.trim()) {
    throw new Error(
      `Access-control API (${endpoint}) returned an empty response (HTTP ${res.status}${res.statusText ? ` ${res.statusText}` : ''}). Ensure the backend server is running.`
    );
  }
  try {
    return JSON.parse(rawText) as T;
  } catch {
    const preview = rawText.trim().slice(0, 140).replace(/\s+/g, ' ');
    throw new Error(
      `Access-control API (${endpoint}) returned non-JSON response (HTTP ${res.status}): ${preview}`
    );
  }
}

export async function fetchFpgaStatus(): Promise<FpgaHardwareResponse> {
  const headers = await getAuthHeaders();
  const res = await fetch('/api/access-control/status', { headers });
  const data = await parseJsonResponse<{
    ok?: boolean;
    error?: string;
    hardware?: FpgaHardwareResponse;
  }>(res, '/api/access-control/status');
  if (!res.ok || !data.ok || !data.hardware) {
    throw new Error(data.error || 'Failed to read FPGA controller status');
  }
  return data.hardware;
}

export async function authorizeWithFpgaController(params: {
  memberKey: string;
  eventScope?: string;
  eventId?: string;
  eventTitle?: string;
  backendAuthValid: boolean;
  isDuePayingMember: boolean;
  isNetIdVerified: boolean;
  officerOverride?: boolean;
  eventActive?: boolean;
}): Promise<FpgaHardwareResponse> {
  const headers = await getAuthHeaders();
  const res = await fetch('/api/access-control/authorize', {
    method: 'POST',
    headers,
    body: JSON.stringify(params),
  });
  const data = await parseJsonResponse<{
    ok?: boolean;
    error?: string;
    hardware?: FpgaHardwareResponse;
  }>(res, '/api/access-control/authorize');
  if (!res.ok || !data.ok || !data.hardware) {
    throw new Error(data.error || 'FPGA authorization request failed');
  }
  return data.hardware;
}

export async function triggerFpgaDoorOverride(): Promise<FpgaHardwareResponse> {
  const headers = await getAuthHeaders();
  const res = await fetch('/api/access-control/override', {
    method: 'POST',
    headers,
  });
  const data = await parseJsonResponse<{
    ok?: boolean;
    error?: string;
    hardware?: FpgaHardwareResponse;
  }>(res, '/api/access-control/override');
  if (!res.ok || !data.ok || !data.hardware) {
    throw new Error(data.error || 'FPGA door override failed');
  }
  return data.hardware;
}

export async function resetFpgaSession(): Promise<FpgaHardwareResponse> {
  const headers = await getAuthHeaders();
  const res = await fetch('/api/access-control/reset', {
    method: 'POST',
    headers,
  });
  const data = await parseJsonResponse<{
    ok?: boolean;
    error?: string;
    hardware?: FpgaHardwareResponse;
  }>(res, '/api/access-control/reset');
  if (!res.ok || !data.ok || !data.hardware) {
    throw new Error(data.error || 'FPGA session reset failed');
  }
  return data.hardware;
}

export async function runFpgaVerilogTestbench(): Promise<{
  success: boolean;
  passed: number;
  failed: number;
  output: string;
}> {
  const headers = await getAuthHeaders();
  const res = await fetch('/api/access-control/testbench', {
    method: 'POST',
    headers,
  });
  const data = await parseJsonResponse<{
    ok?: boolean;
    error?: string;
    success?: boolean;
    passed?: number;
    failed?: number;
    output?: string;
  }>(res, '/api/access-control/testbench');
  if (!res.ok) {
    throw new Error(data.error || 'Failed to execute Verilog testbench');
  }
  return {
    success: Boolean(data.success),
    passed: Number(data.passed || 0),
    failed: Number(data.failed || 0),
    output: String(data.output || ''),
  };
}
