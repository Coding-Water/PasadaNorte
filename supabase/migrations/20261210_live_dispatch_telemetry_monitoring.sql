-- Live Monitoring: enrich driver_telemetry with active dispatch metadata
-- (driver_name, passenger_name, pickup_name, dropoff_name) and expose to MINC admins via Realtime.

ALTER TABLE public.driver_telemetry
  ADD COLUMN IF NOT EXISTS driver_name TEXT,
  ADD COLUMN IF NOT EXISTS passenger_name TEXT,
  ADD COLUMN IF NOT EXISTS pickup_name TEXT,
  ADD COLUMN IF NOT EXISTS dropoff_name TEXT;

CREATE OR REPLACE FUNCTION public.upsert_driver_telemetry(
  p_ride_id TEXT,
  p_latitude DOUBLE PRECISION,
  p_longitude DOUBLE PRECISION,
  p_heading DOUBLE PRECISION DEFAULT 0,
  p_stage TEXT DEFAULT 'enRouteToPickup',
  p_is_mocked BOOLEAN DEFAULT false,
  p_driver_name TEXT DEFAULT NULL,
  p_passenger_name TEXT DEFAULT NULL,
  p_pickup_name TEXT DEFAULT NULL,
  p_dropoff_name TEXT DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF p_ride_id IS NULL OR length(trim(p_ride_id)) = 0 THEN
    RETURN false;
  END IF;

  INSERT INTO public.driver_telemetry (
    ride_id,
    latitude,
    longitude,
    heading,
    stage,
    is_mocked,
    driver_name,
    passenger_name,
    pickup_name,
    dropoff_name,
    updated_at
  )
  VALUES (
    trim(p_ride_id),
    p_latitude,
    p_longitude,
    COALESCE(p_heading, 0),
    COALESCE(NULLIF(trim(p_stage), ''), 'enRouteToPickup'),
    COALESCE(p_is_mocked, false),
    NULLIF(trim(COALESCE(p_driver_name, '')), ''),
    NULLIF(trim(COALESCE(p_passenger_name, '')), ''),
    NULLIF(trim(COALESCE(p_pickup_name, '')), ''),
    NULLIF(trim(COALESCE(p_dropoff_name, '')), ''),
    NOW()
  )
  ON CONFLICT (ride_id) DO UPDATE SET
    latitude       = EXCLUDED.latitude,
    longitude      = EXCLUDED.longitude,
    heading        = EXCLUDED.heading,
    stage          = EXCLUDED.stage,
    is_mocked      = EXCLUDED.is_mocked,
    driver_name    = COALESCE(EXCLUDED.driver_name, public.driver_telemetry.driver_name),
    passenger_name = COALESCE(EXCLUDED.passenger_name, public.driver_telemetry.passenger_name),
    pickup_name    = COALESCE(EXCLUDED.pickup_name, public.driver_telemetry.pickup_name),
    dropoff_name   = COALESCE(EXCLUDED.dropoff_name, public.driver_telemetry.dropoff_name),
    updated_at     = NOW();

  RETURN true;
END;
$$;

GRANT EXECUTE ON FUNCTION public.upsert_driver_telemetry(
  TEXT, DOUBLE PRECISION, DOUBLE PRECISION, DOUBLE PRECISION, TEXT, BOOLEAN, TEXT, TEXT, TEXT, TEXT
) TO anon, authenticated, service_role;

DROP POLICY IF EXISTS "Admins read driver telemetry" ON public.driver_telemetry;
CREATE POLICY "Admins read driver telemetry"
  ON public.driver_telemetry
  FOR SELECT
  TO authenticated
  USING (public.is_minc_admin());

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_publication_tables
    WHERE pubname = 'supabase_realtime'
      AND schemaname = 'public'
      AND tablename = 'driver_telemetry'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.driver_telemetry;
  END IF;
END $$;
