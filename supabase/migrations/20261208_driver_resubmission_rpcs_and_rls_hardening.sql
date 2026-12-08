-- Driver resubmission SECURITY DEFINER RPCs & RLS hardening (2026-12-08)

CREATE OR REPLACE FUNCTION public.resubmit_driver_documents(
  p_phone text,
  p_updates jsonb,
  p_admin_note text DEFAULT 'Driver resubmitted updated documents for MINC review.'
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_updated int;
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
    updated_at = now()
  WHERE phone_number = p_phone
    AND application_status = 'resubmission_requested';

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN v_updated > 0;
END;
$$;

CREATE OR REPLACE FUNCTION public.resubmit_driver_face_scan(p_phone text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_updated int;
BEGIN
  UPDATE public.driver_applications
  SET
    application_status = 'submitted',
    admin_notes = 'Driver completed a new selfie verification for review.',
    updated_at = now()
  WHERE phone_number = p_phone
    AND application_status = 'resubmission_requested';

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN v_updated > 0;
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_driver_renewal_documents(
  p_phone text,
  p_message text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_updated int;
BEGIN
  UPDATE public.driver_applications
  SET
    renewal_notice_message = p_message,
    updated_at = now()
  WHERE phone_number = p_phone
    AND (renewal_notice_sent_at IS NOT NULL OR renewal_grace_until IS NOT NULL);

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN v_updated > 0;
END;
$$;

GRANT EXECUTE ON FUNCTION public.resubmit_driver_documents(text, jsonb, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.resubmit_driver_face_scan(text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_driver_renewal_documents(text, text) TO anon, authenticated;

DROP POLICY IF EXISTS "Allow reading emergency distress beacons" ON public.emergency_sos_alerts;
CREATE POLICY "Admins read emergency distress beacons"
  ON public.emergency_sos_alerts FOR SELECT
  USING (is_minc_admin() OR auth.role() = 'service_role');

DROP POLICY IF EXISTS "Allow reading audit logs" ON public.minc_trip_audit_logs;
CREATE POLICY "Admins read audit logs"
  ON public.minc_trip_audit_logs FOR SELECT
  USING (is_minc_admin() OR auth.role() = 'service_role');

DROP POLICY IF EXISTS "Allow reading completed_trips" ON public.completed_trips;
CREATE POLICY "Admins read completed_trips"
  ON public.completed_trips FOR SELECT
  USING (is_minc_admin() OR auth.role() = 'service_role');

DROP POLICY IF EXISTS "Allow reading completed trip history" ON public.driver_completed_trips;
CREATE POLICY "Admins read completed trip history"
  ON public.driver_completed_trips FOR SELECT
  USING (is_minc_admin() OR auth.role() = 'service_role');

DROP POLICY IF EXISTS "Allow ride request read" ON public.ride_requests;
CREATE POLICY "Admins read ride_requests"
  ON public.ride_requests FOR SELECT
  USING (is_minc_admin() OR auth.role() = 'service_role');

DROP POLICY IF EXISTS "Allow public read access on laoag_locations" ON public.laoag_locations;
