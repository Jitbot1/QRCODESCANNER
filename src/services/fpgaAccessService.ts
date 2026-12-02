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

const API_BASE_STORAGE_KEY = 'shpe_fpga_api_base_url';

export function getFpgaApiBaseUrl(): string {
  try {
    const stored = typeof window !== 'undefined' ? window.localStorage.getItem(API_BASE_STORAGE_KEY) : '';
    if (stored && stored.trim()) {
      return stored.trim().replace(/\/+$/, '');
    }
  } catch {
    // ignore storage access issues
  }
  const envUrl = (import.meta.env.VITE_ACCESS_CONTROL_API_URL as string | undefined) || '';
  return envUrl.trim().replace(/\/+$/, '');
}

export function setFpgaApiBaseUrl(url: string): void {
  try {
    const clean = url.trim().replace(/\/+$/, '');
    if (clean) {
      window.localStorage.setItem(API_BASE_STORAGE_KEY, clean);
    } else {
      window.localStorage.removeItem(API_BASE_STORAGE_KEY);
    }
  } catch {
    // ignore storage access issues
  }
}

function buildApiUrl(endpoint: string): string {
  const base = getFpgaApiBaseUrl();
  return base ? `${base}${endpoint}` : endpoint;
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

export class FpgaBackendUnavailableError extends Error {
  readonly isBackendUnavailable = true;
  constructor(message: string) {
    super(message);
    this.name = 'FpgaBackendUnavailableError';
  }
}

async function fetchApi(input: string, init?: RequestInit): Promise<Response> {
  try {
    return await fetch(input, init);
  } catch (err) {
    throw new FpgaBackendUnavailableError(
      err instanceof Error ? err.message : 'Access-control backend unreachable'
    );
  }
}

async function parseJsonResponse<T extends Record<string, unknown>>(
  res: Response,
  endpoint: string
): Promise<T> {
  const rawText = await res.text();
  const trimmed = rawText.trim();

  if (res.status === 405 || res.status === 404 || res.status === 501) {
    throw new FpgaBackendUnavailableError(
      `Static frontend host does not run Express backend (${endpoint}, HTTP ${res.status}).`
    );
  }

  if (!trimmed) {
    throw new FpgaBackendUnavailableError(
      `Access-control API (${endpoint}) returned an empty response (HTTP ${res.status}).`
    );
  }

  if (/^<!doctype\s+html/i.test(trimmed) || /^<html/i.test(trimmed)) {
    throw new FpgaBackendUnavailableError(
      `Static SPA fallback returned HTML for ${endpoint}.`
    );
  }

  try {
    return JSON.parse(rawText) as T;
  } catch {
    const preview = trimmed.slice(0, 140).replace(/\s+/g, ' ');
    throw new Error(
      `Access-control API (${endpoint}) returned non-JSON response (HTTP ${res.status}): ${preview}`
    );
  }
}

export async function fetchFpgaStatus(): Promise<FpgaHardwareResponse> {
  const headers = await getAuthHeaders();
  const res = await fetchApi(buildApiUrl('/api/access-control/status'), { headers });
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
  const res = await fetchApi(buildApiUrl('/api/access-control/authorize'), {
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
  const res = await fetchApi(buildApiUrl('/api/access-control/override'), {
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
  const res = await fetchApi(buildApiUrl('/api/access-control/reset'), {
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
  const res = await fetch(buildApiUrl('/api/access-control/testbench'), {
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
