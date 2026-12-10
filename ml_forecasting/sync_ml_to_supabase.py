"""
Hourly ML Demand Forecast & Evaluation Sync for PasadaNorte.

Designed to run via GitHub Actions (.github/workflows/ml_demand_refresh.yml)
using only the Python standard library. Reads live completed_trips from Supabase
and live Laoag City weather from Open-Meteo, builds zone-hour aggregates from real
user trips only (starting at 0), and upserts hourly forecasts into Supabase.
"""

import json
import math
import os
import re
import urllib.parse
import urllib.request
from collections import defaultdict
from datetime import datetime, timedelta, timezone

PH_TZ = timezone(timedelta(hours=8))

ZONES = [
    ("Z01", "Public Market & Commercial Complex", ["market", "public market", "commercial"], 18.1960, 120.5936, 400.0),
    ("Z02", "MMSU CIT / CTE P. Gomez Campus", ["mmsu", "cit", "cte", "p. gomez", "gomez"], 18.1945, 120.5880, 400.0),
    ("Z03", "Laoag Sinking Bell Tower & Plaza", ["bell tower", "plaza", "aurora", "gilbert"], 18.1977, 120.5934, 350.0),
    ("Z04", "Laoag City General Hospital (LCGH)", ["lcgh", "general hospital"], 18.1986, 120.6020, 400.0),
    ("Z05", "Gov. Roque B. Ablan Sr. Memorial Hospital", ["roque", "ablan", "memorial hospital"], 18.1989, 120.5973, 400.0),
    ("Z06", "Provincial Capitol & Aurora Park", ["capitol", "provincial"], 18.1979, 120.5924, 350.0),
    ("Z07", "Northwestern University (NWU Corridor)", ["northwestern", "nwu"], 18.1944, 120.5831, 450.0),
    ("Z08", "Robinsons Place / San Nicolas Boundary", ["robinsons", "san nicolas"], 18.1872, 120.5924, 500.0),
    ("Z09", "Gilbert Bridge North Approach", ["gilbert bridge", "bridge"], 18.1931, 120.5931, 350.0),
    ("Z10", "Laoag International Airport / Gabu", ["airport", "gabu"], 18.1781, 120.5315, 700.0),
]


def http_json(url: str, method: str = "GET", headers: dict | None = None, payload: object = None):
    data = None
    req_headers = dict(headers or {})
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        req_headers.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
    with urllib.request.urlopen(req, timeout=20) as resp:
        raw = resp.read().decode("utf-8")
        return json.loads(raw) if raw.strip() else None


def fetch_laoag_weather() -> tuple[float, float]:
    """Fetch live temperature (C) and rainfall (mm) for Laoag City via Open-Meteo."""
    url = (
        "https://api.open-meteo.com/v1/forecast"
        "?latitude=18.1972&longitude=120.5925&current=temperature_2m,rain"
    )
    try:
        res = http_json(url)
        current = res.get("current", {}) if isinstance(res, dict) else {}
        return float(current.get("temperature_2m", 29.0)), float(current.get("rain", 0.0))
    except Exception as exc:
        print(f"[weather] Fallback to dry baseline ({exc})")
        return 29.0, 0.0


def _haversine_meters(lat1: float, lng1: float, lat2: float, lng2: float) -> float:
    r = 6371000.0
    d_lat = math.radians(lat2 - lat1)
    d_lng = math.radians(lng2 - lng1)
    a = (
        math.sin(d_lat / 2) ** 2
        + math.cos(math.radians(lat1))
        * math.cos(math.radians(lat2))
        * math.sin(d_lng / 2) ** 2
    )
    return r * 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a))


def fetch_active_zones(
    supabase_url: str, service_key: str
) -> list[tuple[str, str, list[str], float | None, float | None, float]]:
    """Load admin-configured zones (with GPS center & radius) from Supabase laoag_zones."""
    endpoint = (
        f"{supabase_url.rstrip('/')}/rest/v1/laoag_zones"
        "?select=zone_code,zone_name,keywords,lat,lng,radius_meters&order=zone_code.asc"
    )
    headers = {
        "apikey": service_key,
        "Authorization": f"Bearer {service_key}",
    }
    try:
        rows = http_json(endpoint, headers=headers) or []
        if rows:
            parsed = []
            for r in rows:
                kws = [k.strip().lower() for k in str(r.get("keywords", "")).split(",") if k.strip()]
                lat = float(r["lat"]) if r.get("lat") is not None else None
                lng = float(r["lng"]) if r.get("lng") is not None else None
                radius = float(r["radius_meters"]) if r.get("radius_meters") is not None else 350.0
                parsed.append((str(r["zone_code"]), str(r["zone_name"]), kws, lat, lng, radius))
            return parsed
    except Exception as exc:
        print(f"[zones] Using default 10 zones ({exc})")
    return list(ZONES)


