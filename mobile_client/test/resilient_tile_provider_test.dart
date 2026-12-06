import 'dart:async';
import 'dart:typed_data';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_client/core/services/resilient_tile_provider.dart';

void main() {
  group('ResilientCachedTileProvider Bug Tests', () {
    setUp(() {
      ResilientCachedTileProvider.resetHealthForTesting();
    });

    test('cacheKeyFor never collides between Streets and Satellite at same coordinates', () {
      const coords = TileCoordinates(54721, 29398, 16);
      final streetKey = ResilientCachedTileProvider.cacheKeyFor(
        'https://mt1.google.com/vt/lyrs=m&x=54721&y=29398&z=16',
        coords,
      );
      final satKey = ResilientCachedTileProvider.cacheKeyFor(
        'https://mt1.google.com/vt/lyrs=y&x=54721&y=29398&z=16',
        coords,
      );

      expect(streetKey, isNot(equals(satKey)));
      expect(streetKey, contains('_str_'));
      expect(satKey, contains('_sat_'));
    });

    test('isValidImageBytes accepts valid 67B/103B PNGs and rejects HTML or truncated bytes', () {
      final htmlBytes = Uint8List.fromList(
        ('<html><body><h1>502 Bad Gateway</h1>' * 6).codeUnits,
      );
      expect(ResilientCachedTileProvider.isValidImageBytes(htmlBytes), isFalse);

      final truncatedPng = Uint8List(66)
        ..[0] = 0x89
        ..[1] = 0x50
        ..[2] = 0x4E
        ..[3] = 0x47;
      expect(ResilientCachedTileProvider.isValidImageBytes(truncatedPng), isFalse);

      final minPng = Uint8List(67)
        ..[0] = 0x89
        ..[1] = 0x50
        ..[2] = 0x4E
        ..[3] = 0x47;
      expect(ResilientCachedTileProvider.isValidImageBytes(minPng), isTrue);

      final coastalOsmPng = Uint8List(103)
        ..[0] = 0x89
        ..[1] = 0x50
        ..[2] = 0x4E
        ..[3] = 0x47;
      expect(ResilientCachedTileProvider.isValidImageBytes(coastalOsmPng), isTrue);

      final validJpg = Uint8List(256)
        ..[0] = 0xFF
        ..[1] = 0xD8
        ..[2] = 0xFF;
      expect(ResilientCachedTileProvider.isValidImageBytes(validJpg), isTrue);
    });

    test('resolveCandidateUrls shards Google mt0-mt3 and appends Carto + OSM or Esri fallbacks', () {
      // (437768 + 235184) & 3 == 0 -> mt0 / a.basemaps.cartocdn.com
      const z19Even = TileCoordinates(437768, 235184, 19);
      final streetCandidates = ResilientCachedTileProvider.resolveCandidateUrls(
        'https://mt1.google.com/vt/lyrs=m&x=437768&y=235184&z=19',
        z19Even,
      );
      expect(streetCandidates, [
        'https://mt0.google.com/vt/lyrs=m&x=437768&y=235184&z=19',
        'https://a.basemaps.cartocdn.com/rastertiles/voyager/19/437768/235184.png',
        'https://tile.openstreetmap.org/19/437768/235184.png',
      ]);

      // (437769 + 235184) & 3 == 1 -> mt1 / b.basemaps.cartocdn.com
      const z19Odd = TileCoordinates(437769, 235184, 19);
      final oddCandidates = ResilientCachedTileProvider.resolveCandidateUrls(
        'https://mt1.google.com/vt/lyrs=m&x=437769&y=235184&z=19',
        z19Odd,
      );
      expect(oddCandidates.first, 'https://mt1.google.com/vt/lyrs=m&x=437769&y=235184&z=19');
      expect(
        oddCandidates[1],
        'https://b.basemaps.cartocdn.com/rastertiles/voyager/19/437769/235184.png',
      );

      final satCandidates = ResilientCachedTileProvider.resolveCandidateUrls(
        'https://mt1.google.com/vt/lyrs=y&x=437768&y=235184&z=19',
        z19Even,
      );
      expect(satCandidates, [
        'https://mt0.google.com/vt/lyrs=y&x=437768&y=235184&z=19',
        'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/18/117592/218884',
      ]);
    });

    test('resolveFallbackUrl returns Carto Voyager for Streets and clamped Esri for Satellite', () {
      const z19 = TileCoordinates(437768, 235184, 19);
      final streetFallback = ResilientCachedTileProvider.resolveFallbackUrl(
        'https://mt1.google.com/vt/lyrs=m&x=437768&y=235184&z=19',
        z19,
      );
      expect(
        streetFallback,
        'https://a.basemaps.cartocdn.com/rastertiles/voyager/19/437768/235184.png',
      );

      final satFallback = ResilientCachedTileProvider.resolveFallbackUrl(
        'https://mt1.google.com/vt/lyrs=y&x=437768&y=235184&z=19',
        z19,
      );
      expect(
        satFallback,
        'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/18/117592/218884',
      );
    });

    test('circuit breaker enters 60s cooldown after 3 failures and clears on expiry or success', () {
      const url = 'https://mt1.google.com/vt/lyrs=m&x=54721&y=29398&z=16';
      final t0 = DateTime.utc(2026, 12, 6, 0, 0, 0);

      ResilientCachedTileProvider.recordProviderOutcome(url, success: false, now: t0);
      ResilientCachedTileProvider.recordProviderOutcome(url, success: false, now: t0);
      expect(ResilientCachedTileProvider.isProviderInCooldown(url, now: t0), isFalse);

      ResilientCachedTileProvider.recordProviderOutcome(url, success: false, now: t0);
      expect(
        ResilientCachedTileProvider.isProviderInCooldown(
          url,
          now: t0.add(const Duration(seconds: 30)),
        ),
        isTrue,
      );
      expect(
        ResilientCachedTileProvider.isProviderInCooldown(
          url,
          now: t0.add(const Duration(seconds: 61)),
        ),
        isFalse,
      );

      // Success immediately clears failure state & cooldown
      for (int i = 0; i < 3; i++) {
        ResilientCachedTileProvider.recordProviderOutcome(url, success: false, now: t0);
      }
      expect(ResilientCachedTileProvider.isProviderInCooldown(url, now: t0), isTrue);
      ResilientCachedTileProvider.recordProviderOutcome(url, success: true, now: t0);
      expect(ResilientCachedTileProvider.isProviderInCooldown(url, now: t0), isFalse);
    });

    test('triggerReload emits on resetStream', () async {
      final completer = Completer<void>();
      final sub = ResilientCachedTileProvider.resetStream.listen((_) {
        if (!completer.isCompleted) completer.complete();
      });
      addTearDown(sub.cancel);

      ResilientCachedTileProvider.triggerReload();
      await completer.future.timeout(const Duration(seconds: 2));
    });

    test('deduplicateInFlight resolves without self-deadlocking in whenComplete and clears entry afterwards', () async {
      int calls = 0;
      Future<Uint8List> loader() async {
        calls++;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return Uint8List.fromList([calls, 2, 3, 4]);
      }

      final f1 = ResilientCachedTileProvider.deduplicateInFlight('tile-1', loader);
      final f2 = ResilientCachedTileProvider.deduplicateInFlight('tile-1', loader);
      final results = await Future.wait([f1, f2]).timeout(const Duration(seconds: 1));
      expect(calls, 1);
      expect(results[0], Uint8List.fromList([1, 2, 3, 4]));
      expect(results[1], Uint8List.fromList([1, 2, 3, 4]));

      // Entry was removed after completion, so a subsequent call invokes loader again
      final r3 = await ResilientCachedTileProvider.deduplicateInFlight('tile-1', loader)
          .timeout(const Duration(seconds: 1));
      expect(calls, 2);
      expect(r3, Uint8List.fromList([2, 2, 3, 4]));
    });

    test('provider initializes non-empty User-Agent header for OSM compliance', () {
      expect(
        ResilientCachedTileProvider.instance.headers['User-Agent'],
        contains('ph.laoag.pasadanorte'),
      );
    });
  });
}
