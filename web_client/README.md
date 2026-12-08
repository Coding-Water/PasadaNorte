# PasadaNorte Web Admin Portal (`web_client`)

Flutter Web administrative command center (`v1.1.3+5`) for Laoag City **MINC** and **TODA** administrators.

- **Live Deployment (GitHub Pages):** https://coding-water.github.io/PasadaNorte/

## Run & Verify Locally

```bash
cd web_client
flutter pub get
flutter run -d chrome
```

```bash
flutter analyze
flutter test
```

## Production Web Build

```bash
flutter build web --release --no-tree-shake-icons
```

Pushing changes under `web_client/` to `main` automatically deploys to GitHub Pages via [`.github/workflows/deploy_web_client.yml`](../.github/workflows/deploy_web_client.yml).

## Key Notes

- **Admin Auth:** Requires an authenticated Supabase user with `app_metadata.role === 'minc_admin'`.
- **SMS Gateway Health:** Polls the `sms-gate-status` Edge Function every 60 seconds and surfaces an active/offline badge in the header.
- **Documentation:** See the root [`README.md`](../README.md), [`DEPLOYMENT_CHECKLIST.md`](../DEPLOYMENT_CHECKLIST.md), and [`SECURITY_AND_BACKEND_HARDENING_ARCHITECTURE.md`](../SECURITY_AND_BACKEND_HARDENING_ARCHITECTURE.md).
