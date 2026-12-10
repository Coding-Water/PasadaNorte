-- Full Audit Security, RLS, RPC, Trigger, Purge & Atomic OTP Hardening (2026-12-09)
-- Fixes: #1 (is_minc_admin app_metadata-only), #2 (Storage anon leak & users/driver_apps PII),
-- #3 (driver_telemetry upsert + logged_at -> timestamp triggers), #9 (documents_uploaded_at 72h purge),
-- #10 (renewed_files persistence), #11 (atomic OTP RPCs), #12 (toda_terminals & completed_trips cols),
-- #14 (enforce_onboarding_pending_status for all non-admin roles).

-- ----------------------------------------------------------------------------
-- 1. RBAC helpers: app_metadata ONLY + fixed search_path
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_minc_admin()
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RETURN COALESCE((auth.jwt() -> 'app_metadata' ->> 'role') = 'minc_admin', FALSE);
END;
$$;

CREATE OR REPLACE FUNCTION public.is_driver()
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RETURN auth.role() = 'authenticated'
    AND COALESCE((auth.jwt() -> 'app_metadata' ->> 'role') = 'driver', FALSE);
END;
$$;

-- ----------------------------------------------------------------------------
-- 2. Schema alignment & audit columns (idempotent)
-- ----------------------------------------------------------------------------
ALTER TABLE public.toda_terminals
  ADD COLUMN IF NOT EXISTS join_speed_limit_kmh NUMERIC(5, 2) DEFAULT 5.0,
  ADD COLUMN IF NOT EXISTS min_stop_dwell_seconds INT DEFAULT 30;

ALTER TABLE public.completed_trips
  ADD COLUMN IF NOT EXISTS trip_type TEXT DEFAULT 'regular_ride',
  ADD COLUMN IF NOT EXISTS expected_fare NUMERIC(8, 2);

ALTER TABLE public.users
  ADD COLUMN IF NOT EXISTS documents_uploaded_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now());

UPDATE public.users
SET documents_uploaded_at = COALESCE(created_at, timezone('utc'::text, now()))
WHERE documents_uploaded_at IS NULL;

ALTER TABLE public.driver_applications
  ADD COLUMN IF NOT EXISTS documents_uploaded_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc'::text, now()),
  ADD COLUMN IF NOT EXISTS renewed_files JSONB NOT NULL DEFAULT '{}'::jsonb;

UPDATE public.driver_applications
SET documents_uploaded_at = COALESCE(updated_at, submitted_at, created_at, timezone('utc'::text, now()))
WHERE documents_uploaded_at IS NULL;

ALTER TABLE public.sms_otp_codes
  ADD COLUMN IF NOT EXISTS client_ip TEXT;

CREATE INDEX IF NOT EXISTS idx_sms_otp_codes_created_at ON public.sms_otp_codes (created_at DESC);
CREATE INDEX IF NOT EXISTS idx_sms_otp_codes_client_ip ON public.sms_otp_codes (client_ip, created_at DESC);

-- ----------------------------------------------------------------------------
-- 3. Storage RLS: drop inverted anon policy & restrict driver-documents SELECT
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS "Public access denied on private identity vaults" ON storage.objects;

DROP POLICY IF EXISTS "driver_documents_select_policy" ON storage.objects;
CREATE POLICY "driver_documents_select_policy"
  ON storage.objects FOR SELECT
  USING (
    bucket_id = 'driver-documents'
    AND (public.is_minc_admin() OR auth.role() = 'service_role')
  );

-- ----------------------------------------------------------------------------
-- 4. Table RLS hardening on users & driver_applications
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS "Allow users and admins to view profiles" ON public.users;
DROP POLICY IF EXISTS "Admins read users" ON public.users;
CREATE POLICY "Admins read users"
  ON public.users FOR SELECT
  USING (public.is_minc_admin() OR auth.role() = 'service_role');

DROP POLICY IF EXISTS "Allow pending user onboarding and resubmission" ON public.users;

DROP POLICY IF EXISTS "driver_applications_select_policy" ON public.driver_applications;
DROP POLICY IF EXISTS "Admins read driver applications" ON public.driver_applications;
CREATE POLICY "Admins read driver applications"
  ON public.driver_applications FOR SELECT
  USING (public.is_minc_admin() OR auth.role() = 'service_role');