def _matches_whole_word(text: str, needle: str) -> bool:
    return re.search(rf"(?<![a-z0-9]){re.escape(needle)}(?![a-z0-9])", text) is not None


def map_destination_to_zone(
    dropoff_text: str,
    zones: list[tuple],
    dropoff_lat: float | None = None,
    dropoff_lng: float | None = None,
) -> str | None:
    if dropoff_lat is not None and dropoff_lng is not None:
        best_code = None
        best_dist = float("inf")
        any_geo_zone = False
        for z in zones:
            code, _, _, z_lat, z_lng, z_radius = (
                z if len(z) == 6 else (z[0], z[1], z[2], None, None, 350.0)
            )
            if z_lat is None or z_lng is None:
                continue
            any_geo_zone = True
            dist = _haversine_meters(dropoff_lat, dropoff_lng, z_lat, z_lng)
            if dist <= z_radius and dist < best_dist:
                best_dist = dist
                best_code = code
        if any_geo_zone:
            return best_code

    text = (dropoff_text or "").lower().strip()
    if not text:
        return None
    for z in zones:
        code, _, keywords = z[0], z[1], z[2]
        if _matches_whole_word(text, code.lower()) or any(
            _matches_whole_word(text, k) for k in keywords if k
        ):
            return code
    return None


def fetch_live_trips(
    supabase_url: str,
    service_key: str,
    zones: list[tuple],
) -> tuple[dict[str, int], list[tuple[str, datetime]], int]:
    """Fetch rolling 60-day completed_trips with Range pagination; raises on DB read failure."""
    now_utc = datetime.now(timezone.utc)
    window_start = (now_utc - timedelta(days=60)).isoformat()
    endpoint = (
        f"{supabase_url.rstrip('/')}/rest/v1/completed_trips"
        f"?select=dropoff_location,dropoff_lat,dropoff_lng,completed_at"
        f"&completed_at=gte.{urllib.parse.quote(window_start, safe='')}"
        f"&order=completed_at.desc"
    )
    rows: list[dict] = []
    page_size = 1000
    max_pages = 20
    for page in range(max_pages):
        start = page * page_size
        end = start + page_size - 1
        headers = {
            "apikey": service_key,
            "Authorization": f"Bearer {service_key}",
            "Range-Unit": "items",
            "Range": f"{start}-{end}",
        }
        batch = http_json(endpoint, headers=headers) or []
        if not isinstance(batch, list) or not batch:
            break
        rows.extend(batch)
        if len(batch) < page_size:
            break

    cutoff = now_utc - timedelta(hours=1)
    live_1h = {z[0]: 0 for z in zones}
    parsed_trips: list[tuple[str, datetime]] = []

    for row in rows:
        ts_raw = row.get("completed_at")
        if not ts_raw:
            continue
        try:
            ts = datetime.fromisoformat(str(ts_raw).replace("Z", "+00:00"))
            if ts.tzinfo is None:
                ts = ts.replace(tzinfo=timezone.utc)
        except ValueError:
            continue
        d_lat = float(row["dropoff_lat"]) if row.get("dropoff_lat") is not None else None
        d_lng = float(row["dropoff_lng"]) if row.get("dropoff_lng") is not None else None
        zone_code = map_destination_to_zone(
            str(row.get("dropoff_location", "")),
            zones,
            dropoff_lat=d_lat,
            dropoff_lng=d_lng,
        )
        if zone_code is None:
            continue
        parsed_trips.append((zone_code, ts.astimezone(PH_TZ)))
        if ts >= cutoff:
            live_1h[zone_code] += 1

    return live_1h, parsed_trips, len(rows)


