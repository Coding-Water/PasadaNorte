// @ts-nocheck -- Deno Edge Function (uses Deno global)
// Supabase Edge Function: purge-expired-biometrics
// Enforces RA 10173 / NPC Circular No. 2023-03 72-hour raw-image staging purge
// via purge_expired_staging_documents() + recursive Storage cleanup.

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, GET, OPTIONS',
};

const LEGACY_STAGING_BUCKETS = ['biometric-vault', 'id-documents'];
const MAX_STAGING_AGE_MS = 72 * 60 * 60 * 1000;

interface StorageObjectItem {
  id: string | null;
  name: string;
  created_at?: string | null;
}

function jsonResp(body: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  });
}

async function listBucketObjects(
  supabaseUrl: string,
  serviceRoleKey: string,
  bucket: string,
  prefix: string,
): Promise<StorageObjectItem[]> {
  const resp = await fetch(`${supabaseUrl}/storage/v1/object/list/${bucket}`, {
    method: 'POST',
    headers: {
      apikey: serviceRoleKey,
      Authorization: `Bearer ${serviceRoleKey}`,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify({ prefix, limit: 1000, offset: 0 }),
    signal: AbortSignal.timeout(8000),
  });
  if (!resp.ok) return [];
  const data = (await resp.json()) as StorageObjectItem[];
  return Array.isArray(data) ? data : [];
}

async function collectExpiredRecursive(
  supabaseUrl: string,
  serviceRoleKey: string,
  bucket: string,
  prefix: string,
  cutoff: Date,
  depth = 0,
): Promise<string[]> {
  if (depth > 4) return [];
  const items = await listBucketObjects(supabaseUrl, serviceRoleKey, bucket, prefix);
  const expired: string[] = [];
  for (const item of items) {
    const fullPath = prefix ? `${prefix}/${item.name}` : item.name;
    if (item.id === null) {
      const nested = await collectExpiredRecursive(
        supabaseUrl,
        serviceRoleKey,
        bucket,
        fullPath,
        cutoff,
        depth + 1,
      );
      expired.push(...nested);
    } else if (item.created_at && new Date(item.created_at) < cutoff) {
      expired.push(fullPath);
    }
  }
  return expired;
}

async function removeBucketObjects(
  supabaseUrl: string,
  serviceRoleKey: string,
  bucket: string,
  prefixes: string[],
): Promise<{ ok: boolean; removed: number }> {
  if (prefixes.length === 0) return { ok: true, removed: 0 };
  let removed = 0;
  let allOk = true;
  for (let i = 0; i < prefixes.length; i += 100) {
    const batch = prefixes.slice(i, i + 100);
    const resp = await fetch(`${supabaseUrl}/storage/v1/object/${bucket}`, {
      method: 'DELETE',
      headers: {
        apikey: serviceRoleKey,
        Authorization: `Bearer ${serviceRoleKey}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ prefixes: batch }),
      signal: AbortSignal.timeout(8000),
    });
    if (resp.ok) {
      removed += batch.length;
    } else {
      allOk = false;
    }
  }
  return { ok: allOk, removed };
}

Deno.serve(async (req: Request): Promise<Response> => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }
  if (req.method !== 'POST' && req.method !== 'GET') {
    return jsonResp({ error: 'Method not allowed' }, 405);
  }

  const supabaseUrl = Deno.env.get('SUPABASE_URL') ?? '';
  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY') ?? '';
  const cronSecret = Deno.env.get('PURGE_CRON_SECRET') ?? '';
  if (!supabaseUrl || !serviceRoleKey) {
    return jsonResp({ error: 'Missing SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY' }, 500);
  }

  const authHeader = req.headers.get('Authorization') ?? '';
  const bearerToken = authHeader.startsWith('Bearer ') ? authHeader.slice(7).trim() : '';
  let authorized =
    (cronSecret.length > 0 && bearerToken === cronSecret) ||
    bearerToken === serviceRoleKey;

  if (!authorized && bearerToken.length > 0 && anonKey.length > 0) {
    const userResp = await fetch(`${supabaseUrl}/auth/v1/user`, {
      headers: { apikey: anonKey, Authorization: authHeader },
      signal: AbortSignal.timeout(8000),
    });
    if (userResp.ok) {
      const userData = (await userResp.json()) as { app_metadata?: { role?: string } };
      authorized = userData?.app_metadata?.role === 'minc_admin';
    }
  }

  if (!authorized) {
    return jsonResp({ error: 'Unauthorized: service secret or minc_admin required' }, 401);
  }

  const cutoff = new Date(Date.now() - MAX_STAGING_AGE_MS);
  const removedByBucket: Record<string, number> = {};
  let allDeletesOk = true;

  // 1. Canonical driver-documents staging purge via DB RPC (protects approved driver avatars & front photos)
  const stagingRpcResp = await fetch(
    `${supabaseUrl}/rest/v1/rpc/purge_expired_staging_documents`,
    {
      method: 'POST',
      headers: {
        apikey: serviceRoleKey,
        Authorization: `Bearer ${serviceRoleKey}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({}),
      signal: AbortSignal.timeout(10000),
    },
  );
  const stagingPaths = stagingRpcResp.ok ? ((await stagingRpcResp.json()) as string[]) : [];
  if (Array.isArray(stagingPaths) && stagingPaths.length > 0) {
    const res = await removeBucketObjects(
      supabaseUrl,
      serviceRoleKey,
      'driver-documents',
      stagingPaths,
    );
    removedByBucket['driver-documents'] = res.removed;
    if (!res.ok) allDeletesOk = false;
  } else {
    removedByBucket['driver-documents'] = 0;
  }

  // 2. Recursive cleanup on legacy staging buckets
  for (const bucket of LEGACY_STAGING_BUCKETS) {
    const expiredPaths = await collectExpiredRecursive(
      supabaseUrl,
      serviceRoleKey,
      bucket,
      '',
      cutoff,
    );
    const res = await removeBucketObjects(supabaseUrl, serviceRoleKey, bucket, expiredPaths);
    removedByBucket[bucket] = res.removed;
    if (!res.ok) allDeletesOk = false;
  }

  const ok = stagingRpcResp.ok && allDeletesOk;
  return jsonResp(
    {
      ok,
      cutoff_72h_iso: cutoff.toISOString(),
      storage_removed: removedByBucket,
      staging_rpc_ok: stagingRpcResp.ok,
    },
    ok ? 200 : 500,
  );
});
