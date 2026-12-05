-- Align fare_guide_table with verified City Ordinance No. 2023-005 Tricycle Fare Guide (Unit No. 1474):
-- Regular: ₱20.00 (1st km); Student (excl. graduate school) / PWD / Senior Citizen: ₱15.00;
-- Additional: +₱3.00/km for 2nd–4th km, +₱5.00/km for 5th+ km.

ALTER TABLE public.fare_guide_table
  ADD COLUMN IF NOT EXISTS fifth_km_onward_rate NUMERIC(6, 2) NOT NULL DEFAULT 5.00;

ALTER TABLE public.fare_guide_table
  ALTER COLUMN ordinance_label SET DEFAULT 'City Ordinance No. 2023-005 (₱20 Reg / ₱15 Disc; +₱3/km 2nd–4th km, +₱5/km 5th+ km)',
  ALTER COLUMN regular_first_km_fare SET DEFAULT 20.00,
  ALTER COLUMN discounted_first_km_fare SET DEFAULT 15.00,
  ALTER COLUMN succeeding_km_rate SET DEFAULT 3.00,
  ALTER COLUMN fifth_km_onward_rate SET DEFAULT 5.00,
  ALTER COLUMN base_distance_km SET DEFAULT 1.00,
  ALTER COLUMN statutory_discount_share_rate SET DEFAULT 0.00;

UPDATE public.fare_guide_table
SET
  ordinance_label = 'City Ordinance No. 2023-005 (₱20 Reg / ₱15 Disc; +₱3/km 2nd–4th km, +₱5/km 5th+ km)',
  regular_first_km_fare = 20.00,
  discounted_first_km_fare = 15.00,
  succeeding_km_rate = 3.00,
  fifth_km_onward_rate = 5.00,
  base_distance_km = 1.00,
  statutory_discount_share_rate = 0.00,
  updated_at = NOW();
