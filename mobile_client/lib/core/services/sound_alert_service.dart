import 'package:flutter/services.dart';

/// Provides audio cues and haptic alerts for driver dispatch events.
class SoundAlertService {
  /// Plays system alert sound and heavy haptic feedback when a dispatch offer arrives.
  static Future<void> playDispatchOfferChime() async {
    try {
      await SystemSound.play(SystemSoundType.alert);
      await HapticFeedback.heavyImpact();
    } catch (_) {}
  }

  /// No-op retained for callers stopping alert feedback on dialog close.
  static Future<void> stop() async {}
}
