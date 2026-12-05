-- Driver online/offline presence, live GPS, and physical Pila occupancy tracking
ALTER TABLE public.driver_applications
  ADD COLUMN IF NOT EXISTS is_online BOOLEAN NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS last_seen_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS current_lat DOUBLE PRECISION,
  ADD COLUMN IF NOT EXISTS current_lng DOUBLE PRECISION,
  ADD COLUMN IF NOT EXISTS in_pila_terminal_id TEXT,
  ADD COLUMN IF NOT EXISTS pila_joined_at TIMESTAMPTZ;

CREATE OR REPLACE FUNCTION public.set_driver_duty_status(
  p_phone TEXT,
  p_is_online BOOLEAN,
  p_lat DOUBLE PRECISION DEFAULT NULL,
  p_lng DOUBLE PRECISION DEFAULT NULL,
  p_in_pila_terminal_id TEXT DEFAULT NULL,
  p_update_pila BOOLEAN DEFAULT false
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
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
    AND application_status = 'approved';
END;
$$;

GRANT EXECUTE ON FUNCTION public.set_driver_duty_status(TEXT, BOOLEAN, DOUBLE PRECISION, DOUBLE PRECISION, TEXT, BOOLEAN) TO anon, authenticated;
