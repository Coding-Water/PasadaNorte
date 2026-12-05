-- Remove superseded 6-argument set_driver_duty_status overload so only the hardened 7-argument version exists.
DROP FUNCTION IF EXISTS public.set_driver_duty_status(TEXT, BOOLEAN, DOUBLE PRECISION, DOUBLE PRECISION, TEXT, BOOLEAN);