-- Harden onboarding insert trigger: block forging admin roles or approved status
CREATE OR REPLACE FUNCTION public.enforce_onboarding_pending_status()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT (public.is_minc_admin() OR auth.role() = 'service_role') THEN
    IF TG_TABLE_NAME = 'users' THEN
      IF NEW.role NOT IN ('rider', 'driver') THEN
        RAISE EXCEPTION 'Invalid onboarding role: %', NEW.role;
      END IF;
      NEW.verification_status := 'pending';
      NEW.documents_uploaded_at := timezone('utc'::text, now());
    ELSIF TG_TABLE_NAME = 'driver_applications' THEN
      NEW.application_status := 'submitted';
      NEW.documents_uploaded_at := timezone('utc'::text, now());
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

-- ----------------------------------------------------------------------------
-- 5. Narrow SECURITY DEFINER RPCs for mobile client (prevents bulk PII dumps)
-- ----------------------------------------------------------------------------
-- shortcut: phone-scoped read RPC until mobile migrates from anon phone flow to Supabase Auth JWTs
CREATE OR REPLACE FUNCTION public.get_user_by_phone(p_phone TEXT)
RETURNS SETOF public.users
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_clean TEXT := regexp_replace(COALESCE(p_phone, ''), '[\s\-()]', '', 'g');
  v_local TEXT;
  v_intl TEXT;
BEGIN
  IF v_clean = '' THEN
    RETURN;
  END IF;
  IF v_clean LIKE '+639%' AND length(v_clean) = 13 THEN
    v_intl := v_clean;
    v_local := '0' || substring(v_clean FROM 4);
  ELSIF v_clean LIKE '09%' AND length(v_clean) = 11 THEN
    v_local := v_clean;
    v_intl := '+63' || substring(v_clean FROM 2);
  ELSE
    v_intl := v_clean;
    v_local := v_clean;
  END IF;

  RETURN QUERY
  SELECT *
  FROM public.users
  WHERE phone_number IN (v_intl, v_local)
  ORDER BY created_at DESC
  LIMIT 1;
END;
$$;

-- shortcut: phone-scoped read RPC until mobile migrates from anon phone flow to Supabase Auth JWTs
CREATE OR REPLACE FUNCTION public.get_driver_application_by_phone(p_phone TEXT)
RETURNS SETOF public.driver_applications
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_clean TEXT := regexp_replace(COALESCE(p_phone, ''), '[\s\-()]', '', 'g');
  v_local TEXT;
  v_intl TEXT;
BEGIN
  IF v_clean = '' THEN
    RETURN;
  END IF;
  IF v_clean LIKE '+639%' AND length(v_clean) = 13 THEN
    v_intl := v_clean;
    v_local := '0' || substring(v_clean FROM 4);
  ELSIF v_clean LIKE '09%' AND length(v_clean) = 11 THEN
    v_local := v_clean;
    v_intl := '+63' || substring(v_clean FROM 2);
  ELSE
    v_intl := v_clean;
    v_local := v_clean;
  END IF;

  RETURN QUERY
  SELECT *
  FROM public.driver_applications
  WHERE phone_number IN (v_intl, v_local)
  ORDER BY submitted_at DESC NULLS LAST, created_at DESC
  LIMIT 1;
END;
$$;

