-- Store dropoff GPS coordinates on completed trips so ML demand zones
-- match by real geographic radius instead of guessing from street names.
ALTER TABLE public.completed_trips
  ADD COLUMN IF NOT EXISTS dropoff_lat DOUBLE PRECISION,
  ADD COLUMN IF NOT EXISTS dropoff_lng DOUBLE PRECISION;
