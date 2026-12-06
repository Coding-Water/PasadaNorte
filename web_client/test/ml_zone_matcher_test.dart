import 'package:flutter_test/flutter_test.dart';
import 'package:web_client/core/ml_zone_matcher.dart';

void main() {
  final sampleZones = <Map<String, dynamic>>[
    {
      'code': 'Z01',
      'name': 'Public Market',
      'keywords': 'market,public market,commercial',
      'lat': 18.19454,
      'lng': 120.59597,
      'radius': 350.0,
    },
    {
      'code': 'Z02',
      'name': 'MMSU CIT / CTE P. Gomez Campus',
      'keywords': 'mmsu,cit,cte,p. gomez,gomez',
      'lat': 18.20754,
      'lng': 120.59425,
      'radius': 350.0,
    },
  ];

  test('whole-word keyword matching does not match "cit" inside "Laoag City"', () {
    expect(
      MlZoneMatcher.matchDropoffToZone(
        zones: sampleZones,
        dropoffText: 'Barangay 6, Laoag City',
      ),
      isNull,
    );
    expect(
      MlZoneMatcher.matchDropoffToZone(
        zones: sampleZones,
        dropoffText: 'MMSU CIT Gate, Laoag City',
      ),
      'Z02',
    );
  });

  test('GPS radius matching maps inside-zone coords and returns null outside all zones', () {
    // Inside Z01 (~20m away)
    expect(
      MlZoneMatcher.matchDropoffToZone(
        zones: sampleZones,
        dropoffText: 'Ordinary Street Name',
        dropoffLat: 18.19470,
        dropoffLng: 120.59597,
      ),
      'Z01',
    );
    // Far outside all zones (~3 km north)
    expect(
      MlZoneMatcher.matchDropoffToZone(
        zones: sampleZones,
        dropoffText: 'MMSU CIT Gate',
        dropoffLat: 18.24000,
        dropoffLng: 120.59597,
      ),
      isNull,
    );
  });

  test('computeExpectedFare applies Laoag Ordinance 2023-005 regular and discounted rates', () {
    final reg = MlZoneMatcher.computeExpectedFare(
      distanceKm: 2.0,
      regFirstKm: 20.0,
      discFirstKm: 15.0,
      succKm: 3.0,
      fifthKmRate: 5.0,
      baseDistKm: 1.0,
    );
    final disc = MlZoneMatcher.computeExpectedFare(
      distanceKm: 2.0,
      regFirstKm: 20.0,
      discFirstKm: 15.0,
      succKm: 3.0,
      fifthKmRate: 5.0,
      baseDistKm: 1.0,
      isDiscounted: true,
    );
    expect(reg, 23.0);
    expect(disc, 18.0);
  });
}
