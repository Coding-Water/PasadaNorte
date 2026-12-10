// @ts-nocheck -- Deno Edge Function (uses esm.sh URL imports & Deno global)
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import {
  corsHeaders,
  jsonResponse,
  normalizePhPhone,
  sha256Hex,
} from '../_shared/sms_gate.ts';

const MAX_ATTEMPTS = 10;

async function signVerificationToken(phone: string, secret: string): Promise<string> {
  const issuedAt = Math.floor(Date.now() / 1000);
  const payload = `${phone}:${issuedAt}`;
  const sig = await sha256Hex(`${payload}:${secret}`);
  return `${issuedAt}.${sig}`;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }

  if (req.method !== 'POST') {
    return jsonResponse({ error: 'Method not allowed' }, 405);
  }

  let body: { phone_number?: string; code?: string };
  try {
    body = await req.json();
  } catch {
    return jsonResponse({ error: 'Invalid JSON body' }, 400);
  }

  const normalizedPhone = normalizePhPhone(String(body.phone_number ?? '').trim());
  const code = String(body.code ?? '').trim();

  if (!/^\+639\d{9}$/.test(normalizedPhone) || !/^\d{6}$/.test(code)) {
    return jsonResponse({ ok: false, error: 'Valid phone_number and 6-digit code are required' }, 400);
  }

  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
  const adminClient = createClient(
    Deno.env.get('SUPABASE_URL') ?? '',
    serviceRoleKey,
  );

  const expectedHash = await sha256Hex(`${normalizedPhone}:${code}`);
  const { data: rpcData, error: rpcError } = await adminClient.rpc('verify_sms_otp', {
    p_phone: normalizedPhone,
    p_code_hash: expectedHash,
    p_max_attempts: MAX_ATTEMPTS,
  });

  if (rpcError) {
    return jsonResponse({ ok: false, error: `OTP verification error: ${rpcError.message}` }, 500);
  }

  if (!rpcData?.ok) {
    return jsonResponse(
      { ok: false, error: String(rpcData?.error ?? 'Invalid OTP code.') },
      Number(rpcData?.status ?? 400),
    );
  }

  const verificationToken = await signVerificationToken(normalizedPhone, serviceRoleKey);
  return jsonResponse(
    {
      ok: true,
      verified: true,
      phone_number: normalizedPhone,
      verification_token: verificationToken,
    },
    200,
  );
});
