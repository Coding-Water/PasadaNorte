-- Audit Security, Fare Uniqueness, Atomic Ride Claims, and Duty RPC Hardening (#1, #6, #8, #9)

-- 1. Keep canonical fare_guide_table row id = 1
DELETE FROM public.fare_guide_table WHERE id <> 1;

-- 6. Drop permissive "Prototype access" policies & tighten table access
DROP POLICY IF EXISTS "Prototype access fares" ON public.fare_guide_table;
DROP POLICY IF EXISTS "Prototype access terminals" ON public.toda_terminals;
DROP POLICY IF EXISTS "Prototype access demand" ON public.zone_hourly_demand;
DROP POLICY IF EXISTS "Prototype access logs" ON public.biometric_access_logs;
DROP POLICY IF EXISTS "Prototype access users" ON public.users;
DROP POLICY IF EXISTS "Allow driver telemetry stream" ON public.driver_telemetry;

DROP POLICY IF EXISTS "Allow mobile insert biometric_access_logs" ON public.biometric_access_logs;
CREATE POLICY "Allow mobile insert biometric_access_logs"
  ON public.biometric_access_logs FOR INSERT
  WITH CHECK (true);

DROP POLICY IF EXISTS "Admins read biometric_access_logs" ON public.biometric_access_logs;
CREATE POLICY "Admins read biometric_access_logs"
  ON public.biometric_access_logs FOR SELECT
  USING (public.is_minc_admin() OR auth.role() = 'service_role');

DROP POLICY IF EXISTS "Allow driver telemetry insert" ON public.driver_telemetry;
CREATE POLICY "Allow driver telemetry insert"
  ON public.driver_telemetry FOR INSERT
  WITH CHECK (true);

DROP POLICY IF EXISTS "Admins read driver_telemetry" ON public.driver_telemetry;
CREATE POLICY "Admins read driver_telemetry"
  ON public.driver_telemetry FOR SELECT
  USING (public.is_minc_admin() OR auth.role() = 'service_role');

DROP POLICY IF EXISTS "Allow pending user onboarding and resubmission" ON public.users;
CREATE POLICY "Allow pending user onboarding and resubmission"
  ON public.users FOR UPDATE
  USING (verification_status IN ('pending', 're_upload_requested'))
  WITH CHECK (verification_status IN ('pending', 're_upload_requested'));

-- 8. Atomic ride requests table and claim RPC to prevent multi-driver accept races
CREATE TABLE IF NOT EXISTS public.ride_requests (
  id TEXT PRIMARY KEY,
  passenger_name TEXT NOT NULL,
  pickup_name TEXT NOT NULL,
  pickup_lat DOUBLE PRECISION,
  pickup_lng DOUBLE PRECISION,
  dropoff_name TEXT NOT NULL,
  dropoff_lat DOUBLE PRECISION,
  dropoff_lng DOUBLE PRECISION,
  regular_fare NUMERIC(8, 2) NOT NULL DEFAULT 20.00,
  discounted_fare NUMERIC(8, 2) NOT NULL DEFAULT 20.00,
  distance_km NUMERIC(6, 2) NOT NULL DEFAULT 1.00,
  passenger_category TEXT NOT NULL DEFAULT 'REGULAR',
  payment_method TEXT NOT NULL DEFAULT 'Cash',
  delivery_notes TEXT,
  status TEXT NOT NULL DEFAULT 'requested',
  driver_phone TEXT,
  driver_name TEXT,
  accepted_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE public.ride_requests ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Allow ride request insert" ON public.ride_requests;
CREATE POLICY "Allow ride request insert"
  ON public.ride_requests FOR INSERT
  WITH CHECK (true);

DROP POLICY IF EXISTS "Allow ride request read" ON public.ride_requests;
CREATE POLICY "Allow ride request read"
  ON public.ride_requests FOR SELECT
  USING (true);

CREATE OR REPLACE FUNCTION public.claim_ride_request(
  p_ride_id TEXT,
  p_driver_phone TEXT,
  p_driver_name TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE public.ride_requests
  SET
    status = 'accepted',
    driver_phone = p_driver_phone,
    driver_name = p_driver_name,
    accepted_at = NOW()
  WHERE id = p_ride_id
    AND status = 'requested';
  RETURN FOUND;
END;
$$;

GRANT EXECUTE ON FUNCTION public.claim_ride_request(TEXT, TEXT, TEXT) TO anon, authenticated;

-- 9. Harden set_driver_duty_status with Ilocos Norte bounds, terminal check, and optional driver_id match
CREATE OR REPLACE FUNCTION public.set_driver_duty_status(
  p_phone TEXT,
  p_is_online BOOLEAN,
  p_lat DOUBLE PRECISION DEFAULT NULL,
  p_lng DOUBLE PRECISION DEFAULT NULL,
  p_in_pila_terminal_id TEXT DEFAULT NULL,
  p_update_pila BOOLEAN DEFAULT false,
  p_driver_id UUID DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF (p_lat IS NOT NULL AND (p_lat < 17.8 OR p_lat > 18.7))
     OR (p_lng IS NOT NULL AND (p_lng < 120.3 OR p_lng > 121.0)) THEN
    RAISE EXCEPTION 'GPS coordinates outside Ilocos Norte service bounds';
  END IF;

  IF p_update_pila AND p_in_pila_terminal_id IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.toda_terminals WHERE id::text = p_in_pila_terminal_id
    ) THEN
      RAISE EXCEPTION 'Unknown TODA terminal id';
    END IF;
  END IF;

  UPDATE public.driver_applications
  SET
    is_online = p_is_online,
    last_seen_at = NOW(),
    current_lat = COALESCE(p_lat, current_lat),
    current_lng = COALESCE(p_lng, current_lng),
    in_pila_terminal_id = CASE
      WHEN NOT p_is_online THEN NULL
      WHEN p_update_pila THEN p_in_pila_terminal_id
      ELSE in_pila_terminal_id
    END,
    pila_joined_at = CASE
      WHEN NOT p_is_online THEN NULL
      WHEN p_update_pila THEN
        CASE
          WHEN p_in_pila_terminal_id IS NULL THEN NULL
          ELSE COALESCE(pila_joined_at, NOW())
        END
      ELSE pila_joined_at
    END
  WHERE phone_number = p_phone
    AND application_status = 'approved'
    AND (p_driver_id IS NULL OR id = p_driver_id);
END;
$$;

-- shortcut: anon execute remains until mobile adopts Supabase Auth JWT sessions; then bind auth.uid() and revoke anon.
GRANT EXECUTE ON FUNCTION public.set_driver_duty_status(TEXT, BOOLEAN, DOUBLE PRECISION, DOUBLE PRECISION, TEXT, BOOLEAN, UUID) TO anon, authenticated;
