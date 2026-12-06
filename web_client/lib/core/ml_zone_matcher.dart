import 'dart:math';

/// Pure geographic + whole-word zone matcher and Laoag City Ordinance 2023-005
/// expected-fare calculator shared by the Web Command Center and its unit tests.
class MlZoneMatcher {
  static double haversineMeters(
    double lat1,
    double lng1,
    double lat2,
    double lng2,
  ) {
    const earthRadiusM = 6371000.0;
    final dLat = (lat2 - lat1) * pi / 180.0;
    final dLng = (lng2 - lng1) * pi / 180.0;
    final a = sin(dLat / 2) * sin(dLat / 2) +
        cos(lat1 * pi / 180.0) *
            cos(lat2 * pi / 180.0) *
            sin(dLng / 2) *
            sin(dLng / 2);
    return earthRadiusM * 2 * atan2(sqrt(a), sqrt(1 - a));
  }

  /// Matches a trip drop-off to a zone code.
  /// 1. If [dropoffLat] and [dropoffLng] are provided, returns the nearest zone
  ///    whose radius contains the point (or `null` if outside all zone circles).
  /// 2. Otherwise (older rows without GPS coords), falls back to whole-word
  ///    keyword matching so `"cit"` never matches `"Laoag City"`, returning
  ///    `null` if no zone matches.
  static String? matchDropoffToZone({
    required List<Map<String, dynamic>> zones,
    required String dropoffText,
    double? dropoffLat,
    double? dropoffLng,
    double defaultRadiusMeters = 350.0,
  }) {
    if (dropoffLat != null && dropoffLng != null) {
      String? bestCode;
      double bestDist = double.infinity;
      for (final z in zones) {
        final zLat = (z['lat'] as num?)?.toDouble();
        final zLng = (z['lng'] as num?)?.toDouble();
        if (zLat == null || zLng == null) continue;
        final radius = (z['radius'] as num?)?.toDouble() ?? defaultRadiusMeters;
        final distM = haversineMeters(dropoffLat, dropoffLng, zLat, zLng);
        if (distM <= radius && distM < bestDist) {
          bestDist = distM;
          bestCode = z['code']?.toString();
        }
      }
      return bestCode;
    }

    final text = dropoffText.toLowerCase().trim();
    if (text.isEmpty) return null;
    bool matchesWholeWord(String needle) => RegExp(
          '(?<![a-z0-9])${RegExp.escape(needle)}(?![a-z0-9])',
        ).hasMatch(text);

    for (final z in zones) {
      final code = z['code']?.toString() ?? '';
      if (code.isNotEmpty && matchesWholeWord(code.toLowerCase())) return code;
      final kwRaw = z['keywords']?.toString() ?? '';
      if (kwRaw.isNotEmpty) {
        for (final kw in kwRaw.split(',')) {
          final k = kw.trim().toLowerCase();
          if (k.isNotEmpty && matchesWholeWord(k)) return code;
        }
      }
    }
    return null;
  }

  /// Computes expected Laoag City Ordinance 2023-005 fare matching mobile's
  /// `FareCalculatorService` (including Student/Senior/PWD discounted first km).
  static double computeExpectedFare({
    required double distanceKm,
    required double regFirstKm,
    required double discFirstKm,
    required double succKm,
    required double fifthKmRate,
    required double baseDistKm,
    bool isDiscounted = false,
  }) {
    final firstKm = isDiscounted ? discFirstKm : regFirstKm;
    if (distanceKm <= baseDistKm) return firstKm;
    final tier1End = baseDistKm < 4.0 ? 4.0 : baseDistKm;
    final tier1Km = distanceKm.clamp(baseDistKm, tier1End) - baseDistKm;
    final tier2Km =
        distanceKm > tier1End ? distanceKm.clamp(tier1End, 8.0) - tier1End : 0.0;
    final extraKm = distanceKm > 8.0 ? distanceKm - 8.0 : 0.0;
    return double.parse(
      (firstKm + (tier1Km * succKm) + (tier2Km * fifthKmRate) + (extraKm * 15.0))
          .toStringAsFixed(2),
    );
  }
}
