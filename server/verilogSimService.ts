import express from 'express';
import {
  ensureVerilogBuilt,
  runIverilogUartSimulation,
  runVerilogSelfTestbench,
} from './fpgaBridge.ts';

const SIM_PORT = Number(process.env.VERILOG_SIM_PORT || 4001);
const SIM_HOST = process.env.VERILOG_SIM_HOST || '127.0.0.1';

let simQueue: Promise<unknown> = Promise.resolve();
function withSimLock<T>(task: () => Promise<T>): Promise<T> {
  const next = simQueue.then(task, task);
  simQueue = next.then(
    () => undefined,
    () => undefined
  );
  return next;
}

async function startVerilogSimService() {
  const app = express();
  app.use(express.json({ limit: '16kb' }));

  app.get('/health', async (_req, res) => {
    try {
      await ensureVerilogBuilt();
      res.json({
        ok: true,
        service: 'shpe-verilog-uart-sim-service',
        transport: 'iverilog-uart',
        message: 'Icarus Verilog RTL simulation ready.',
      });
    } catch (err: unknown) {
      res.status(500).json({
        ok: false,
        error: err instanceof Error ? err.message : 'Icarus Verilog unavailable',
      });
    }
  });

  app.post('/uart/transact', async (req, res) => {
    try {
      const txFrameHex = String(req.body?.txFrameHex || '').trim();
      if (!/^[0-9a-fA-F]{16}$/.test(txFrameHex)) {
        res.status(400).json({
          ok: false,
          error: 'txFrameHex must be a 16-character hexadecimal string (8-byte UART frame).',
        });
        return;
      }

      const simulation = await withSimLock(() =>
        runIverilogUartSimulation(txFrameHex)
      );
      res.json({ ok: true, simulation });
    } catch (err: unknown) {
      console.error('[Verilog Sim Service] UART transaction error:', err);
      res.status(500).json({
        ok: false,
        error: err instanceof Error ? err.message : 'Simulation execution failed',
      });
    }
  });

  app.post('/testbench', async (_req, res) => {
    try {
      const result = await withSimLock(() => runVerilogSelfTestbench());
      res.json({ ok: result.success, ...result });
    } catch (err: unknown) {
      console.error('[Verilog Sim Service] Testbench error:', err);
      res.status(500).json({
        ok: false,
        error: err instanceof Error ? err.message : 'Testbench execution failed',
      });
    }
  });

  app.listen(SIM_PORT, SIM_HOST, () => {
    console.log(
      `[Verilog Sim Service] Listening on http://${SIM_HOST}:${SIM_PORT} (Icarus Verilog 8N1 UART co-simulation)`
    );
  });
}

startVerilogSimService().catch((err) => {
  console.error('Fatal Verilog simulation service startup error:', err);
  process.exit(1);
});
