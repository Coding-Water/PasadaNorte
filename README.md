# PasadaNorte — Laoag City Paratransit Dispatch & Regulation Platform

[![Flutter](https://img.shields.io/badge/Flutter-3.x-02569B?logo=flutter)](https://flutter.dev)
[![Dart](https://img.shields.io/badge/Dart-3.x-0175C2?logo=dart)](https://dart.dev)
[![Supabase PostGIS](https://img.shields.io/badge/Supabase-PostGIS-3ECF8E?logo=supabase)](https://supabase.com)
[![Web Admin](https://img.shields.io/badge/Web%20Portal-GitHub%20Pages-16A34A?logo=githubpages)](https://coding-water.github.io/PasadaNorte/)
[![Android APK](https://img.shields.io/badge/Android%20APK-GitHub%20Releases-2563EB?logo=android)](https://github.com/Coding-Water/PasadaNorte/releases)
[![ISO/IEC 25010](https://img.shields.io/badge/Standard-ISO%2FIEC%2025010-orange)](#)
[![Compliance](https://img.shields.io/badge/Ordinance-Laoag%20City%202023--005-green)](#)

> **PasadaNorte** is a smart paratransit ride-hailing, digital terminal queueing (**Digital Pila**), on-device 1:1 face verification, and passenger tricycle demand forecasting platform built for **Laoag City, Ilocos Norte** (Case Study Revision 8). It connects a **Flutter Mobile Client** (Passengers & Tricycle Drivers) with **PasadaNorte Admin** (Flutter Web portal for TODA & MINC administrators), backed by **Supabase PostgreSQL/PostGIS**, **Deno Edge Functions**, **WebRTC Wi-Fi/Data voice calling**, **Android SMS Gateway**, and **GitHub Actions CI/CD**.

- **Live Web Admin Portal (`v1.1.4+6`):** https://coding-water.github.io/PasadaNorte/
- **Versioned Production Android APKs (`v1.1.16+18`):** https://github.com/Coding-Water/PasadaNorte/releases

---

## Implementation Progress Overview

**Production Readiness:** `100%` (Zero-fee civic stack: OpenStreetMap + Valhalla/OSRM + Supabase + WebRTC + Android SMS Gateway)

| Module / Subsystem | Status | Key Highlights |
| :--- | :--- | :--- |
| **1. Mobile Onboarding & Phone Uniqueness** | Production Ready | Unique `phone_number` across `users` & `driver_applications`, live SMS OTP enabled (`kEnableSmsOtp = true` with 6-digit paste & fail-closed verification), review-locked status screens with Sign Out, multi-item resubmission via `SECURITY DEFINER` RPCs, responsive `480px` phone/tablet layout |
| **2. On-Device 1:1 Face Biometrics & Liveness** | Production Ready | Dark biometric viewfinder (`face_scan_screen.dart`), Google ML Kit (`FaceDetectorMode.accurate`) + **MobileFaceNet TFLite (192D)** with isolate JPEG decoding, phone-tilt rejection (`roll <= 20°`), consecutive-frame head yaw (`>= 18°`) + blink verification, scoped signed-URL ID portrait download (`get-applicant-doc-url`) |
| **3. Android SMS Gateway & Edge Functions** | Production Ready | **6** live Deno Edge Functions: atomic OTP (`send-otp-sms`, `verify-otp-sms`), admin notices (`send-sms-notice`), 60s gateway health (`sms-gate-status`), scoped applicant doc URLs (`get-applicant-doc-url`), and hourly RA 10173 `purge-expired-biometrics` — all with 8s gateway timeouts and `app_metadata.role === 'minc_admin'` guards |
| **4. PasadaNorte Admin (Web Portal)** | Production Ready | Zero mock/demo rows, **Live On-Road Dispatch Telemetry** (driver, passenger, route, GPS, live stage), **10s standby auto-refresh** when idle, 4 Analytics tabs (`Overview`, `Pila & Fleet`, `Demand`, `Fare & Export`), live pending badges, side-by-side 1:1 ID/Selfie inspection, **RA 10173 72-hour staging ID purge**, live GitHub Pages deployment |
| **5. Multi-Driver Digital Pila & Live Dispatch** | Production Ready | Admin-calibrated terminal geofences (`10–150m`, `<= 5 km/h`, `>= 30s` dwell), `supabase_realtime`-synced multi-driver FIFO ordering (`pila_joined_at ASC`), instant skip-cascade (`#1` → `#2`), atomic `claim_ride_request`, per-ride Realtime channels, and 60s passenger search timeout with one-tap retry |
| **6. Service Geofence & Ord. 2023-005 Fare Matrix** | Production Ready | Hard Ilocos Norte geofence, Laoag City Ord. 2023-005 brackets (1st km: **₱20 Regular / ₱15 Student·Senior·PWD / ₱10 Children 5–12 yrs**; **+₱3/km** 2nd–4th km; **+₱5/km** 5th+ km; **1.25×** PasaDeliver), cash-only checkout, customer-defined Saved Address quick chips (`Home`, `Work`, `School`) |
| **7. Driver Navigation HUD, Rerouting & Safety** | Production Ready | Hands-free auto-follow camera (RA 10913), silent auto-reroute (`> 38m`) synced live to the passenger's map, **Driver & Passenger Emergency SOS** beacons, real **WebRTC Wi-Fi/Data voice calling** with Android earpiece/loudspeaker toggle + cellular dialer fallback, automatic non-blocking offline banner |
| **8. 10-Zone Spatial Map & Hourly ML Forecast** | Production Ready | Dual-mode heatmap (`Live 1h` vs `ML Forecast`), GPS-first + whole-word zone matching (`laoag_zones`), hourly GitHub Actions sync + RA 10173 biometric purge (`ml_demand_refresh.yml`), $k \ge 5$ low-count cell suppression |
| **9. CI/CD, Security Hardening & Automated Tests** | Production Ready | **29** Supabase SQL migrations (5 Security Pillars, `app_metadata`-only RBAC, narrow mobile RPCs, atomic OTP RPCs, live dispatch telemetry), 3 GitHub Actions workflows (web CI gated on `flutter analyze` + `flutter test`), `0` analyzer issues, **76/76** mobile + **5/5** web + **3/3** Python ML tests passing |
| **10. Resilient Multi-Provider Maps & Routing** | Production Ready | `ResilientCachedTileProvider` (`pasadanorte_map_tiles_v2` disk cache, Google `mt0`–`mt3`, OpenStreetMap & Esri fallbacks — zero API-key watermarks), Valhalla/OSRM road routing, curated `laoag_locations` |

---

## System Architecture

```
                       ┌────────────────────────────────────────────────────────┐
                       │         PasadaNorte Admin (Laoag MINC & TODA)          │
                       │    (web_client — Flutter Web / GitHub Pages Live)      │
                       │                                                        │
                       │  • Driver & Passenger Applications (Side-by-Side 1:1)  │
                       │  • SMS-Gate Active/Offline Heartbeat Pill (60s poll)   │
                       │  • TODA Pila Map Builder & Per-Station Calibration     │
                       │  • Laoag 10-Zone Interactive Map & Heatmap (k >= 5)    │
                       │  • Live Dispatch Audit & Anti-Overcharging Sentinel    │
                       │  • Live On-Road Dispatches & Emergency SOS Sentinel    │
                       │  • 10s Idle Standby Auto-Refresh & Incident History    │
                       │  • Live (1h) & Hourly GitHub ML Demand Forecasts       │
                       └───────────────────────────▲────────────────────────────┘
                                                   │
                                  Real-Time WebSocket, RLS & PostGIS
                                                   │
                       ┌───────────────────────────┴────────────────────────────┐
                       │           Supabase Cloud Backend (PostgreSQL)          │
                       │  • 29 SQL Migrations (5 Security Pillars + Telemetry)  │
                       │  • SECURITY DEFINER RPCs (OTP, Claims, Duty, Telemetry)│
                       │  • 6 Deno Edge Functions (app_metadata RBAC guarded):  │
                       │      send-otp-sms · verify-otp-sms · send-sms-notice   │
                       │      sms-gate-status · purge-expired-biometrics        │
                       │      get-applicant-doc-url                             │
                       │  • Private Storage Buckets + 5-min Signed URLs         │
                       │  • Dynamic TODA Pilas, 10 Zones & Ordinance 2023-005   │
                       └─────────────▲───────────────────────────▲──────────────┘
                                     │                           │
                        Android SMS Gateway                Flutter Mobile Client
                      (api.sms-gate.app Cloud)             (Android Production APK)
                                     │                           │
              ┌──────────────────────┴──────┐    ┌───────────────┴───────────────────────┐
              ▼                             ▼    ▼                                       ▼
 ┌─────────────────────────┐  ┌──────────────────────────────────┐  ┌──────────────────────────────────┐
 │   Spare Android Phone   │  │     Mobile Driver Experience     │  │    Mobile Passenger Experience   │
 │                         │  │                                  │  │                                  │
 │ • Real PH SIM OTP SMS   │  │ • Mandatory 4-Angle Vehicle Docs │  │ • Avatar or Real Photo Selection │
 │ • Approval/Resubmit SMS │  │ • On-Device ML Kit + MobileFace  │  │ • On-Device ML Kit + MobileFace  │
 │ • Ping Heartbeat Status │  │ • Real-Time Multi-Driver FIFO    │  │ • <= 1hr Review & Multi-Resubmit │
 └─────────────────────────┘  │ • Live Admin-Pinned TODA Pilas   │  │ • Ord. 2023-005 Cash-Only Bill   │
                              │ • Hands-Free HUD & Live Reroute  │  │ • Live Reroute Tracking & 60s UI │
                              │ • WebRTC Call + Auto Offline HUD │  │ • WebRTC Wi-Fi/Data Voice Call   │
                              └──────────────────────────────────┘  └──────────────────────────────────┘
```

---

## Project Repository Structure

```
PasadaNorte/
├── mobile_client/                    # Commuter & Driver Flutter Application (v1.1.16+18)
│   ├── android/app/proguard-rules.pro# ML Kit & Firebase ComponentRegistrar R8 keep rules
│   ├── assets/models/                # mobilefacenet.tflite (192D on-device face embeddings)
│   ├── lib/
│   │   ├── core/services/            # FaceVerificationService, SupabaseService, LocationService, TodaQueueService, WebRtcCallService, ResilientCachedTileProvider, SessionCacheService, SystemNotificationService
│   │   ├── features/auth/views/      # PhoneInput, OTP, RoleSelection, UserDetails, IdUpload, FaceScan, DriverChecklist, Driver/Passenger Status
│   │   ├── features/driver/views/    # DriverMapDutyScreen, DriverActiveTripScreen, DriverAccountScreen, DriverActivityScreen
│   │   └── features/rider/views/     # PassengerServiceHubScreen, RiderMapBookingScreen, BillSummaryCheckoutScreen, LiveRideTrackingScreen, DriverVoiceCallScreen
│   ├── test/                         # 16 test suites (76 unit & widget tests)
│   └── pubspec.yaml
├── web_client/                       # PasadaNorte Admin Portal (Flutter Web, v1.1.4+6)
│   ├── lib/
│   │   ├── main.dart                 # Admin shell, 10s idle auto-refresh, SMS-Gate heartbeat & SOS/dispatch sentinel
│   │   ├── core/ml_zone_matcher.dart # GPS-first + whole-word zone matcher & Ord. 2023-005 calculator
│   │   ├── sections/                 # analytics_ml_section, applications_section, operations_section
│   │   ├── theme/web_theme.dart      # High-contrast Light Mode design tokens & table/card themes
│   │   └── utils/staging_retention.dart
│   ├── test/                         # 2 test suites (5 unit & widget tests)
│   └── pubspec.yaml
├── supabase/
│   ├── functions/                    # send-otp-sms, verify-otp-sms, send-sms-notice, sms-gate-status, purge-expired-biometrics, get-applicant-doc-url, _shared/sms_gate.ts
│   └── migrations/                   # 29 PostgreSQL/PostGIS & RLS migrations
├── ml_forecasting/                   # Hourly Supabase ML sync (sync_ml_to_supabase.py), unit tests (test_sync_ml.py) & Laoag POI seed SQL
├── .github/workflows/
│   ├── build_versioned_apk.yml       # Automated versioned Android APK build & GitHub Releases publisher
│   ├── deploy_web_client.yml         # Automated Flutter Web build & GitHub Pages deployment
│   └── ml_demand_refresh.yml         # Hourly ML demand forecast sync to Supabase
├── DEPLOYMENT_CHECKLIST.md           # Pre-deployment audit & live status tracking table
├── SMS_GATEWAY_SETUP_GUIDE.md        # Android SMS Gateway (Cloud Server + Ping) setup guide
├── DEPLOYMENT_AND_PRODUCTION_READINESS_GUIDE.md
├── SECURITY_AND_BACKEND_HARDENING_ARCHITECTURE.md
└── README.md
```

---

## Getting Started

### Prerequisites
- [Flutter SDK](https://docs.flutter.dev/get-started/install) (`>= 3.3.0`) & Dart SDK (`>= 3.x`)
- Java 17 + Android Studio / VS Code (for Android APK builds)
- Supabase CLI (`npx supabase`) for deploying Edge Functions & SQL migrations

### 1. Run Mobile Client (Driver & Passenger)
```bash
cd mobile_client
flutter pub get
flutter run
```
> **Live SMS OTP:** Enabled by default (`const bool kEnableSmsOtp = true;` in `mobile_client/lib/features/auth/views/phone_input_screen.dart`). Ensure the Android SMS Gateway phone is online before live sign-up/login tests.

### 2. Run Web Admin Portal (MINC & TODA Admin)
```bash
cd web_client
flutter pub get
flutter run -d chrome
```

### 3. Deploy Supabase Migrations & Edge Functions
```bash
npx supabase db push --remote
npx supabase functions deploy send-otp-sms verify-otp-sms send-sms-notice sms-gate-status purge-expired-biometrics get-applicant-doc-url
```
See [`SMS_GATEWAY_SETUP_GUIDE.md`](SMS_GATEWAY_SETUP_GUIDE.md) for configuring `SMS_GATEWAY_URL`, `SMS_GATEWAY_USERNAME`, `SMS_GATEWAY_PASSWORD`, `PURGE_CRON_SECRET`, and Android Ping interval (`60s`).

---

## Security & Backend Hardening (The 5 Pillars)

1. **Pillar 1:** Supabase Row Level Security (RLS), `SECURITY DEFINER` RPCs for driver duty/claims/resubmissions, admin-only `SELECT` on operational/SOS/audit/trip tables, unique phone constraints, and immutable audit trails.
2. **Pillar 2:** Anti-GPS Spoofing & Mock Location Sentinel (`isMocked` hardware interception & FIFO Digital Pila protection).
3. **Pillar 3:** Commuter & Driver Privacy ($k \ge 5$ low-count heatmap suppression, private storage buckets, 5-minute signed URLs, and authenticated 72-hour staging image purge under RA 10173 & NPC Circular 2023-03).
4. **Pillar 4:** Role-Based Access Control (`app_metadata.role === 'minc_admin'` enforced server-side across SQL & Edge Functions), Anti-Privilege Escalation Triggers, and SHA-256 Hashed OTP Rate Limiting.
5. **Pillar 5:** Backend Resilience, GPS Velocity Sanity Check ($80\text{ km/h}$ ceiling), exponential backoff retry, and automatic non-blocking offline-reconnect banners on both idle duty and active trip screens.

Full Architecture & Migration Ledger: [`SECURITY_AND_BACKEND_HARDENING_ARCHITECTURE.md`](SECURITY_AND_BACKEND_HARDENING_ARCHITECTURE.md) | Pre-Deployment Audit: [`DEPLOYMENT_CHECKLIST.md`](DEPLOYMENT_CHECKLIST.md)

---

## Static Analysis & Automated Tests

```bash
cd mobile_client && flutter analyze
# Result: No issues found!

cd web_client && flutter analyze
# Result: No issues found!

cd mobile_client && flutter test
# Result: 76/76 tests passed!

cd web_client && flutter test
# Result: 5/5 tests passed!

python -m unittest ml_forecasting/test_sync_ml.py
# Result: 3/3 tests passed!
```

---

## Regulatory & Academic References
- **Laoag City Ordinance No. 2023-005:** Tricycle Fare Matrix & Student/Senior/PWD Discount Guidelines (Unit No. 1474 verified baseline).
- **Republic Act No. 10173:** Data Privacy Act of 2012 (Unbundled Opt-In Consent, $k \ge 5$ Suppression & Biometric Staging Deletion).
- **Republic Act No. 10913:** Anti-Distracted Driving Act (Hands-Free Camera Navigation).
- **NPC Advisory No. 2021-01 & Circular No. 2023-03:** National Privacy Commission Guidelines on Consent & Identification Cards.
- **ISO/IEC 25010:2023 & ISO/IEC 25019:2023:** Product Quality and Quality-in-Use (SQuaRE) Evaluation Standards.
- **ISO/IEC 19795-1:2021:** Biometric Performance Testing and Reporting (1:1 Face Verification).
