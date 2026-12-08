# PasadaNorte Mobile Client (`v1.1.15+17`)

Flutter mobile app for **Passengers** and **TODA Tricycle Drivers** in Laoag City, Ilocos Norte.

## Quick Commands

```bash
# Install dependencies
flutter pub get

# Run static analysis & automated tests (71 tests)
flutter analyze
flutter test

# Run on a connected Android device
flutter run

# Build production Android APK
flutter build apk --release
```

## Key Configuration
- **Live SMS OTP Toggle:** `const bool kEnableSmsOtp` in `lib/features/auth/views/phone_input_screen.dart` (`false` for rapid testing, set to `true` before production/live demo builds).
- **App Version Guard:** Keep `version:` in `pubspec.yaml` and `kAppVersion` in `lib/core/app_version.dart` identical (enforced by `test/app_version_test.dart`).
- **Voice Calling:** Uses WebRTC (`flutter_webrtc`) over Wi-Fi/Mobile Data with Android communication audio routing (earpiece/loudspeaker) and automatic cellular dialer fallback when offline.
