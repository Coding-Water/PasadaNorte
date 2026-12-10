import unittest
from datetime import datetime, timedelta, timezone
from unittest.mock import patch

import ml_forecasting.sync_ml_to_supabase as ml


class SyncMlTests(unittest.TestCase):
    def test_fallback_zones_map_gps_coordinates(self):
        code = ml.map_destination_to_zone(
            "Unknown Pin",
            list(ml.ZONES),
            dropoff_lat=18.1960,
            dropoff_lng=120.5936,
        )
        self.assertEqual(code, "Z01")

    def test_mase_zero_guard_on_flat_counts(self):
        base = datetime(2026, 12, 1, 8, 0, tzinfo=ml.PH_TZ)
        trips = [("Z01", base + timedelta(days=d)) for d in range(15)]
        preds, metrics = ml.train_evaluate_and_predict_live(trips, list(ml.ZONES), 8, 1, 0.0)
        self.assertEqual(metrics["mase"], 0.0)
        self.assertGreater(preds["Z01"], 0.0)

    def test_fetch_live_trips_raises_on_db_error(self):
        with patch.object(ml, "http_json", side_effect=RuntimeError("502 Bad Gateway")):
            with self.assertRaises(RuntimeError):
                ml.fetch_live_trips("https://example.supabase.co", "key", list(ml.ZONES))


if __name__ == "__main__":
    unittest.main()
