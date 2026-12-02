import React, { useEffect, useState, useCallback } from 'react';
import {
  Cpu,
  Lock,
  Unlock,
  Volume2,
  VolumeX,
  RefreshCw,
  RotateCcw,
  KeyRound,
  Terminal,
  CheckCircle2,
  AlertTriangle,
} from 'lucide-react';
import {
  FpgaHardwareResponse,
  fetchFpgaStatus,
  resetFpgaSession,
  triggerFpgaDoorOverride,
  runFpgaVerilogTestbench,
  getFpgaApiBaseUrl,
  setFpgaApiBaseUrl,
} from '../services/fpgaAccessService';

interface FpgaControllerPanelProps {
  latestHardware?: FpgaHardwareResponse | null;
  canControlHardware?: boolean;
  compact?: boolean;
}

export const FpgaControllerPanel: React.FC<FpgaControllerPanelProps> = ({
  latestHardware,
  canControlHardware = false,
  compact = false,
}) => {
  const [hardware, setHardware] = useState<FpgaHardwareResponse | null>(
    latestHardware || null
  );
  const [isBusy, setIsBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [testbenchResult, setTestbenchResult] = useState<{
    success: boolean;
    passed: number;
    failed: number;
    output: string;
  } | null>(null);
  const [backendUrlInput, setBackendUrlInput] = useState(() => getFpgaApiBaseUrl());
  const [showBackendConfig, setShowBackendConfig] = useState(() => Boolean(getFpgaApiBaseUrl()));

  useEffect(() => {
    if (latestHardware) {
      setHardware(latestHardware);
    }
  }, [latestHardware]);

  const refreshStatus = useCallback(async () => {
    try {
      setError(null);
      const status = await fetchFpgaStatus();
      setHardware(status);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to reach FPGA controller');
    }
  }, []);

  useEffect(() => {
    if (!latestHardware) {
      refreshStatus();
    }
  }, [latestHardware, refreshStatus]);

  const handleOverride = async () => {
    setIsBusy(true);
    setError(null);
    try {
      const res = await triggerFpgaDoorOverride();
      setHardware(res);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Override failed');
    } finally {
      setIsBusy(false);
    }
  };

  const handleReset = async () => {
    setIsBusy(true);
    setError(null);
    try {
      const res = await resetFpgaSession();
      setHardware(res);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Session reset failed');
    } finally {
      setIsBusy(false);
    }
  };

  const handleRunTestbench = async () => {
    setIsBusy(true);
    setError(null);
    try {
      const res = await runFpgaVerilogTestbench();
      setTestbenchResult(res);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Testbench run failed');
    } finally {
      setIsBusy(false);
    }
  };

  const signals = hardware?.hardwareSignals;
  const regs = hardware?.registers;
  const uart = hardware?.uart;

  return (
    <div className="bg-gray-950 text-white rounded-3xl border-2 border-gray-800 p-5 sm:p-6 space-y-4 shadow-xl">
      {/* Header */}
      <div className="flex flex-wrap items-center justify-between gap-3 border-b border-gray-800 pb-3">
        <div className="flex items-center space-x-2.5">
          <div className="p-2 bg-[#501214] text-[#C4A47C] rounded-xl border border-[#C4A47C]/40">
            <Cpu className="w-5 h-5" />
          </div>
          <div>
            <div className="flex flex-wrap items-center gap-2">
              <h3 className="text-sm font-black tracking-wide text-white">
                {uart?.transport === 'physical-uart'
                  ? 'FPGA Verilog Access-Control Controller'
                  : 'Verilog Access-Control Controller (Icarus Verilog Simulation)'}
              </h3>
              <span className="px-2 py-0.5 text-[10px] font-mono font-bold rounded-md bg-emerald-950 text-emerald-300 border border-emerald-700/60">
                {uart?.transport === 'physical-uart'
                  ? 'USB-UART Physical HW'
                  : 'Icarus Verilog Sim • UART 8N1 (No Physical FPGA)'}
              </span>
            </div>
            <p className="text-[11px] text-gray-400">
              {uart?.transport === 'physical-uart'
                ? 'Physical Hardware FSM (access_control_fsm.v) • 115200 baud • Duplicate CAM & Lock/LED/Buzzer Driver'
                : 'Simulated RTL FSM (access_control_fsm.v via iverilog/vvp) • 115200 baud UART • 128-Entry CAM & Simulated Actuators'}
            </p>
          </div>
        </div>

        <button
          type="button"
          onClick={refreshStatus}
          disabled={isBusy}
          className="px-3 py-1.5 bg-gray-900 hover:bg-gray-800 border border-gray-700 rounded-xl text-[11px] font-bold text-gray-200 flex items-center space-x-1.5 transition-colors disabled:opacity-50"
        >
          <RefreshCw className={`w-3.5 h-3.5 ${isBusy ? 'animate-spin' : ''}`} />
          <span>Query Registers</span>
        </button>
      </div>

      {error && (
        <div className="p-3 bg-red-950/80 border border-red-700 text-red-200 rounded-xl text-xs space-y-2">
          <div className="flex items-start space-x-2">
            <AlertTriangle className="w-4 h-4 shrink-0 text-red-400 mt-0.5" />
            <span>{error}</span>
          </div>
          {canControlHardware && !showBackendConfig && (
            <button
              type="button"
              onClick={() => setShowBackendConfig(true)}
              className="text-[11px] font-bold underline text-amber-300 hover:text-amber-200"
            >
              Configure Controller Backend URL (e.g. http://localhost:3000)
            </button>
          )}
        </div>
      )}

      {canControlHardware && showBackendConfig && (
        <div className="p-3 bg-gray-900 border border-gray-700 rounded-xl space-y-2">
          <div className="flex items-center justify-between text-[11px]">
            <span className="font-bold text-gray-200">
              Controller Backend URL (leave blank for same-origin /api)
            </span>
            <button
              type="button"
              onClick={() => setShowBackendConfig(false)}
              className="text-gray-400 hover:text-white"
            >
              Hide
            </button>
          </div>
          <div className="flex flex-wrap gap-2">
            <input
              type="url"
              placeholder="http://localhost:3000"
              value={backendUrlInput}
              onChange={(e) => setBackendUrlInput(e.target.value)}
              className="flex-1 min-w-[200px] px-3 py-1.5 bg-black border border-gray-700 rounded-lg text-xs font-mono text-white"
            />
            <button
              type="button"
              onClick={() => {
                setFpgaApiBaseUrl(backendUrlInput);
                void refreshStatus();
              }}
              className="px-3 py-1.5 bg-[#501214] hover:bg-[#6a1a1d] text-white rounded-lg text-xs font-bold"
            >
              Connect
            </button>
            {getFpgaApiBaseUrl() && (
              <button
                type="button"
                onClick={() => {
                  setBackendUrlInput('');
                  setFpgaApiBaseUrl('');
                  void refreshStatus();
                }}
                className="px-3 py-1.5 bg-gray-800 hover:bg-gray-700 text-gray-200 rounded-lg text-xs font-bold"
              >
                Use Same-Origin
              </button>
            )}
          </div>
        </div>
      )}

      {/* Hardware Actuator Outputs: Electronic Lock, Physical LEDs, Buzzer */}
      <div className="grid grid-cols-1 sm:grid-cols-3 gap-3">
        {/* Electronic Door Lock */}
        <div
          className={`p-3.5 rounded-2xl border flex items-center justify-between ${
            signals?.lockUnlocked
              ? 'bg-emerald-950/70 border-emerald-500/70 text-emerald-200'
              : 'bg-gray-900 border-gray-800 text-gray-300'
          }`}
        >
          <div>
            <span className="text-[10px] uppercase font-bold tracking-wider text-gray-400 block">
              {uart?.transport === 'physical-uart' ? 'Electronic Lock' : 'Simulated Lock'} (`lock_relay`)
            </span>
            <span className="text-sm font-black font-mono">
              {signals?.lockUnlocked ? 'UNLOCKED (PULSE)' : 'LOCKED'}
            </span>
          </div>
          {signals?.lockUnlocked ? (
            <Unlock className="w-6 h-6 text-emerald-400" />
          ) : (
            <Lock className="w-6 h-6 text-gray-500" />
          )}
        </div>

        {/* Status LEDs */}
        <div className="p-3.5 rounded-2xl bg-gray-900 border border-gray-800 flex flex-col justify-between space-y-2">
          <span className="text-[10px] uppercase font-bold tracking-wider text-gray-400">
            {uart?.transport === 'physical-uart' ? 'Status LEDs' : 'Simulated LEDs'} (`led_g / a / r`)
          </span>
          <div className="flex items-center space-x-4">
            <div className="flex items-center space-x-1.5">
              <span
                className={`w-3.5 h-3.5 rounded-full border ${
                  signals?.ledGreen
                    ? 'bg-emerald-400 border-emerald-200 shadow-[0_0_10px_#34d399]'
                    : 'bg-gray-800 border-gray-700'
                }`}
              />
              <span className="text-[11px] font-mono text-gray-300">GRN</span>
            </div>
            <div className="flex items-center space-x-1.5">
              <span
                className={`w-3.5 h-3.5 rounded-full border ${
                  signals?.ledAmber
                    ? 'bg-amber-400 border-amber-200 shadow-[0_0_10px_#fbbf24]'
                    : 'bg-gray-800 border-gray-700'
                }`}
              />
              <span className="text-[11px] font-mono text-gray-300">AMB</span>
            </div>
            <div className="flex items-center space-x-1.5">
              <span
                className={`w-3.5 h-3.5 rounded-full border ${
                  signals?.ledRed
                    ? 'bg-red-500 border-red-300 shadow-[0_0_10px_#ef4444]'
                    : 'bg-gray-800 border-gray-700'
                }`}
              />
              <span className="text-[11px] font-mono text-gray-300">RED</span>
            </div>
          </div>
        </div>

        {/* Piezo Buzzer */}
        <div
          className={`p-3.5 rounded-2xl border flex items-center justify-between ${
            signals?.buzzerActive
              ? 'bg-amber-950/60 border-amber-500/60 text-amber-200'
              : 'bg-gray-900 border-gray-800 text-gray-300'
          }`}
        >
          <div>
            <span className="text-[10px] uppercase font-bold tracking-wider text-gray-400 block">
              {uart?.transport === 'physical-uart' ? 'Piezo Buzzer' : 'Simulated Buzzer'} (`buzzer_out`)
            </span>
            <span className="text-xs font-black font-mono uppercase">
              {signals?.buzzerPattern && signals.buzzerPattern !== 'none'
                ? `${signals.buzzerPattern.replace(/_/g, ' ')} (${signals.buzzerPulses}x)`
                : 'SILENT / IDLE'}
            </span>
          </div>
          {signals?.buzzerActive ? (
            <Volume2 className="w-5 h-5 text-amber-400" />
          ) : (
            <VolumeX className="w-5 h-5 text-gray-500" />
          )}
        </div>
      </div>

      {/* Hardware Counters & Status Registers */}
      <div className="grid grid-cols-2 sm:grid-cols-5 gap-2.5">
        <div className="p-3 bg-gray-900 rounded-xl border border-gray-800">
          <span className="text-[10px] text-gray-400 font-bold uppercase block">Granted Reg</span>
          <span className="text-lg font-black font-mono text-emerald-400">
            {regs?.grantedCount ?? 0}
          </span>
        </div>
        <div className="p-3 bg-gray-900 rounded-xl border border-gray-800">
          <span className="text-[10px] text-gray-400 font-bold uppercase block">Denied Reg</span>
          <span className="text-lg font-black font-mono text-red-400">
            {regs?.deniedCount ?? 0}
          </span>
        </div>
        <div className="p-3 bg-gray-900 rounded-xl border border-gray-800">
          <span className="text-[10px] text-gray-400 font-bold uppercase block">Dup Blocked</span>
          <span className="text-lg font-black font-mono text-amber-400">
            {regs?.duplicateCount ?? 0}
          </span>
        </div>
        <div className="p-3 bg-gray-900 rounded-xl border border-gray-800">
          <span className="text-[10px] text-gray-400 font-bold uppercase block">CAM Entries</span>
          <span className="text-lg font-black font-mono text-sky-400">
            {regs?.camEntries ?? 0}/128
          </span>
        </div>
        <div className="p-3 bg-gray-900 rounded-xl border border-gray-800 col-span-2 sm:col-span-1">
          <span className="text-[10px] text-gray-400 font-bold uppercase block">Status Reg</span>
          <span className="text-sm font-black font-mono text-[#C4A47C]">
            {regs?.statusRegHex || '0x00'} ({hardware?.decisionLabel || 'IDLE'})
          </span>
        </div>
      </div>

      {/* UART Frame & FSM Trace */}
      {!compact && hardware && (
        <div className="p-3.5 bg-black/70 rounded-2xl border border-gray-800 font-mono text-[11px] space-y-1.5">
          <div className="flex flex-wrap items-center justify-between gap-2 text-gray-300">
            <span>
              UART TX &rarr; FPGA:{' '}
              <strong className="text-sky-400">{uart?.txFrameHex}</strong>
            </span>
            <span>
              UART RX &larr; FPGA:{' '}
              <strong className="text-emerald-400">{uart?.rxFrameHex}</strong>{' '}
              ({uart?.checksumValid ? 'CSUM OK' : 'CSUM ERR'})
            </span>
          </div>
          {hardware.fsmTrace.length > 0 && (
            <div className="text-[10px] text-gray-400 truncate">
              FSM Trace: <span className="text-[#C4A47C]">{hardware.fsmTrace.join(' → ')}</span>
            </div>
          )}
        </div>
      )}

      {/* Officer Hardware Controls */}
      {canControlHardware && (
        <div className="flex flex-wrap items-center gap-2 pt-1">
          <button
            type="button"
            onClick={handleOverride}
            disabled={isBusy}
            className="px-3.5 py-2 bg-amber-600 hover:bg-amber-700 text-white rounded-xl text-xs font-bold flex items-center space-x-1.5 transition-colors disabled:opacity-50"
          >
            <KeyRound className="w-3.5 h-3.5" />
            <span>Officer Door Override</span>
          </button>

          <button
            type="button"
            onClick={handleReset}
            disabled={isBusy}
            className="px-3.5 py-2 bg-gray-800 hover:bg-gray-700 text-gray-200 border border-gray-700 rounded-xl text-xs font-bold flex items-center space-x-1.5 transition-colors disabled:opacity-50"
          >
            <RotateCcw className="w-3.5 h-3.5" />
            <span>Reset Hardware Session</span>
          </button>

          <button
            type="button"
            onClick={handleRunTestbench}
            disabled={isBusy}
            className="px-3.5 py-2 bg-primary-900 hover:bg-primary-800 text-[#C4A47C] border border-[#C4A47C]/40 rounded-xl text-xs font-bold flex items-center space-x-1.5 transition-colors disabled:opacity-50"
          >
            <Terminal className="w-3.5 h-3.5" />
            <span>Run Verilog Testbench</span>
          </button>
        </div>
      )}

      {/* Testbench Output */}
      {testbenchResult && (
        <div className="p-3.5 bg-black rounded-2xl border border-gray-800 space-y-2">
          <div className="flex items-center justify-between text-xs font-bold">
            <span className="flex items-center space-x-1.5 text-emerald-400">
              <CheckCircle2 className="w-4 h-4" />
              <span>
                Icarus Verilog Self-Test: {testbenchResult.passed} Passed, {testbenchResult.failed} Failed
              </span>
            </span>
            <button
              type="button"
              onClick={() => setTestbenchResult(null)}
              className="text-[10px] text-gray-400 hover:text-white"
            >
              Hide
            </button>
          </div>
          <pre className="text-[10px] font-mono text-gray-300 max-h-40 overflow-y-auto whitespace-pre-wrap">
            {testbenchResult.output}
          </pre>
        </div>
      )}
    </div>
  );
};
