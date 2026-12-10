// @ts-nocheck -- Deno Edge Function (uses esm.sh URL imports & Deno global)
// Issues short-lived signed URLs strictly for an applicant's own avatar or active resubmission ID portrait,
// keeping the driver-documents Storage bucket private against anonymous arbitrary reads.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { corsHeaders, jsonResponse, normalizePhPhone } from '../_shared/sms_gate.ts';

function parseStorageRef(raw: string): { bucket: string; path: string } | null {
  const trimmed = raw.trim();
  if (!trimmed.startsWith('storage://')) return null;
  const rest = trimmed.slice('storage://'.length);
  const slash = rest.indexOf('/');
  if (slash <= 0 || slash >= rest.length - 1) return null;
  return { bucket: rest.slice(0, slash), path: rest.slice(slash + 1) };
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }
  if (req.method !== 'POST') {
    return jsonResponse({ error: 'Method not allowed' }, 405);
  }

  let body: { phone_number?: string; role?: string; doc_kind?: string };
  try {
    body = await req.json();
  } catch {
    return jsonResponse({ error: 'Invalid JSON body' }, 400);
  }

  const normalizedPhone = normalizePhPhone(String(body.phone_number ?? '').trim());
  const role = String(body.role ?? 'driver').trim().toLowerCase();
  const docKind = String(body.doc_kind ?? 'profile').trim().toLowerCase();

  if (!normalizedPhone || !['driver', 'rider'].includes(role) || !['profile', 'id_portrait'].includes(docKind)) {
    return jsonResponse({ error: 'Invalid request parameters' }, 400);
  }

  const adminClient = createClient(
    Deno.env.get('SUPABASE_URL') ?? '',
    Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '',
  );

  let rawRef = '';
  let ttlSeconds = 300;

  if (role === 'driver') {
    const { data: rows } = await adminClient.rpc('get_driver_application_by_phone', {
      p_phone: normalizedPhone,
    });
    const app = Array.isArray(rows) && rows.length > 0 ? rows[0] : null;
    if (!app) {
      return jsonResponse({ ok: false, url: null }, 404);
    }
    const status = String(app.application_status ?? '');
    if (docKind === 'profile') {
      rawRef = String(app.profile_photo_url ?? '').trim();
      ttlSeconds = 600;
    } else {
      // Only expose ID portrait for active resubmission/pending 1:1 re-verification
      if (!['resubmission_requested', 'submitted', 'under_review'].includes(status)) {
        return jsonResponse({ ok: false, error: 'ID portrait unavailable for current status' }, 403);
      }
      const lic = String(app.license_photo_url ?? '').trim();
      const prof = String(app.profile_photo_url ?? '').trim();
      rawRef = lic.length > 0 ? lic : prof;
      ttlSeconds = 120;
    }
  } else {
    const { data: rows } = await adminClient.rpc('get_user_by_phone', {
      p_phone: normalizedPhone,
    });
    const user = Array.isArray(rows) && rows.length > 0 ? rows[0] : null;
    if (!user) {
      return jsonResponse({ ok: false, url: null }, 404);
    }
    const status = String(user.verification_status ?? '');
    if (docKind === 'profile') {
      rawRef = String(user.profile_photo_url ?? '').trim();
      ttlSeconds = 600;
    } else {
      if (!['re_upload_requested', 'resubmission_requested', 'pending'].includes(status)) {
        return jsonResponse({ ok: false, error: 'ID portrait unavailable for current status' }, 403);
      }
      rawRef = String(user.id_photo_url ?? '').trim();
      ttlSeconds = 120;
    }
  }

  if (!rawRef) {
    return jsonResponse({ ok: false, url: null }, 404);
  }
  if (rawRef.startsWith('http://') || rawRef.startsWith('https://')) {
    return jsonResponse({ ok: true, url: rawRef }, 200);
  }

  const parsed = parseStorageRef(rawRef);
  if (!parsed || parsed.bucket !== 'driver-documents') {
    return jsonResponse({ ok: false, url: null }, 404);
  }

  const { data: signed, error: signError } = await adminClient.storage
    .from(parsed.bucket)
    .createSignedUrl(parsed.path, ttlSeconds);

  if (signError || !signed?.signedUrl) {
    return jsonResponse({ ok: false, error: 'Could not sign document URL' }, 500);
  }

  return jsonResponse({ ok: true, url: signed.signedUrl }, 200);
});
