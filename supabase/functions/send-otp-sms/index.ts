// @ts-nocheck -- Deno Edge Function (uses esm.sh URL imports & Deno global)
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import {
  corsHeaders,
  dispatchSmsViaGateway,
  jsonResponse,
  normalizePhPhone,
  sha256Hex,
} from '../_shared/sms_gate.ts';

function generateSixDigitOtp(): string {
  const bytes = new Uint32Array(1);
  crypto.getRandomValues(bytes);
  return String(bytes[0] % 1_000_000).padStart(6, '0');
}

function extractClientIp(req: Request): string {
  const raw =
    req.headers.get('cf-connecting-ip') ??
    req.headers.get('x-forwarded-for') ??
    req.headers.get('x-real-ip') ??
    '';
  return raw.split(',')[0]?.trim() ?? '';
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }

  if (req.method !== 'POST') {
    return jsonResponse({ error: 'Method not allowed' }, 405);
  }

  let body: { phone_number?: string };
  try {
    body = await req.json();
  } catch {
    return jsonResponse({ error: 'Invalid JSON body' }, 400);
  }

  const normalizedPhone = normalizePhPhone(String(body.phone_number ?? '').trim());
  if (!/^\+639\d{9}$/.test(normalizedPhone)) {
    return jsonResponse(
      { error: 'Valid Philippine mobile number (+639XXXXXXXXX) is required' },
      400,
    );
  }

  const adminClient = createClient(
    Deno.env.get('SUPABASE_URL') ?? '',
    Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '',
  );

  const code = generateSixDigitOtp();
  const codeHash = await sha256Hex(`${normalizedPhone}:${code}`);
  const expiresAt = new Date(Date.now() + 10 * 60 * 1000).toISOString();
  const clientIp = extractClientIp(req);

  // Atomic rate-limit, prior-code invalidation, and OTP insert in Postgres
  const { data: rpcData, error: rpcError } = await adminClient.rpc('issue_sms_otp', {
    p_phone: normalizedPhone,
    p_code_hash: codeHash,
    p_expires_at: expiresAt,
    p_client_ip: clientIp || null,
  });

  if (rpcError) {
    return jsonResponse({ error: `Failed to store OTP: ${rpcError.message}` }, 500);
  }

  if (!rpcData?.ok) {
    return jsonResponse(
      { error: String(rpcData?.error ?? 'Too many OTP requests.') },
      Number(rpcData?.status ?? 429),
    );
  }

  const insertedId = rpcData.id as string | undefined;

  try {
    const smsText =
      `PasadaNorte OTP: ${code}. Valid for 10 minutes. Never share this code with anyone.`;
    const result = await dispatchSmsViaGateway(normalizedPhone, smsText, 100);
    if (!result.ok && insertedId) {
      await adminClient.from('sms_otp_codes').delete().eq('id', insertedId);
    }
    return jsonResponse(
      {
        ok: result.ok,
        recipient: result.recipient,
        expires_at: expiresAt,
        gateway_status: result.status,
      },
      result.ok ? 200 : 502,
    );
  } catch (err) {
    if (insertedId) {
      await adminClient.from('sms_otp_codes').delete().eq('id', insertedId);
    }
    return jsonResponse({ error: String(err) }, 502);
  }
});
