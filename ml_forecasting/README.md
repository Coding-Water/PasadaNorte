# PasadaNorte — Hourly ML Demand Forecast & Laoag Location Seed

This directory contains the automated hourly demand-forecasting sync script (run via GitHub Actions) and the Laoag City curated POI SQL seed.

## Files

| File | Purpose |
| :--- | :--- |
| `sync_ml_to_supabase.py` | Zero-dependency Python 3 script triggered hourly by `.github/workflows/ml_demand_refresh.yml`. Reads live `completed_trips` and admin-configured `laoag_zones` from Supabase plus live Laoag City weather from Open-Meteo, maps trips using GPS radius first with whole-word keyword fallback, runs causal walk-forward evaluation (`MASE`, `RMSE`, `WMAPE %`, `Non-Zero MAPE %`), and upserts hourly zone predictions into `zone_demand_forecasts` and `ml_model_metrics`. |
| `supabase_laoag_locations.sql` | Seed SQL populating curated Laoag City & Ilocos Norte landmarks into `public.laoag_locations` for zero-fee offline/online search and quick booking chips. |

## Running Locally

```bash
export SUPABASE_URL="https://<your-project>.supabase.co"
export SUPABASE_SERVICE_ROLE_KEY="<service-role-key>"
python3 ml_forecasting/sync_ml_to_supabase.py
```

- Uses Philippine Standard Time (`UTC+8`) for hourly zone-demand buckets.
- Starts cleanly at `0` demand when no live trips exist (zero synthetic/mock rows).
- Zone-hour cells with `< 5` forecasted trips are masked in both Mobile and Web heatmaps (`k < 5` disclosure control).