-- Non-PII online driver queue projection for Digital Pila FIFO sync
CREATE OR REPLACE FUNCTION public.get_online_pila_drivers()
RETURNS TABLE (
  id UUID,
  full_name TEXT,
  toda_code TEXT,
  plate_or_mv_file TEXT,
  is_online BOOLEAN,
  last_seen_at TIMESTAMPTZ,
  current_lat DOUBLE PRECISION,
  current_lng DOUBLE PRECISION,
  in_pila_terminal_id TEXT,
  pila_joined_at TIMESTAMPTZ
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    d.id,
    d.full_name,
    d.toda_code,
    d.plate_or_mv_file,
    d.is_online,
    d.last_seen_at,
    d.current_lat,
    d.current_lng,
    d.in_pila_terminal_id,
    d.pila_joined_at
  FROM public.driver_applications d
  WHERE d.application_status = 'approved'
    AND d.is_online = TRUE;
$$;

-- shortcut: phone-scoped onboarding/resubmission upsert RPC until Phase 2 mobile Auth JWTs
CREATE OR REPLACE FUNCTION public.upsert_mobile_user_verification(
  p_phone TEXT,
  p_full_name TEXT,
  p_role TEXT,
  p_id_type TEXT,
  p_ai_similarity NUMERIC,
  p_latency_ms INT,
  p_keep_reupload_status BOOLEAN DEFAULT FALSE,
  p_admin_review_note TEXT DEFAULT NULL,
  p_id_photo_url TEXT DEFAULT NULL,
  p_profile_photo_url TEXT DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id UUID;
  v_existing_status TEXT;
  v_target_status TEXT;
BEGIN
  IF p_role NOT IN ('rider', 'driver') THEN
    RAISE EXCEPTION 'Invalid role for mobile verification: %', p_role;
  END IF;

  SELECT id, verification_status
  INTO v_user_id, v_existing_status
  FROM public.users
  WHERE phone_number = p_phone
  LIMIT 1;

  v_target_status := CASE
    WHEN p_keep_reupload_status THEN 're_upload_requested'
    ELSE 'pending'
  END;

  IF v_user_id IS NULL THEN
    INSERT INTO public.users (
      phone_number,
      full_name,
      role,
      id_type,
      informed_consent_signed,
      informed_consent_timestamp,
      ai_similarity_percent,
      verification_latency_ms,
      verification_status,
      verification_images_deleted,
      admin_review_note,
      id_photo_url,
      profile_photo_url,
      documents_uploaded_at
    ) VALUES (
      p_phone,
      p_full_name,
      p_role,
      p_id_type,
      TRUE,
      timezone('utc'::text, now()),
      p_ai_similarity,
      p_latency_ms,
      v_target_status,
      FALSE,
      COALESCE(p_admin_review_note, 'Submitted for review.'),
      NULLIF(p_id_photo_url, ''),
      NULLIF(p_profile_photo_url, ''),
      timezone('utc'::text, now())
    )
    RETURNING id INTO v_user_id;
  ELSE
    -- Never let anon mobile overwrite an already approved/rejected decision
    IF v_existing_status IN ('approved', 'rejected') THEN
      RETURN v_user_id;
    END IF;

    UPDATE public.users
    SET
      full_name = COALESCE(NULLIF(p_full_name, ''), full_name),
      id_type = COALESCE(NULLIF(p_id_type, ''), id_type),
      ai_similarity_percent = COALESCE(p_ai_similarity, ai_similarity_percent),
      verification_latency_ms = COALESCE(p_latency_ms, verification_latency_ms),
      verification_status = v_target_status,
      verification_images_deleted = FALSE,
      admin_review_note = CASE
        WHEN p_keep_reupload_status THEN admin_review_note
        ELSE COALESCE(NULLIF(p_admin_review_note, ''), admin_review_note)
      END,
      id_photo_url = COALESCE(NULLIF(p_id_photo_url, ''), id_photo_url),
      profile_photo_url = COALESCE(NULLIF(p_profile_photo_url, ''), profile_photo_url),
      documents_uploaded_at = timezone('utc'::text, now())
    WHERE id = v_user_id;
  END IF;

  RETURN v_user_id;
END;
$$;

-- Update resubmission RPCs to bump documents_uploaded_at (fixes 72h purge wiping fresh uploads)
CREATE OR REPLACE FUNCTION public.resubmit_rider_verification(
  p_phone TEXT,
  p_id_photo_url TEXT DEFAULT NULL,
  p_ai_similarity NUMERIC DEFAULT NULL,
  p_latency_ms INT DEFAULT NULL,
  p_mark_pending BOOLEAN DEFAULT TRUE
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_updated INT := 0;
BEGIN
  UPDATE public.users
  SET
    id_photo_url = COALESCE(NULLIF(p_id_photo_url, ''), id_photo_url),
    ai_similarity_percent = COALESCE(p_ai_similarity, ai_similarity_percent),
    verification_latency_ms = COALESCE(p_latency_ms, verification_latency_ms),
    verification_status = CASE WHEN p_mark_pending THEN 'pending' ELSE verification_status END,
    verification_images_deleted = FALSE,
    documents_uploaded_at = timezone('utc'::text, now()),
    admin_review_note = CASE
      WHEN p_mark_pending THEN 'Passenger completed requested resubmission for admin re-review.'
      ELSE admin_review_note
    END
  WHERE phone_number = p_phone
    AND role = 'rider'
    AND verification_status IN ('re_upload_requested', 'resubmission_requested', 'pending');

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN v_updated > 0;
END;
$$;

-- shortcut: phone-scoped driver resubmission RPC until Phase 2 mobile Auth JWTs
CREATE OR REPLACE FUNCTION public.resubmit_driver_documents(
  p_phone TEXT,
  p_updates JSONB,
  p_admin_note TEXT DEFAULT 'Driver resubmitted updated documents for MINC review.'
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_updated INT;
BEGIN
  UPDATE public.driver_applications
  SET
    profile_photo_url = COALESCE(NULLIF(p_updates->>'profile_photo_url', ''), profile_photo_url),
    license_photo_url = COALESCE(NULLIF(p_updates->>'license_photo_url', ''), license_photo_url),
    nbi_clearance_url = COALESCE(NULLIF(p_updates->>'nbi_clearance_url', ''), nbi_clearance_url),
    police_or_barangay_clearance_url = COALESCE(NULLIF(p_updates->>'police_or_barangay_clearance_url', ''), police_or_barangay_clearance_url),
    fit_to_work_cert_url = COALESCE(NULLIF(p_updates->>'fit_to_work_cert_url', ''), fit_to_work_cert_url),
    or_photo_url = COALESCE(NULLIF(p_updates->>'or_photo_url', ''), or_photo_url),
    cr_photo_url = COALESCE(NULLIF(p_updates->>'cr_photo_url', ''), cr_photo_url),
    owner_authorization_letter_url = COALESCE(NULLIF(p_updates->>'owner_authorization_letter_url', ''), owner_authorization_letter_url),
    owner_id_photo_url = COALESCE(NULLIF(p_updates->>'owner_id_photo_url', ''), owner_id_photo_url),
    vehicle_front_photo_url = COALESCE(NULLIF(p_updates->>'vehicle_front_photo_url', ''), vehicle_front_photo_url),
    vehicle_back_photo_url = COALESCE(NULLIF(p_updates->>'vehicle_back_photo_url', ''), vehicle_back_photo_url),
    vehicle_left_photo_url = COALESCE(NULLIF(p_updates->>'vehicle_left_photo_url', ''), vehicle_left_photo_url),
    vehicle_right_photo_url = COALESCE(NULLIF(p_updates->>'vehicle_right_photo_url', ''), vehicle_right_photo_url),
    application_status = 'submitted',
    admin_notes = COALESCE(NULLIF(p_admin_note, ''), admin_notes),
    documents_uploaded_at = timezone('utc'::text, now()),
    updated_at = timezone('utc'::text, now())
  WHERE phone_number = p_phone
    AND application_status = 'resubmission_requested';

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN v_updated > 0;
END;
$$;

-- shortcut: phone-scoped driver face resubmission RPC until Phase 2 mobile Auth JWTs
CREATE OR REPLACE FUNCTION public.resubmit_driver_face_scan(p_phone TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_updated INT;
BEGIN
  UPDATE public.driver_applications
  SET
    application_status = 'submitted',
    admin_notes = 'Driver completed a new selfie verification for review.',
    documents_uploaded_at = timezone('utc'::text, now()),
    updated_at = timezone('utc'::text, now())
  WHERE phone_number = p_phone
    AND application_status = 'resubmission_requested';

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN v_updated > 0;
END;
$$;

DROP FUNCTION IF EXISTS public.submit_driver_renewal_documents(TEXT, TEXT);

-- shortcut: phone-scoped driver renewal RPC until Phase 2 mobile Auth JWTs
CREATE OR REPLACE FUNCTION public.submit_driver_renewal_documents(
  p_phone TEXT,
  p_message TEXT,
  p_renewed_files JSONB DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_updated INT;
BEGIN
  UPDATE public.driver_applications
  SET
    renewal_notice_message = p_message,
    renewed_files = CASE
      WHEN p_renewed_files IS NOT NULL THEN COALESCE(renewed_files, '{}'::jsonb) || p_renewed_files
      ELSE renewed_files
    END,
    documents_uploaded_at = timezone('utc'::text, now()),
    updated_at = timezone('utc'::text, now())
  WHERE phone_number = p_phone
    AND (renewal_notice_sent_at IS NOT NULL OR renewal_grace_until IS NOT NULL);

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN v_updated > 0;
END;
$$;

-- ----------------------------------------------------------------------------
-- 6. Fix driver_telemetry upsert RPC + fix logged_at -> timestamp in triggers
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.upsert_driver_telemetry(
  p_ride_id TEXT,
  p_latitude DOUBLE PRECISION,
  p_longitude DOUBLE PRECISION,
  p_heading DOUBLE PRECISION DEFAULT 0.0,
  p_stage TEXT DEFAULT 'en_route',
  p_is_mocked BOOLEAN DEFAULT FALSE
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF p_ride_id IS NULL OR btrim(p_ride_id) = '' THEN
    RETURN FALSE;
  END IF;
  -- Reject coordinates wildly outside Ilocos Norte service bounds
  IF p_latitude < 17.7 OR p_latitude > 18.7 OR p_longitude < 120.2 OR p_longitude > 121.1 THEN
    RETURN FALSE;
  END IF;

  INSERT INTO public.driver_telemetry (
    ride_id,
    latitude,
    longitude,
    heading,
    stage,
    is_mocked,
    updated_at
  ) VALUES (
    p_ride_id,
    p_latitude,
    p_longitude,
    COALESCE(p_heading, 0.0),
    COALESCE(NULLIF(p_stage, ''), 'en_route'),
    COALESCE(p_is_mocked, FALSE),
    timezone('utc'::text, now())
  )
  ON CONFLICT (ride_id) DO UPDATE SET
    latitude = EXCLUDED.latitude,
    longitude = EXCLUDED.longitude,
    heading = EXCLUDED.heading,
    stage = EXCLUDED.stage,
    is_mocked = EXCLUDED.is_mocked,
    updated_at = timezone('utc'::text, now());

  RETURN TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION public.log_mock_gps_tamper_attempt()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.is_mocked = TRUE AND (OLD.is_mocked IS NULL OR OLD.is_mocked = FALSE) THEN
    INSERT INTO public.minc_trip_audit_logs (
      trip_id,
      actor,
      action,
      discrepancy_amount,
      status,
      timestamp
    ) VALUES (
      NEW.ride_id,
      'DRIVER_LOCATION_SENTINEL',
      'GPS_SPOOFING_ATTEMPT_DETECTED: Hardware isMocked=true detected during active telemetry broadcast (City Ord. 2023-005).',
      0.00,
      'FLAGGED_SPOOF',
      timezone('utc'::text, now())
    );
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.calculate_telemetry_velocity()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  delta_seconds NUMERIC;
  distance_meters NUMERIC;
  speed_kmh NUMERIC;
  max_physical_speed_kmh CONSTANT NUMERIC := 80.0;
BEGIN
  IF TG_OP = 'UPDATE' AND OLD.updated_at IS NOT NULL THEN
    delta_seconds := EXTRACT(EPOCH FROM (NEW.updated_at - OLD.updated_at));
    IF delta_seconds > 1.0 THEN
      distance_meters := ST_Distance(
        ST_SetSRID(ST_MakePoint(NEW.longitude, NEW.latitude), 4326)::geography,
        ST_SetSRID(ST_MakePoint(OLD.longitude, OLD.latitude), 4326)::geography
      );
      speed_kmh := (distance_meters / delta_seconds) * 3.6;
      NEW.velocity_kmh := ROUND(speed_kmh::numeric, 2);

      IF speed_kmh > max_physical_speed_kmh THEN
        NEW.velocity_anomalous := TRUE;
        INSERT INTO public.minc_trip_audit_logs (
          trip_id,
          actor,
          action,
          discrepancy_amount,
          status,
          timestamp
        ) VALUES (
          NEW.ride_id,
          'VELOCITY_SANITY_SENTINEL',
          CONCAT('TELEPORTATION_ANOMALY: Speed calculated at ', ROUND(speed_kmh::numeric, 1), ' km/h between pings.'),
          0.00,
          'GLITCH_SUPPRESSED',
          timezone('utc'::text, now())
        );
      ELSE
        NEW.velocity_anomalous := FALSE;
      END IF;
    ELSE
      NEW.velocity_kmh := OLD.velocity_kmh;
      NEW.velocity_anomalous := OLD.velocity_anomalous;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

-- ----------------------------------------------------------------------------
-- 7. Fix RA 10173 72h staging purge: use documents_uploaded_at + align NULLing
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.purge_expired_staging_documents()
RETURNS TEXT[]
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, storage
AS $$
DECLARE
  v_paths TEXT[];
BEGIN
  IF NOT (public.is_minc_admin() OR auth.role() = 'service_role') THEN
    RAISE EXCEPTION 'Forbidden: minc_admin required';
  END IF;

  WITH keep_approved_driver_paths AS (
    SELECT replace(url, 'storage://driver-documents/', '') AS obj_path
    FROM public.driver_applications,
         LATERAL unnest(ARRAY[profile_photo_url, vehicle_front_photo_url]) AS url
    WHERE application_status = 'approved'
      AND url LIKE 'storage://driver-documents/%'
    UNION
    SELECT replace(v.value, 'storage://driver-documents/', '') AS obj_path
    FROM public.driver_applications d,
         LATERAL jsonb_each_text(COALESCE(d.renewed_files, '{}'::jsonb)) v
    WHERE COALESCE(d.documents_uploaded_at, d.updated_at, d.created_at) >= NOW() - INTERVAL '72 hours'
      AND v.value LIKE 'storage://driver-documents/%'
  ),
  expired_or_decided_refs AS (
    SELECT replace(url, 'storage://driver-documents/', '') AS obj_path
    FROM public.users,
         LATERAL unnest(ARRAY[id_photo_url, profile_photo_url]) AS url
    WHERE (
      verification_status IN ('approved', 'rejected')
      OR COALESCE(documents_uploaded_at, created_at) < NOW() - INTERVAL '72 hours'
    )
      AND url LIKE 'storage://driver-documents/%'
    UNION
    SELECT replace(url, 'storage://driver-documents/', '') AS obj_path
    FROM public.driver_applications,
         LATERAL unnest(ARRAY[
           license_photo_url,
           nbi_clearance_url,
           police_or_barangay_clearance_url,
           fit_to_work_cert_url,
           or_photo_url,
           cr_photo_url,
           owner_authorization_letter_url,
           owner_id_photo_url,
           vehicle_back_photo_url,
           vehicle_left_photo_url,
           vehicle_right_photo_url
         ]) AS url
    WHERE (
      application_status IN ('approved', 'rejected')
      OR COALESCE(documents_uploaded_at, created_at) < NOW() - INTERVAL '72 hours'
    )
      AND url LIKE 'storage://driver-documents/%'
    UNION
    SELECT replace(url, 'storage://driver-documents/', '') AS obj_path
    FROM public.driver_applications,
         LATERAL unnest(ARRAY[profile_photo_url, vehicle_front_photo_url]) AS url
    WHERE (
      application_status = 'rejected'
      OR (
        application_status <> 'approved'
        AND COALESCE(documents_uploaded_at, created_at) < NOW() - INTERVAL '72 hours'
      )
    )
      AND url LIKE 'storage://driver-documents/%'
  ),
  stale_storage_objects AS (
    SELECT o.name AS obj_path
    FROM storage.objects o
    WHERE o.bucket_id = 'driver-documents'
      AND o.created_at < NOW() - INTERVAL '72 hours'
  )
  SELECT COALESCE(array_agg(DISTINCT p.obj_path), ARRAY[]::TEXT[])
  INTO v_paths
  FROM (
    SELECT obj_path FROM expired_or_decided_refs
    UNION
    SELECT obj_path FROM stale_storage_objects
  ) p
  WHERE p.obj_path IS NOT NULL
    AND btrim(p.obj_path) <> ''
    AND p.obj_path NOT IN (SELECT obj_path FROM keep_approved_driver_paths);

  UPDATE public.users
  SET
    id_photo_url = NULL,
    profile_photo_url = CASE
      WHEN profile_photo_url LIKE 'storage://driver-documents/%' THEN NULL
      ELSE profile_photo_url
    END,
    verification_images_deleted = TRUE
  WHERE verification_status IN ('approved', 'rejected')
     OR COALESCE(documents_uploaded_at, created_at) < NOW() - INTERVAL '72 hours';

  UPDATE public.driver_applications
  SET
    license_photo_url = NULL,
    nbi_clearance_url = NULL,
    police_or_barangay_clearance_url = NULL,
    fit_to_work_cert_url = NULL,
    or_photo_url = NULL,
    cr_photo_url = NULL,
    owner_authorization_letter_url = NULL,
    owner_id_photo_url = NULL,
    vehicle_back_photo_url = NULL,
    vehicle_left_photo_url = NULL,
    vehicle_right_photo_url = NULL,
    profile_photo_url = CASE
      WHEN application_status <> 'approved' THEN NULL
      ELSE profile_photo_url
    END,
    vehicle_front_photo_url = CASE
      WHEN application_status <> 'approved' THEN NULL
      ELSE vehicle_front_photo_url
    END
  WHERE application_status IN ('approved', 'rejected')
     OR COALESCE(documents_uploaded_at, created_at) < NOW() - INTERVAL '72 hours';

  RETURN v_paths;
END;
$$;

-- ----------------------------------------------------------------------------
-- 8. Atomic SMS OTP RPCs (rate limits, prior-code invalidation, replay guard)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.issue_sms_otp(
  p_phone TEXT,
  p_code_hash TEXT,
  p_expires_at TIMESTAMPTZ,
  p_client_ip TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_now TIMESTAMPTZ := timezone('utc'::text, now());
  v_last_created TIMESTAMPTZ;
  v_wait_sec INT;
  v_phone_recent INT;
  v_ip_recent INT;
  v_global_recent INT;
  v_inserted_id UUID;
BEGIN
  -- Prune expired/old OTP rows (>24h)
  DELETE FROM public.sms_otp_codes WHERE created_at < v_now - INTERVAL '24 hours';

  -- Serialize per phone number to avoid parallel cooldown bypass
  PERFORM pg_advisory_xact_lock(hashtext('otp:' || p_phone));

  -- 1) 45s per-phone cooldown
  SELECT created_at INTO v_last_created
  FROM public.sms_otp_codes
  WHERE phone_number = p_phone
  ORDER BY created_at DESC
  LIMIT 1;

  IF v_last_created IS NOT NULL AND v_last_created > v_now - INTERVAL '45 seconds' THEN
    v_wait_sec := CEIL(EXTRACT(EPOCH FROM ((v_last_created + INTERVAL '45 seconds') - v_now)));
    RETURN jsonb_build_object(
      'ok', FALSE,
      'status', 429,
      'error', format('Please wait %ss before requesting another OTP.', GREATEST(v_wait_sec, 1))
    );
  END IF;

  -- 2) Max 5 OTPs per phone per 15 minutes
  SELECT COUNT(*) INTO v_phone_recent
  FROM public.sms_otp_codes
  WHERE phone_number = p_phone AND created_at > v_now - INTERVAL '15 minutes';

  IF v_phone_recent >= 5 THEN
    RETURN jsonb_build_object(
      'ok', FALSE,
      'status', 429,
      'error', 'Too many OTP requests for this number. Please try again in 15 minutes.'
    );
  END IF;

  -- 3) Max 15 OTPs per client IP per 15 minutes
  IF p_client_ip IS NOT NULL AND btrim(p_client_ip) <> '' THEN
    SELECT COUNT(*) INTO v_ip_recent
    FROM public.sms_otp_codes
    WHERE client_ip = p_client_ip AND created_at > v_now - INTERVAL '15 minutes';

    IF v_ip_recent >= 15 THEN
      RETURN jsonb_build_object(
        'ok', FALSE,
        'status', 429,
        'error', 'Too many OTP requests from this network. Please wait a few minutes.'
      );
    END IF;
  END IF;

  -- 4) Global SIM-gateway protection: max 60 OTPs per 10 minutes
  SELECT COUNT(*) INTO v_global_recent
  FROM public.sms_otp_codes
  WHERE created_at > v_now - INTERVAL '10 minutes';

  IF v_global_recent >= 60 THEN
    RETURN jsonb_build_object(
      'ok', FALSE,
      'status', 429,
      'error', 'SMS gateway is temporarily busy. Please try again in a minute.'
    );
  END IF;

  -- Invalidate all prior unverified OTPs for this phone so old codes cannot be replayed
  UPDATE public.sms_otp_codes
  SET expires_at = LEAST(expires_at, v_now)
  WHERE phone_number = p_phone AND verified_at IS NULL;

  INSERT INTO public.sms_otp_codes (phone_number, code_hash, expires_at, client_ip)
  VALUES (p_phone, p_code_hash, p_expires_at, NULLIF(btrim(COALESCE(p_client_ip, '')), ''))
  RETURNING id INTO v_inserted_id;

  RETURN jsonb_build_object('ok', TRUE, 'status', 200, 'id', v_inserted_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.verify_sms_otp(
  p_phone TEXT,
  p_code_hash TEXT,
  p_max_attempts INT DEFAULT 10
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_now TIMESTAMPTZ := timezone('utc'::text, now());
  v_row RECORD;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('otp:' || p_phone));

  SELECT id, code_hash, expires_at, attempts, verified_at
  INTO v_row
  FROM public.sms_otp_codes
  WHERE phone_number = p_phone
    AND verified_at IS NULL
  ORDER BY created_at DESC
  LIMIT 1
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', FALSE, 'status', 400, 'error', 'No active OTP found. Please resend a new code.');
  END IF;

  IF v_row.expires_at <= v_now THEN
    RETURN jsonb_build_object('ok', FALSE, 'status', 400, 'error', 'OTP has expired. Please request a new code.');
  END IF;

  IF v_row.attempts >= p_max_attempts THEN
    RETURN jsonb_build_object('ok', FALSE, 'status', 429, 'error', 'Too many failed attempts. Please request a new code.');
  END IF;

  IF v_row.code_hash <> p_code_hash THEN
    UPDATE public.sms_otp_codes
    SET attempts = attempts + 1
    WHERE id = v_row.id;
    RETURN jsonb_build_object('ok', FALSE, 'status', 400, 'error', 'Invalid OTP code. Please try again.');
  END IF;

  -- Mark verified AND expire any older unverified rows for this phone
  UPDATE public.sms_otp_codes
  SET verified_at = v_now
  WHERE id = v_row.id;

  UPDATE public.sms_otp_codes
  SET expires_at = LEAST(expires_at, v_now)
  WHERE phone_number = p_phone AND verified_at IS NULL AND id <> v_row.id;

  RETURN jsonb_build_object('ok', TRUE, 'status', 200, 'verified', TRUE);
END;
$$;

-- Grants
GRANT EXECUTE ON FUNCTION public.get_user_by_phone(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_driver_application_by_phone(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_online_pila_drivers() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.upsert_mobile_user_verification(TEXT, TEXT, TEXT, TEXT, NUMERIC, INT, BOOLEAN, TEXT, TEXT, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.resubmit_rider_verification(TEXT, TEXT, NUMERIC, INT, BOOLEAN) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.resubmit_driver_documents(TEXT, JSONB, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.resubmit_driver_face_scan(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_driver_renewal_documents(TEXT, TEXT, JSONB) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.upsert_driver_telemetry(TEXT, DOUBLE PRECISION, DOUBLE PRECISION, DOUBLE PRECISION, TEXT, BOOLEAN) TO anon, authenticated;

REVOKE ALL ON FUNCTION public.issue_sms_otp(TEXT, TEXT, TIMESTAMPTZ, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.issue_sms_otp(TEXT, TEXT, TIMESTAMPTZ, TEXT) TO service_role;

REVOKE ALL ON FUNCTION public.verify_sms_otp(TEXT, TEXT, INT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_sms_otp(TEXT, TEXT, INT) TO service_role;
