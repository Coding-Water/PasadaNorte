-- Enforce RA 10173 / 72-hour staging retention & automatic cleanup for raw ID / selfie files.
-- Note: Supabase blocks direct SQL deletes on storage.objects; this RPC clears expired/decided DB
-- references and returns the Storage object paths so Web Admin removes the blobs via Storage API.

ALTER TABLE public.driver_applications
  ALTER COLUMN profile_photo_url DROP NOT NULL,
  ALTER COLUMN license_photo_url DROP NOT NULL,
  ALTER COLUMN nbi_clearance_url DROP NOT NULL,
  ALTER COLUMN police_or_barangay_clearance_url DROP NOT NULL,
  ALTER COLUMN or_photo_url DROP NOT NULL,
  ALTER COLUMN cr_photo_url DROP NOT NULL;

CREATE OR REPLACE FUNCTION public.purge_expired_staging_documents()
RETURNS TEXT[]
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, storage
AS $$
DECLARE
  v_paths TEXT[] := ARRAY[]::TEXT[];
BEGIN
  IF NOT public.is_minc_admin() THEN
    RAISE EXCEPTION 'Forbidden: MINC admin privileges required';
  END IF;

  -- Sync users.verification_status for drivers already approved/rejected in driver_applications
  UPDATE public.users u
  SET verification_status = da.application_status
  FROM public.driver_applications da
  WHERE u.phone_number = da.phone_number
    AND da.application_status IN ('approved', 'rejected')
    AND u.verification_status IS DISTINCT FROM da.application_status;

  -- Collect storage paths (>72h old OR belonging to approved/rejected users/drivers),
  -- preserving profile_photo_url and vehicle_front_photo_url for approved drivers.
  WITH keep_approved_driver_paths AS (
    SELECT replace(url, 'storage://driver-documents/', '') AS obj_path
    FROM public.driver_applications,
         LATERAL unnest(ARRAY[profile_photo_url, vehicle_front_photo_url]) AS url
    WHERE application_status = 'approved'
      AND url LIKE 'storage://driver-documents/%'
  ),
  expired_or_decided_refs AS (
    SELECT replace(url, 'storage://driver-documents/', '') AS obj_path
    FROM public.users,
         LATERAL unnest(ARRAY[id_photo_url, profile_photo_url]) AS url
    WHERE (verification_status IN ('approved', 'rejected') OR created_at < NOW() - INTERVAL '72 hours')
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
    WHERE (application_status IN ('approved', 'rejected') OR created_at < NOW() - INTERVAL '72 hours')
      AND url LIKE 'storage://driver-documents/%'
    UNION
    SELECT replace(url, 'storage://driver-documents/', '') AS obj_path
    FROM public.driver_applications,
         LATERAL unnest(ARRAY[profile_photo_url, vehicle_front_photo_url]) AS url
    WHERE (application_status = 'rejected'
           OR (application_status <> 'approved' AND created_at < NOW() - INTERVAL '72 hours'))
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

  -- Clear raw ID & live selfie URLs in public.users for decided or >72h rows
  UPDATE public.users
  SET
    id_photo_url = NULL,
    profile_photo_url = CASE
      WHEN profile_photo_url LIKE 'storage://driver-documents/%' THEN NULL
      ELSE profile_photo_url
    END
  WHERE verification_status IN ('approved', 'rejected')
     OR created_at < NOW() - INTERVAL '72 hours';

  -- Clear raw verification staging URLs in public.driver_applications for decided or >72h rows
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
      WHEN application_status = 'rejected' THEN NULL
      ELSE profile_photo_url
    END,
    vehicle_front_photo_url = CASE
      WHEN application_status = 'rejected' THEN NULL
      ELSE vehicle_front_photo_url
    END
  WHERE application_status IN ('approved', 'rejected')
     OR created_at < NOW() - INTERVAL '72 hours';

  RETURN v_paths;
END;
$$;

GRANT EXECUTE ON FUNCTION public.purge_expired_staging_documents() TO authenticated;

-- One-time immediate backfill for existing decided and >72h rows
UPDATE public.users u
SET verification_status = da.application_status
FROM public.driver_applications da
WHERE u.phone_number = da.phone_number
  AND da.application_status IN ('approved', 'rejected')
  AND u.verification_status IS DISTINCT FROM da.application_status;

UPDATE public.users
SET
  id_photo_url = NULL,
  profile_photo_url = CASE
    WHEN profile_photo_url LIKE 'storage://driver-documents/%' THEN NULL
    ELSE profile_photo_url
  END
WHERE verification_status IN ('approved', 'rejected')
   OR created_at < NOW() - INTERVAL '72 hours';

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
    WHEN application_status = 'rejected' THEN NULL
    ELSE profile_photo_url
  END,
  vehicle_front_photo_url = CASE
    WHEN application_status = 'rejected' THEN NULL
    ELSE vehicle_front_photo_url
  END
WHERE application_status IN ('approved', 'rejected')
   OR created_at < NOW() - INTERVAL '72 hours';