def train_evaluate_and_predict_live(
    parsed_trips: list[tuple[str, datetime]],
    zones: list[tuple],
    hour_ph: int,
    is_weekday: int,
    rain_mm: float,
):
    """Aggregate real completed_trips into zone-hour counts; returns 0s until real trips accumulate."""
    if not parsed_trips:
        zero_preds = {z[0]: 0.0 for z in zones}
        zero_metrics = {
            "mase": 0.0,
            "rmse": 0.0,
            "wmape_percent": 0.0,
            "nonzero_mape_percent": 0.0,
            "training_records": 0,
        }
        return zero_preds, zero_metrics

    # Count trips per distinct (zone_code, date, hour) bucket observed in real usage
    zone_date_hour_counts = defaultdict(int)
    for code, ts_ph in parsed_trips:
        zone_date_hour_counts[(code, ts_ph.date(), ts_ph.hour)] += 1

    # Walk-forward chronological evaluation (no future or same-row leakage)
    past_sums = defaultdict(float)
    past_counts = defaultdict(int)
    prev_by_zone_hour = {}
    y_true, y_pred, y_naive = [], [], []
    ordered_buckets = sorted(zone_date_hour_counts.items(), key=lambda x: (x[0][1], x[0][2], x[0][0]))
    for (code, day, hr), cnt in ordered_buckets:
        wd = 1 if day.weekday() < 5 else 0
        key = (code, wd, hr)
        if past_counts[key] >= 1 and (code, hr) in prev_by_zone_hour:
            y_true.append(float(cnt))
            y_pred.append(round(past_sums[key] / past_counts[key], 2))
            y_naive.append(float(prev_by_zone_hour[(code, hr)]))
        past_sums[key] += cnt
        past_counts[key] += 1
        prev_by_zone_hour[(code, hr)] = cnt

    is_rainy_now = 1 if rain_mm > 2.0 else 0
    predictions = {}
    for z in zones:
        code = z[0]
        key = (code, is_weekday, hour_ph)
        if past_counts[key] > 0:
            val = past_sums[key] / past_counts[key]
            if is_rainy_now and val > 0:
                val = val * 1.15
        else:
            val = 0.0
        predictions[code] = round(max(0.0, val), 1)

    if len(y_true) >= 10:
        n_test = len(y_true)
        abs_err = [abs(yt - yp) for yt, yp in zip(y_true, y_pred)]
        sq_err = [(yt - yp) ** 2 for yt, yp in zip(y_true, y_pred)]
        naive_err = [abs(yt - yn) for yt, yn in zip(y_true, y_naive)]
        mae_model = sum(abs_err) / n_test
        naive_sum = sum(naive_err)
        mase = 0.0 if naive_sum == 0 else round(mae_model / (naive_sum / n_test), 4)
        rmse = round(math.sqrt(sum(sq_err) / n_test), 4)
        wmape = round((sum(abs_err) / max(1e-6, sum(y_true))) * 100.0, 2)
        active_apes = [abs(yt - yp) / yt for yt, yp in zip(y_true, y_pred) if yt >= 1.0]
        nonzero_mape = round((sum(active_apes) / max(1, len(active_apes))) * 100.0, 2)
    else:
        mase, rmse, wmape, nonzero_mape = 0.0, 0.0, 0.0, 0.0

    metrics = {
        "mase": mase,
        "rmse": rmse,
        "wmape_percent": wmape,
        "nonzero_mape_percent": nonzero_mape,
        "training_records": len(zone_date_hour_counts),
    }
    return predictions, metrics


def upsert_supabase(supabase_url: str, service_key: str, table: str, rows: list[dict]):
    endpoint = f"{supabase_url.rstrip('/')}/rest/v1/{table}"
    headers = {
        "apikey": service_key,
        "Authorization": f"Bearer {service_key}",
        "Prefer": "resolution=merge-duplicates,return=minimal",
    }
    http_json(endpoint, method="POST", headers=headers, payload=rows)


def main():
    supabase_url = os.environ["SUPABASE_URL"]
    service_key = os.environ["SUPABASE_SERVICE_ROLE_KEY"]

    now_ph = datetime.now(PH_TZ)
    hour_ph = now_ph.hour
    is_weekday = 1 if now_ph.weekday() < 5 else 0

    temp_c, rain_mm = fetch_laoag_weather()
    active_zones = fetch_active_zones(supabase_url, service_key)
    live_1h, parsed_trips, total_live_trips = fetch_live_trips(supabase_url, service_key, active_zones)

    predictions, metrics = train_evaluate_and_predict_live(
        parsed_trips, active_zones, hour_ph, is_weekday, rain_mm
    )

    now_iso = datetime.now(timezone.utc).isoformat()
    forecast_rows = []
    for z in active_zones:
        code, name = z[0], z[1]
        base_pred = predictions.get(code, 0.0)
        blended = 0.0 if total_live_trips == 0 else round(
            0.70 * base_pred + 0.30 * live_1h[code], 1
        )
        forecast_rows.append(
            {
                "zone_code": code,
                "zone_name": name,
                "forecast_hour": hour_ph,
                "predicted_demand": blended,
                "live_1h_requests": live_1h[code],
                "weather_rain_mm": round(rain_mm, 2),
                "model_version": "live-only-v1",
                "updated_at": now_iso,
            }
        )

    upsert_supabase(supabase_url, service_key, "zone_demand_forecasts", forecast_rows)
    upsert_supabase(
        supabase_url,
        service_key,
        "ml_model_metrics",
        [
            {
                "id": "latest",
                "mase": metrics["mase"],
                "rmse": metrics["rmse"],
                "wmape_percent": metrics["wmape_percent"],
                "nonzero_mape_percent": metrics["nonzero_mape_percent"],
                "total_live_trips": total_live_trips,
                "training_records": metrics["training_records"],
                "data_source": "live_supabase_only",
                "updated_at": now_iso,
            }
        ],
    )
    print(
        f"Synced {len(active_zones)} zones for PH hour {hour_ph:02d}:00 "
        f"(temp={temp_c}C, rain={rain_mm}mm, live_trips_total={total_live_trips})."
    )


if __name__ == "__main__":
    main()
