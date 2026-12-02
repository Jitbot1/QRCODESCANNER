import express from 'express';
import fs from 'fs';
import path from 'path';
import {
  authorizeAdmissionWithVerilog,
  queryFpgaControllerStatus,
  resetFpgaControllerSession,
  triggerOfficerDoorOverride,
  runVerilogSelfTestbench,
} from './server/fpgaBridge.ts';
import {
  verifyFirebaseIdToken,
  isChapterAdminEmail,
} from './server/firebaseAuthVerify.ts';
import {
  resolveMemberFromFirestore,
  resolveEventFromFirestore,
} from './server/firestoreLookup.ts';

const PORT = Number(process.env.PORT || 3000);
const IS_PROD = process.env.NODE_ENV === 'production';

async function startServer() {
  const app = express();
  app.use(express.json({ limit: '64kb' }));

  app.use('/api', (req, res, next) => {
    const origin = req.headers.origin;
    if (origin) {
      res.setHeader('Access-Control-Allow-Origin', origin);
      res.setHeader('Vary', 'Origin');
    } else {
      res.setHeader('Access-Control-Allow-Origin', '*');
    }
    res.setHeader('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
    res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Authorization');
    if (req.headers['access-control-request-private-network'] === 'true') {
      res.setHeader('Access-Control-Allow-Private-Network', 'true');
    }
    if (req.method === 'OPTIONS') {
      res.status(204).end();
      return;
    }
    next();
  });

  // ===========================================================================
  // 1. Existing OTP Email Endpoints (Preserved intact for dev & prod)
  // ===========================================================================
  app.post('/api/send-verification-otp', async (req, res) => {
    try {
      const { email, netId, code, displayName } = req.body || {};
      if (typeof email !== 'string' || typeof code !== 'string' || !email.trim() || !code.trim()) {
        res.status(400).json({ error: 'Missing email or verification code' });
        return;
      }

      console.log(`[SHPE TXST 2FA OTP] Verification code for ${email} (NetID: ${netId}): ${code}`);

      let delivered = false;
      const resendApiKey = process.env.RESEND_API_KEY;

      if (resendApiKey) {
        try {
          const resendRes = await fetch('https://api.resend.com/emails', {
            method: 'POST',
            headers: {
              Authorization: `Bearer ${resendApiKey}`,
              'Content-Type': 'application/json',
            },
            body: JSON.stringify({
              from: 'SHPE Texas State <onboarding@resend.dev>',
              to: [email],
              subject: `${code} is your SHPE Texas State Verification Code`,
              html: `
                <div style="font-family: Arial, sans-serif; max-width: 600px; margin: 0 auto; padding: 24px; border: 1px solid #e5e7eb; border-radius: 16px;">
                  <div style="background-color: #501214; padding: 20px; border-radius: 12px; text-align: center; color: white;">
                    <h2 style="margin: 0; font-size: 20px;">SHPE Texas State University</h2>
                    <p style="margin: 4px 0 0; font-size: 13px; opacity: 0.9;">Student Identity Verification</p>
                  </div>
                  <div style="padding: 24px 8px; text-align: center;">
                    <p style="font-size: 15px; color: #374151;">Hello <strong>${String(displayName || 'Bobcat').replace(/[<>]/g, '')}</strong>,</p>
                    <p style="font-size: 14px; color: #4b5563; line-height: 1.5;">Use the following 6-digit verification code to complete your Texas State university account registration:</p>
                    <div style="margin: 24px 0; background-color: #f3f4f6; padding: 18px; border-radius: 12px; font-size: 32px; font-weight: 800; letter-spacing: 8px; color: #501214; font-family: monospace;">
                      ${String(code).replace(/[^0-9]/g, '')}
                    </div>
                    <p style="font-size: 12px; color: #6b7280;">This code is valid for <strong>10 minutes</strong>. If you did not request this, please disregard this email.</p>
                  </div>
                  <div style="border-top: 1px solid #e5e7eb; padding-top: 16px; font-size: 11px; color: #9ca3af; text-align: center;">
                    Society of Hispanic Professional Engineers &bull; Texas State University Chapter
                  </div>
                </div>
              `,
            }),
          });
          if (resendRes.ok) {
            delivered = true;
          }
        } catch (sendErr) {
          console.warn('[SHPE TXST OTP] Resend delivery error:', sendErr);
        }
      }

      res.status(200).json({
        success: true,
        delivered,
        email,
        expiresInMinutes: 10,
        message: delivered
          ? `6-digit code successfully sent to ${email}!`
          : `Verification code generated for ${email}. Check your Outlook inbox.`,
      });
    } catch {
      res.status(400).json({ error: 'Invalid JSON request' });
    }
  });

  app.post('/api/send-emailjs-otp', async (req, res) => {
    try {
      const { email, netId, code, displayName } = req.body || {};
      if (typeof email !== 'string' || typeof code !== 'string' || !email.trim() || !code.trim()) {
        res.status(400).json({ error: 'Missing email or code' });
        return;
      }

      const resolveKey = (val: string | undefined, placeholder: string, realFallback: string) => {
        if (!val || !val.trim() || val.includes(placeholder)) {
          return realFallback;
        }
        return val.trim();
      };

      const serviceId = resolveKey(process.env.VITE_EMAILJS_SERVICE_ID, 'YOUR_SERVICE_ID', 'service_4ywihjg');
      const templateId = resolveKey(process.env.VITE_EMAILJS_TEMPLATE_ID, 'YOUR_TEMPLATE_ID', 'template_37woie2');
      const publicKey = resolveKey(process.env.VITE_EMAILJS_PUBLIC_KEY, 'YOUR_PUBLIC_KEY', 'NHFX49V-1QJYQrWMo');

      const payload = {
        service_id: serviceId,
        template_id: templateId,
        user_id: publicKey,
        template_params: {
          to_email: email,
          email,
          recipient_email: email,
          user_email: email,
          to_name: displayName || netId,
          name: displayName || netId,
          user_name: displayName || netId,
          netid: netId,
          code,
          verification_code: code,
          otp: code,
          passcode: code,
          expires_in: '10 minutes',
          reply_to: 'shpetxst@gmail.com',
          subject: 'SHPE Texas State - 6-Digit NetID Verification Code',
          message: `Your Texas State NetID verification code is ${code}. Please enter this 6-digit code in the chapter portal to complete your verification. This code expires in 10 minutes.`,
        },
      };

      const emailJsRes = await fetch('https://api.emailjs.com/api/v1.0/email/send', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: 'https://ais-dev-brdbkpmaszr3epiyj7gq6z-747409218685.us-west2.run.app',
          Referer: 'https://ais-dev-brdbkpmaszr3epiyj7gq6z-747409218685.us-west2.run.app/',
          'User-Agent': 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
        },
        body: JSON.stringify(payload),
      });

      const respText = await emailJsRes.text();
      const ok = emailJsRes.ok || respText === 'OK';

      res.status(ok ? 200 : 502).json({
        success: ok,
        status: emailJsRes.status,
        response: respText,
      });
    } catch (err: unknown) {
      res.status(500).json({
        error: err instanceof Error ? err.message : 'Relay error',
      });
    }
  });

  // ===========================================================================
  // 2. FPGA Verilog Access-Control Controller UART Bridge API
  // ===========================================================================
  app.get('/api/access-control/status', async (_req, res) => {
    try {
      const hardware = await queryFpgaControllerStatus();
      res.json({ ok: true, hardware });
    } catch (err: unknown) {
      console.error('[FPGA Access Control] Status query error:', err);
      res.status(500).json({
        ok: false,
        error: err instanceof Error ? err.message : 'Failed to query FPGA controller',
      });
    }
  });

  app.post('/api/access-control/authorize', async (req, res) => {
    try {
      const { memberKey, eventScope, eventId, eventTitle, officerOverride } = req.body || {};

      if (typeof memberKey !== 'string' || !memberKey.trim() || memberKey.length > 128) {
        res.status(400).json({ ok: false, error: 'Invalid or missing memberKey' });
        return;
      }

      const authHeader = req.headers.authorization;
      const verifiedUser = await verifyFirebaseIdToken(authHeader);
      if (!verifiedUser) {
        res.status(401).json({
          ok: false,
          error: 'Valid Firebase authentication token required to authorize access.',
        });
        return;
      }

      const rawIdToken = authHeader!.slice('Bearer '.length).trim();
      const callerIsAdmin = isChapterAdminEmail(verifiedUser.email);
      const callerDoc = await resolveMemberFromFirestore(verifiedUser.uid, rawIdToken);
      const callerIsOfficer = callerDoc?.role === 'officer';

      const cleanMemberKey = memberKey.trim();
      const targetMember = await resolveMemberFromFirestore(cleanMemberKey, rawIdToken);

      // Non-admin/non-officer callers can only authorize their own identity
      if (!callerIsAdmin && !callerIsOfficer) {
        const matchesSelfUid =
          cleanMemberKey === verifiedUser.uid ||
          targetMember?.uid === verifiedUser.uid;
        const matchesSelfNetId =
          Boolean(callerDoc?.netid) &&
          cleanMemberKey.toLowerCase() === callerDoc!.netid!.toLowerCase();

        if (!matchesSelfUid && !matchesSelfNetId) {
          res.status(403).json({
            ok: false,
            error: 'Insufficient permissions to authorize another member.',
          });
          return;
        }
      }

      const cleanEventId =
        typeof eventId === 'string' && eventId.trim() ? eventId.trim().slice(0, 128) : undefined;
      const cleanEventTitle =
        typeof eventTitle === 'string' && eventTitle.trim()
          ? eventTitle.trim().slice(0, 160)
          : undefined;
      const eventDoc = await resolveEventFromFirestore(
        cleanEventId,
        cleanEventTitle,
        rawIdToken
      );

      // Derive all security-critical Verilog flags strictly on the server
      const serverBackendAuthValid = Boolean(targetMember);
      const serverIsDuePayingMember = Boolean(
        targetMember &&
          (targetMember.isPaidMember === true ||
            targetMember.isDuePaying === true ||
            targetMember.role === 'officer' ||
            isChapterAdminEmail(targetMember.email))
      );
      const serverIsNetIdVerified = Boolean(
        targetMember &&
          (targetMember.isNetIDVerified === true ||
            targetMember.txstateVerified === true ||
            targetMember.isVerified === true ||
            targetMember.role === 'officer' ||
            isChapterAdminEmail(targetMember.email))
      );
      const serverOfficerOverride = Boolean(officerOverride) && callerIsAdmin;
      const serverEventActive = eventDoc ? eventDoc.active !== false : !cleanEventId;

      const cleanScope =
        typeof eventScope === 'string' && eventScope.trim()
          ? eventScope.trim().slice(0, 128)
          : 'default';

      const hardware = await authorizeAdmissionWithVerilog({
        memberKey: targetMember?.uid || cleanMemberKey,
        eventScope: cleanScope,
        backendAuthValid: serverBackendAuthValid,
        isDuePayingMember: serverIsDuePayingMember,
        isNetIdVerified: serverIsNetIdVerified,
        officerOverride: serverOfficerOverride,
        eventActive: serverEventActive,
      });

      res.json({ ok: true, hardware });
    } catch (err: unknown) {
      console.error('[FPGA Access Control] Authorize error:', err);
      res.status(500).json({
        ok: false,
        error: err instanceof Error ? err.message : 'Verilog access-control execution failed',
      });
    }
  });

  app.post('/api/access-control/override', async (req, res) => {
    try {
      const verifiedUser = await verifyFirebaseIdToken(req.headers.authorization);
      if (!verifiedUser || !isChapterAdminEmail(verifiedUser.email)) {
        res.status(403).json({
          ok: false,
          error: 'Chapter administrator authentication required for door override.',
        });
        return;
      }

      const hardware = await triggerOfficerDoorOverride();
      res.json({ ok: true, hardware });
    } catch (err: unknown) {
      console.error('[FPGA Access Control] Override error:', err);
      res.status(500).json({
        ok: false,
        error: err instanceof Error ? err.message : 'Door override failed',
      });
    }
  });

  app.post('/api/access-control/reset', async (req, res) => {
    try {
      const verifiedUser = await verifyFirebaseIdToken(req.headers.authorization);
      if (!verifiedUser || !isChapterAdminEmail(verifiedUser.email)) {
        res.status(403).json({
          ok: false,
          error: 'Chapter administrator authentication required to reset FPGA session.',
        });
        return;
      }

      const hardware = await resetFpgaControllerSession();
      res.json({ ok: true, hardware });
    } catch (err: unknown) {
      console.error('[FPGA Access Control] Reset error:', err);
      res.status(500).json({
        ok: false,
        error: err instanceof Error ? err.message : 'FPGA session reset failed',
      });
    }
  });

  app.post('/api/access-control/testbench', async (req, res) => {
    try {
      const verifiedUser = await verifyFirebaseIdToken(req.headers.authorization);
      if (!verifiedUser || !isChapterAdminEmail(verifiedUser.email)) {
        res.status(403).json({
          ok: false,
          error: 'Chapter administrator authentication required to run Verilog testbench.',
        });
        return;
      }

      const result = await runVerilogSelfTestbench();
      res.json({ ok: result.success, ...result });
    } catch (err: unknown) {
      console.error('[FPGA Access Control] Testbench error:', err);
      res.status(500).json({
        ok: false,
        error: err instanceof Error ? err.message : 'Verilog testbench execution failed',
      });
    }
  });

  // Ensure unmatched /api/* routes always return JSON (never empty body or HTML)
  app.use('/api', (_req, res) => {
    res.status(404).json({ ok: false, error: 'API endpoint not found' });
  });

  // Global Express error handler so malformed JSON or middleware failures return JSON
  app.use(
    (
      err: unknown,
      req: express.Request,
      res: express.Response,
      next: express.NextFunction
    ) => {
      if (res.headersSent) {
        next(err);
        return;
      }
      if (req.path.startsWith('/api')) {
        const status =
          typeof err === 'object' &&
          err !== null &&
          'status' in err &&
          typeof (err as { status?: unknown }).status === 'number'
            ? (err as { status: number }).status
            : 500;
        const message =
          err instanceof Error ? err.message : 'Internal server error';
        res.status(status).json({ ok: false, error: message });
        return;
      }
      next(err);
    }
  );

  // ===========================================================================
  // 3. Vite Dev Middleware / Production Static SPA Fallback
  // ===========================================================================
  if (!IS_PROD) {
    const { createServer: createViteServer } = await import('vite');
    const vite = await createViteServer({
      server: { middlewareMode: true },
      appType: 'spa',
    });
    app.use(vite.middlewares);
  } else {
    const distDir = path.resolve(process.cwd(), 'dist');
    app.use(express.static(distDir));
    app.get('/{*splat}', (_req, res) => {
      const indexFile = path.join(distDir, 'index.html');
      if (fs.existsSync(indexFile)) {
        res.sendFile(indexFile);
      } else {
        res.status(404).send('Build output not found. Run npm run build first.');
      }
    });
  }

  app.listen(PORT, '0.0.0.0', () => {
    console.log(`[SHPE TXST Server] Listening on http://0.0.0.0:${PORT} (${IS_PROD ? 'production' : 'development'})`);
  });
}

startServer().catch((err) => {
  console.error('Fatal server startup error:', err);
  process.exit(1);
});
