import 'dart:convert';
import 'dart:math';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'supabase_service.dart';

class LocationPoint {
  final double latitude;
  final double longitude;
  final String name;
  final String zoneCode;

  const LocationPoint({
    required this.latitude,
    required this.longitude,
    required this.name,
    this.zoneCode = 'Z01',
  });

  LatLng get latLng => LatLng(latitude, longitude);
}

class RouteResult {
  final double distanceKm;
  final int durationMinutes;
  final List<LatLng> polylinePoints;
  final bool isRoadRoute;

  const RouteResult({
    required this.distanceKm,
    required this.durationMinutes,
    required this.polylinePoints,
    required this.isRoadRoute,
  });
}

class LocationService {
  // Default residential GPS coordinate in downtown Laoag City
  // (Gen. Segundo Ave cor. Paco Roman / Lagasca St, Brgy. 9 Santa Angela, Laoag City)
  static LocationPoint cachedUserHomeLocation = const LocationPoint(
    name: 'My Location (Gen. Segundo Ave cor. Lagasca St, Brgy. 9, Laoag City)',
    latitude: 18.1978,
    longitude: 120.5944,
    zoneCode: 'GPS',
  );

  // Anti-GPS Spoofing & Mock Location Sentinel (Pillar 2 - Security Hardening)
  static bool isMockLocationDetected = false;
  static bool simulatedMockGpsForTesting = false;

  /// Returns true if either the underlying hardware location provider flagged mock coordinates
  /// or testing simulation is currently enabled.
  static bool get hasMockLocationViolation =>
      isMockLocationDetected || simulatedMockGpsForTesting;

  /// Actively samples current hardware GPS to verify location authenticity against fake GPS apps.
  static Future<bool> verifyLocationAuthenticity() async {
    try {
      final pos = await getCurrentValidGpsPosition();
      if (pos != null) {
        isMockLocationDetected = pos.isMocked;
      }
    } catch (_) {}
    return !hasMockLocationViolation;
  }

  /// Requests permission if needed and returns the freshest hardware GPS position,
  /// falling back to the last known position if a live fix times out.
  static Future<Position?> getCurrentValidGpsPosition() async {
    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) return null;

      LocationPermission perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
      if (perm != LocationPermission.always &&
          perm != LocationPermission.whileInUse) {
        return null;
      }

      Position? pos;
      try {
        pos = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high,
          timeLimit: const Duration(seconds: 12),
        );
      } catch (_) {
        pos = await Geolocator.getLastKnownPosition();
      }
      if (pos != null) {
        isMockLocationDetected = pos.isMocked;
      }
      return pos;
    } catch (_) {
      return null;
    }
  }

  // Hard Service-Area Geofence: Ilocos Norte Province (blocks outside PH, Manila, Vigan/Ilocos Sur, Hong Kong)
  static const double serviceMinLat = 17.8800;
  static const double serviceMaxLat = 18.6600;
  static const double serviceMinLng = 120.4200;
  static const double serviceMaxLng = 120.9600;

  static bool isWithinServiceArea(double lat, double lng) {
    return lat >= serviceMinLat &&
        lat <= serviceMaxLat &&
        lng >= serviceMinLng &&
        lng <= serviceMaxLng;
  }

  // Viewbox for Ilocos Norte service area (left, top, right, bottom)
  // viewbox=lon_min,lat_max,lon_max,lat_min
  static const String _ilocosNorteViewbox =
      '120.4200,18.6600,120.9600,17.8800';

  // Approved neighboring Ilocos Norte municipal hubs & curated POIs for instant offline & online search
  static List<LocationPoint> get suggestedPlaces => [
        ...laoagComprehensiveGazetteer.take(6),
        ...ilocosNorteMunicipalHubs.where((p) =>
            p.name.startsWith('Robinsons') ||
            p.name.startsWith('Bacarra Town') ||
            p.name.startsWith('Paoay Church') ||
            p.name.startsWith('Batac City') ||
            p.name.startsWith('Bangui Windmills') ||
            p.name.startsWith('Pagudpud Town')),
      ];

  static const List<LocationPoint> ilocosNorteMunicipalHubs = [
    // San Nicolas
    LocationPoint(
      name: 'Robinsons Place Ilocos, San Nicolas, Ilocos Norte',
      latitude: 18.1794,
      longitude: 120.5929,
      zoneCode: 'IN-SN',
    ),
    LocationPoint(
      name: 'San Nicolas Public Market & Town Plaza, San Nicolas, Ilocos Norte',
      latitude: 18.1731,
      longitude: 120.5947,
      zoneCode: 'IN-SN',
    ),
    LocationPoint(
      name: 'Valdez Center & Venvi IT Park, San Nicolas, Ilocos Norte',
      latitude: 18.1819,
      longitude: 120.5906,
      zoneCode: 'IN-SN',
    ),
    // Bacarra
    LocationPoint(
      name: 'Bacarra Town Plaza & Public Market, Bacarra, Ilocos Norte',
      latitude: 18.2533,
      longitude: 120.6119,
      zoneCode: 'IN-BAC',
    ),
    LocationPoint(
      name: 'Bacarra Domeless Bell Tower & St. Andrew Church, Bacarra, Ilocos Norte',
      latitude: 18.2539,
      longitude: 120.6111,
      zoneCode: 'IN-BAC',
    ),
    LocationPoint(
      name: 'Bacarra Municipal Hall & Bus Stop, Bacarra, Ilocos Norte',
      latitude: 18.2528,
      longitude: 120.6125,
      zoneCode: 'IN-BAC',
    ),
    // Sarrat
    LocationPoint(
      name: 'Sarrat Town Plaza & Santa Monica Church, Sarrat, Ilocos Norte',
      latitude: 18.1578,
      longitude: 120.6461,
      zoneCode: 'IN-SAR',
    ),
    LocationPoint(
      name: 'Sarrat Public Market & Terminal, Sarrat, Ilocos Norte',
      latitude: 18.1569,
      longitude: 120.6453,
      zoneCode: 'IN-SAR',
    ),
    // Paoay
    LocationPoint(
      name: 'Paoay Church (San Agustin) & Plaza, Paoay, Ilocos Norte',
      latitude: 18.0614,
      longitude: 120.5217,
      zoneCode: 'IN-PAO',
    ),
    LocationPoint(
      name: 'Paoay Sand Dunes (Suba), Paoay, Ilocos Norte',
      latitude: 18.1208,
      longitude: 120.5175,
      zoneCode: 'IN-PAO',
    ),
    LocationPoint(
      name: 'Malacañang of the North (Paoay Lake), Paoay, Ilocos Norte',
      latitude: 18.1114,
      longitude: 120.5389,
      zoneCode: 'IN-PAO',
    ),
    LocationPoint(
      name: 'Paoay Public Market & Town Center, Paoay, Ilocos Norte',
      latitude: 18.0625,
      longitude: 120.5203,
      zoneCode: 'IN-PAO',
    ),
    // Batac City
    LocationPoint(
      name: 'Batac City Riverside & MMSU Main Campus, Batac, Ilocos Norte',
      latitude: 18.0556,
      longitude: 120.5639,
      zoneCode: 'IN-BAT',
    ),
    LocationPoint(
      name: 'Mariano Marcos Memorial Hospital & Medical Center (MMMH&MC), Batac, Ilocos Norte',
      latitude: 18.0611,
      longitude: 120.5586,
      zoneCode: 'IN-BAT',
    ),
    LocationPoint(
      name: 'Batac Public Market & Bus Terminal, Batac, Ilocos Norte',
      latitude: 18.0542,
      longitude: 120.5647,
      zoneCode: 'IN-BAT',
    ),
    LocationPoint(
      name: 'Marcos Museum & Mausoleum, Batac, Ilocos Norte',
      latitude: 18.0553,
      longitude: 120.5656,
      zoneCode: 'IN-BAT',
    ),
    // Currimao
    LocationPoint(
      name: 'Currimao Port & Seaport Terminal, Currimao, Ilocos Norte',
      latitude: 18.0156,
      longitude: 120.4839,
      zoneCode: 'IN-CUR',
    ),
    LocationPoint(
      name: 'Currimao Town Plaza & Public Market, Currimao, Ilocos Norte',
      latitude: 18.0189,
      longitude: 120.4864,
      zoneCode: 'IN-CUR',
    ),
    // Dingras & Solsona
    LocationPoint(
      name: 'Dingras Town Plaza & Public Market, Dingras, Ilocos Norte',
      latitude: 18.1039,
      longitude: 120.6994,
      zoneCode: 'IN-DIN',
    ),
    LocationPoint(
      name: 'Dingras District Hospital, Dingras, Ilocos Norte',
      latitude: 18.1014,
      longitude: 120.6967,
      zoneCode: 'IN-DIN',
    ),
    LocationPoint(
      name: 'Solsona Town Plaza & Public Market, Solsona, Ilocos Norte',
      latitude: 18.0964,
      longitude: 120.7711,
      zoneCode: 'IN-SOL',
    ),
    // Pasuquin
    LocationPoint(
      name: 'Pasuquin Town Plaza & Public Market, Pasuquin, Ilocos Norte',
      latitude: 18.3333,
      longitude: 120.6186,
      zoneCode: 'IN-PAS',
    ),
    LocationPoint(
      name: 'Pasuquin Salt Beds & Coastal Road, Pasuquin, Ilocos Norte',
      latitude: 18.3522,
      longitude: 120.6058,
      zoneCode: 'IN-PAS',
    ),
    // Burgos
    LocationPoint(
      name: 'Cape Bojeador Lighthouse & Burgos Town, Burgos, Ilocos Norte',
      latitude: 18.5150,
      longitude: 120.5978,
      zoneCode: 'IN-BUR',
    ),
    LocationPoint(
      name: 'Kapurpurawan Rock Formation, Burgos, Ilocos Norte',
      latitude: 18.5453,
      longitude: 120.6156,
      zoneCode: 'IN-BUR',
    ),
    // Bangui
    LocationPoint(
      name: 'Bangui Windmills & Town Center, Bangui, Ilocos Norte',
      latitude: 18.5378,
      longitude: 120.7667,
      zoneCode: 'IN-BAN',
    ),
    LocationPoint(
      name: 'Bangui Public Market & Highway Terminal, Bangui, Ilocos Norte',
      latitude: 18.5364,
      longitude: 120.7653,
      zoneCode: 'IN-BAN',
    ),
    // Pagudpud
    LocationPoint(
      name: 'Pagudpud Town Center & Saud Beach, Pagudpud, Ilocos Norte',
      latitude: 18.5614,
      longitude: 120.7931,
      zoneCode: 'IN-PAG',
    ),
    LocationPoint(
      name: 'Pagudpud Public Market & Bus Terminal, Pagudpud, Ilocos Norte',
      latitude: 18.5597,
      longitude: 120.7889,
      zoneCode: 'IN-PAG',
    ),
    LocationPoint(
      name: 'Blue Lagoon (Maira-ira Beach), Pagudpud, Ilocos Norte',
      latitude: 18.6131,
      longitude: 120.8692,
      zoneCode: 'IN-PAG',
    ),
    LocationPoint(
      name: 'Patapat Viaduct Scenic View, Pagudpud, Ilocos Norte',
      latitude: 18.5756,
      longitude: 120.8803,
      zoneCode: 'IN-PAG',
    ),
  ];

  // Automatically warms up and resolves the user's real GPS location on app open
  static Future<LocationPoint> warmUpDeviceGpsLocation() async {
    try {
      final pos = await getCurrentValidGpsPosition();
      if (pos != null) {
        // Android emulators default to Mountain View CA (37.42, -122.08) unless overridden.
        final bool inServiceArea =
            isWithinServiceArea(pos.latitude, pos.longitude);
        final double targetLat = inServiceArea ? pos.latitude : 18.1978;
        final double targetLng = inServiceArea ? pos.longitude : 120.5944;

        // Immediately cache real GPS coordinates before network reverse geocoding
        cachedUserHomeLocation = LocationPoint(
          name: 'My Location (Current GPS Location)',
          latitude: targetLat,
          longitude: targetLng,
          zoneCode: 'GPS',
        );

        String street = 'Current GPS Location';
        try {
          street = await reverseGeocodePoint(targetLat, targetLng)
              .timeout(const Duration(seconds: 3));
        } catch (_) {}

        cachedUserHomeLocation = LocationPoint(
          name: 'My Location ($street)',
          latitude: targetLat,
          longitude: targetLng,
          zoneCode: 'GPS',
        );
        return cachedUserHomeLocation;
      }
    } catch (_) {}
    return cachedUserHomeLocation;
  }

  // Haversine formula to calculate straight-line distance in kilometers
  static double calculateDistanceInKm(
    double lat1,
    double lon1,
    double lat2,
    double lon2,
  ) {
    const double earthRadiusKm = 6371.0;

    final double dLat = _degreesToRadians(lat2 - lat1);
    final double dLon = _degreesToRadians(lon2 - lon1);

    final double a = sin(dLat / 2) * sin(dLat / 2) +
        cos(_degreesToRadians(lat1)) *
            cos(_degreesToRadians(lat2)) *
            sin(dLon / 2) *
            sin(dLon / 2);

    final double c = 2 * atan2(sqrt(a), sqrt(1 - a));
    final double distance = earthRadiusKm * c;

    return double.parse(distance.toStringAsFixed(4));
  }

  static double _degreesToRadians(double degrees) {
    return degrees * pi / 180;
  }

  // ---------------------------------------------------------------------------
  // PILLAR 5: VELOCITY SANITY & TELEPORTATION GLITCH DEFENSE
  // ---------------------------------------------------------------------------
  static const double maxTricycleSpeedKmh = 80.0; // Physical speed ceiling for Laoag tricycles
  static DateTime? _lastPingTime;
  static double? _lastPingLat;
  static double? _lastPingLng;

  static int _consecutiveVelocityRejections = 0;

  static void resetVelocitySanityForTesting() {
    _lastPingTime = null;
    _lastPingLat = null;
    _lastPingLng = null;
    _consecutiveVelocityRejections = 0;
  }

  /// Validates whether a new GPS telemetry ping is physically plausible.
  /// Rejects teleportation jumps and corrupt GPS sensor spikes (> 80 km/h),
  /// while automatically re-anchoring if a stale initial fix causes 3 consecutive
  /// rejections or > 20s has elapsed so GPS never locks out permanently.
  static bool validateGpsVelocitySanity({
    required double newLat,
    required double newLng,
    DateTime? pingTime,
  }) {
    final now = pingTime ?? DateTime.now();

    if (_lastPingTime == null || _lastPingLat == null || _lastPingLng == null) {
      _lastPingTime = now;
      _lastPingLat = newLat;
      _lastPingLng = newLng;
      _consecutiveVelocityRejections = 0;
      return true; // First fix accepted
    }

    final elapsedSeconds = now.difference(_lastPingTime!).inMilliseconds / 1000.0;
    if (elapsedSeconds <= 0.1) {
      return true; // Too fast between pings, ignore delta
    }

    final distanceKm = calculateDistanceInKm(_lastPingLat!, _lastPingLng!, newLat, newLng);
    final velocityKmh = (distanceKm / elapsedSeconds) * 3600.0;

    // If speed exceeds 80 km/h (e.g. erratic satellite drift or mock GPS jump), flag anomaly
    if (velocityKmh > maxTricycleSpeedKmh) {
      _consecutiveVelocityRejections++;
      // Recover from a stale initial GPS lock after 3 steady fixes or >20s gap
      if (_consecutiveVelocityRejections >= 3 || elapsedSeconds > 20.0) {
        _lastPingTime = now;
        _lastPingLat = newLat;
        _lastPingLng = newLng;
        _consecutiveVelocityRejections = 0;
        return true;
      }
      return false; // Anomalous jump detected!
    }

    // Ping is physically valid: update last known good fix
    _lastPingTime = now;
    _lastPingLat = newLat;
    _lastPingLng = newLng;
    _consecutiveVelocityRejections = 0;
    return true;
  }

  // Formats an address object from Nominatim or Photon into a clean, accurate Laoag street/place string
  static String _formatDetailedAddress(
    Map<String, dynamic> item,
    String fallbackQuery,
  ) {
    final name = (item['name'] as String?)?.trim() ?? '';
    final address = item['address'] as Map<String, dynamic>?;
    if (address != null) {
      final poi = address['amenity'] ??
          address['shop'] ??
          address['building'] ??
          address['tourism'] ??
          address['office'] ??
          address['leisure'] ??
          address['college'] ??
          address['school'] ??
          address['hospital'];
      final houseNumber = address['house_number'];
      final road =
          address['road'] ?? address['pedestrian'] ?? address['street'];
      final barangay = address['suburb'] ??
          address['neighbourhood'] ??
          address['village'] ??
          address['quarter'] ??
          address['hamlet'];
      final city = address['city'] ??
          address['town'] ??
          address['municipality'] ??
          'Laoag City';

      final parts = <String>[];
      if (name.isNotEmpty) {
        parts.add(name);
      } else if (poi != null && poi.toString().trim().isNotEmpty) {
        parts.add(poi.toString().trim());
      }

      if (road != null && road.toString().trim().isNotEmpty) {
        final roadStr = houseNumber != null
            ? '$houseNumber ${road.toString().trim()}'
            : road.toString().trim();
        if (!parts.any((p) => p.toLowerCase().contains(roadStr.toLowerCase()))) {
          parts.add(roadStr);
        }
      }

      if (barangay != null && barangay.toString().trim().isNotEmpty) {
        final brgyStr = barangay.toString().trim();
        if (!parts.any((p) => p.toLowerCase().contains(brgyStr.toLowerCase()))) {
          parts.add(brgyStr);
        }
      }

      if (city.toString().trim().isNotEmpty &&
          !parts.any(
              (p) => p.toLowerCase().contains(city.toString().toLowerCase()))) {
        parts.add(city.toString().trim());
      }

      if (parts.isNotEmpty) {
        return parts.take(3).join(', ');
      }
    }

    final displayName = (item['display_name'] as String?)?.trim() ?? '';
    if (displayName.isNotEmpty) {
      return displayName
          .split(',')
          .map((s) => s.trim())
          .where((s) =>
              s.isNotEmpty &&
              s != 'Philippines' &&
              s != 'Ilocos Region' &&
              !RegExp(r'^\d{4}$').hasMatch(s))
          .take(3)
          .join(', ');
    }
    return fallbackQuery;
  }

  // Optional Google Maps Geocoding / Places API Key (--dart-define=GOOGLE_MAPS_API_KEY=...)
  static const String googleMapsApiKey =
      String.fromEnvironment('GOOGLE_MAPS_API_KEY');

  // Cached Supabase admin-curated landmarks (laoag_locations + toda_terminals)
  static List<LocationPoint> _cachedSupabaseLandmarks = const [];
  static DateTime? _supabaseLandmarksFetchedAt;

  static bool _isGenericAreaName(String label) {
    final norm = label.toLowerCase().trim();
    return norm.isEmpty ||
        norm == 'laoag' ||
        norm == 'laoag city' ||
        norm == 'ilocos norte' ||
        norm == 'philippines';
  }

  /// Returns up to 5 quick-tap landmark suggestions, prioritizing live admin-curated
  /// Supabase `laoag_locations` and falling back to built-in primary zones.
  static Future<List<LocationPoint>> getQuickLandmarkSuggestions({int maxCount = 5}) async {
    final curated = await _getSupabaseCuratedLandmarks();
    final combined = <LocationPoint>[];
    final seen = <String>{};
    for (final pt in [...curated, ...laoagPrimaryZones]) {
      final key = pt.name.trim().toLowerCase();
      if (key.isEmpty || seen.contains(key)) continue;
      seen.add(key);
      combined.add(pt);
      if (combined.length >= maxCount) break;
    }
    return combined;
  }

  static Future<List<LocationPoint>> _getSupabaseCuratedLandmarks() async {
    if (!SupabaseService.isConnected) return _cachedSupabaseLandmarks;
    final now = DateTime.now();
    if (_supabaseLandmarksFetchedAt != null &&
        now.difference(_supabaseLandmarksFetchedAt!) <
            const Duration(minutes: 5) &&
        _cachedSupabaseLandmarks.isNotEmpty) {
      return _cachedSupabaseLandmarks;
    }
    final sb = SupabaseService.client;
    if (sb == null) return _cachedSupabaseLandmarks;

    final List<LocationPoint> fetched = [];
    try {
      final rows = await sb
          .from('laoag_locations')
          .select('name, latitude, longitude, zone_code')
          .limit(500)
          .timeout(const Duration(seconds: 3));
      for (final row in rows) {
        final name = (row['name'] as String?)?.trim() ?? '';
        final lat = (row['latitude'] as num?)?.toDouble();
        final lng = (row['longitude'] as num?)?.toDouble();
        final zc = (row['zone_code'] as String?) ?? 'Z01';
        if (name.isNotEmpty &&
            lat != null &&
            lng != null &&
            isWithinServiceArea(lat, lng)) {
          fetched.add(
            LocationPoint(
              name: name,
              latitude: lat,
              longitude: lng,
              zoneCode: zc,
            ),
          );
        }
      }
    } catch (_) {}

    try {
      final terminals = await sb
          .from('toda_terminals')
          .select('name, toda_code, latitude, longitude')
          .timeout(const Duration(seconds: 3));
      for (final t in terminals) {
        final name = (t['name'] as String?)?.trim() ?? '';
        final code = (t['toda_code'] as String?)?.trim() ?? 'TODA';
        final lat = (t['latitude'] as num?)?.toDouble();
        final lng = (t['longitude'] as num?)?.toDouble();
        if (name.isNotEmpty &&
            lat != null &&
            lng != null &&
            isWithinServiceArea(lat, lng)) {
          fetched.add(
            LocationPoint(
              name: '$name ($code Pila)',
              latitude: lat,
              longitude: lng,
              zoneCode: code,
            ),
          );
        }
      }
    } catch (_) {}

    if (fetched.isNotEmpty) {
      _cachedSupabaseLandmarks = fetched;
      _supabaseLandmarksFetchedAt = now;
    }
    return _cachedSupabaseLandmarks;
  }

  static int _scorePlaceMatch(
    LocationPoint place,
    String lowerQuery,
    List<String> queryTokens,
  ) {
    final lowerName = place.name.toLowerCase();
    final normalizedName =
        lowerName.replaceAll(RegExp(r'[^\w\s]'), ' ').trim();

    int score = 0;
    if (lowerName.startsWith(lowerQuery) ||
        normalizedName.startsWith(lowerQuery)) {
      score += 120;
    } else if (lowerName.contains(lowerQuery) ||
        normalizedName.contains(lowerQuery)) {
      score += 90;
    }

    if (queryTokens.isNotEmpty) {
      int matchedTokens = 0;
      for (final token in queryTokens) {
        if (normalizedName.contains(token)) {
          matchedTokens++;
        }
      }
      if (matchedTokens == queryTokens.length) {
        score += 60 + (matchedTokens * 10);
      } else if (queryTokens.length > 1 &&
          matchedTokens >= queryTokens.length - 1 &&
          matchedTokens >= 2) {
        score += 25;
      }
    }
    return score;
  }

  // Multi-source Live Geocoding Search bounded strictly to Ilocos Norte service area:
  // 1. Supabase admin-curated laoag_locations + toda_terminals (instant sync from Web Pin Editor)
  // 2. Local curated gazetteer (80 Laoag Barangays + Ilocos Norte Municipal Hubs)
  // 3. Esri ArcGIS World Geocoder (score >= 70, excluding generic city-centroid fallbacks)
  // 4. Live Photon (Komoot) & Nominatim OpenStreetMap Geocoders bounded strictly to Ilocos Norte
  static Future<List<LocationPoint>> searchPlacesInLaoag(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];

    final lowerQuery = trimmed
        .toLowerCase()
        .replaceAll(RegExp(r'[^\w\s]'), ' ')
        .trim();
    final queryTokens = lowerQuery
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty && t != 'city')
        .toList();

    final List<LocationPoint> combinedResults = [];
    final Set<String> seenKeys = {};

    void addUnique(LocationPoint pt) {
      final key =
          '${pt.name.split(',').first.toLowerCase().trim()}_${pt.latitude.toStringAsFixed(3)}_${pt.longitude.toStringAsFixed(3)}';
      if (!seenKeys.contains(key)) {
        seenKeys.add(key);
        combinedResults.add(pt);
      }
    }

    // 1. Supabase Cloud Database Search (admin-curated laoag_locations + toda_terminals)
    if (SupabaseService.isConnected) {
      try {
        final sb = SupabaseService.client;
        if (sb != null) {
          final rows = await sb
              .from('laoag_locations')
              .select('name, latitude, longitude, zone_code')
              .ilike('name', '%$trimmed%')
              .limit(25)
              .timeout(const Duration(seconds: 3));
          for (final row in rows) {
            final name = row['name'] as String?;
            final lat = (row['latitude'] as num?)?.toDouble();
            final lng = (row['longitude'] as num?)?.toDouble();
            final zc = (row['zone_code'] as String?) ?? 'Z01';
            if (name != null &&
                lat != null &&
                lng != null &&
                isWithinServiceArea(lat, lng)) {
              addUnique(
                LocationPoint(
                  name: name,
                  latitude: lat,
                  longitude: lng,
                  zoneCode: zc,
                ),
              );
            }
          }
        }
      } catch (_) {}

      // Multi-token fuzzy ranking across cached Supabase landmarks & TODA Pilas
      final curated = await _getSupabaseCuratedLandmarks();
      if (curated.isNotEmpty && combinedResults.length < 25) {
        final scoredCurated = <MapEntry<int, LocationPoint>>[];
        for (final place in curated) {
          final score = _scorePlaceMatch(place, lowerQuery, queryTokens);
          if (score > 0) {
            scoredCurated.add(MapEntry(score, place));
          }
        }
        scoredCurated.sort((a, b) => b.key.compareTo(a.key));
        for (final entry in scoredCurated.take(25)) {
          addUnique(entry.value);
        }
      }
    }

    // 2. Local Gazetteer Offline Fallback (80 Laoag Barangays + Ilocos Norte Municipal Hubs)
    if (combinedResults.length < 25) {
      final List<MapEntry<int, LocationPoint>> scoredLocal = [];
      for (final place in [
        ...laoagComprehensiveGazetteer,
        ...ilocosNorteMunicipalHubs,
      ]) {
        final score = _scorePlaceMatch(place, lowerQuery, queryTokens);
        if (score > 0) {
          scoredLocal.add(MapEntry(score, place));
        }
      }

      scoredLocal.sort((a, b) => b.key.compareTo(a.key));
      for (final entry in scoredLocal.take(25)) {
        addUnique(entry.value);
      }
    }

    // 3. Google Maps Places / Geocoding API (optional; disabled by default at $0/mo)
    if (googleMapsApiKey.isNotEmpty && combinedResults.length < 12) {
      final gmapsQuery = lowerQuery.contains('laoag')
          ? trimmed
          : '$trimmed, Laoag City, Ilocos Norte';
      final gmapsUri = Uri.parse(
        'https://maps.googleapis.com/maps/api/geocode/json'
        '?address=${Uri.encodeComponent(gmapsQuery)}'
        '&bounds=18.1300,120.5000|18.2500,120.6600'
        '&components=country:PH'
        '&key=$googleMapsApiKey',
      );
      try {
        final resp =
            await http.get(gmapsUri).timeout(const Duration(seconds: 4));
        if (resp.statusCode == 200) {
          final data = jsonDecode(resp.body) as Map<String, dynamic>;
          final results = data['results'] as List<dynamic>? ?? [];
          for (final item in results) {
            final rMap = item as Map<String, dynamic>;
            final geom = rMap['geometry'] as Map<String, dynamic>?;
            final loc = geom?['location'] as Map<String, dynamic>?;
            if (loc == null) continue;
            final lat = (loc['lat'] as num?)?.toDouble();
            final lng = (loc['lng'] as num?)?.toDouble();
            if (lat == null || lng == null) continue;
            if (lat < 18.1300 ||
                lat > 18.2500 ||
                lng < 120.5000 ||
                lng > 120.6600) {
              continue;
            }
            final formatted =
                (rMap['formatted_address'] as String?)?.trim() ?? trimmed;
            final cleanLabel = formatted
                .replaceAll(', Philippines', '')
                .replaceAll(', Ilocos Norte', '');
            addUnique(
              LocationPoint(
                name: cleanLabel,
                latitude: lat,
                longitude: lng,
                zoneCode: 'GMAPS',
              ),
            );
          }
        }
      } catch (_) {}
    }

    // 4. Esri ArcGIS World Geocoder Live API (filtered for score >= 70 & non-generic pins)
    if (combinedResults.length < 12) {
      final arcgisQuery = lowerQuery.contains('ilocos norte') ||
              lowerQuery.contains('laoag')
          ? trimmed
          : '$trimmed, Ilocos Norte';
      final arcgisUri = Uri.parse(
        'https://geocode.arcgis.com/arcgis/rest/services/World/GeocodeServer/findAddressCandidates'
        '?SingleLine=${Uri.encodeComponent(arcgisQuery)}'
        '&searchExtent=$serviceMinLng,$serviceMinLat,$serviceMaxLng,$serviceMaxLat'
        '&location=120.5938,18.1960'
        '&countryCode=PHL'
        '&outFields=PlaceName,Place_addr,StAddr,Nbrhd,City,Addr_type,Score'
        '&maxLocations=10'
        '&f=json',
      );
      try {
        final resp =
            await http.get(arcgisUri).timeout(const Duration(seconds: 4));
        if (resp.statusCode == 200) {
          final data = jsonDecode(resp.body) as Map<String, dynamic>;
          final candidates = data['candidates'] as List<dynamic>? ?? [];
          const blockedGenericTypes = {
            'Locality',
            'Subadmin',
            'Admin',
            'Postal',
            'PostalExt',
            'Country',
          };
          for (final raw in candidates) {
            final cMap = raw as Map<String, dynamic>;
            final double score = (cMap['score'] as num?)?.toDouble() ?? 0.0;
            if (score < 70.0) continue;

            final loc = cMap['location'] as Map<String, dynamic>?;
            if (loc == null) continue;
            final lon = (loc['x'] as num?)?.toDouble();
            final lat = (loc['y'] as num?)?.toDouble();
            if (lat == null || lon == null) continue;
            if (!isWithinServiceArea(lat, lon)) {
              continue;
            }
            final attrs = cMap['attributes'] as Map<String, dynamic>? ?? {};
            final addrType = (attrs['Addr_type']?.toString() ?? '').trim();
            if (blockedGenericTypes.contains(addrType)) continue;

            final pName = (attrs['PlaceName']?.toString() ??
                    cMap['address']?.toString() ??
                    '')
                .trim();
            if (_isGenericAreaName(pName)) continue;
            final stAddr = (attrs['StAddr']?.toString() ?? '').trim();
            final nbrhd = (attrs['Nbrhd']?.toString() ?? '').trim();
            final city = (attrs['City']?.toString() ?? '').trim();
            final parts = <String>[
              pName,
              if (stAddr.isNotEmpty &&
                  !pName.toLowerCase().contains(stAddr.toLowerCase()))
                stAddr,
              if (nbrhd.isNotEmpty &&
                  !pName.toLowerCase().contains(nbrhd.toLowerCase()))
                nbrhd,
              if (city.isNotEmpty &&
                  !pName.toLowerCase().contains(city.toLowerCase()))
                city
              else if (!pName.toLowerCase().contains('ilocos'))
                'Ilocos Norte',
            ];
            addUnique(
              LocationPoint(
                name: parts.take(3).join(', '),
                latitude: lat,
                longitude: lon,
                zoneCode: 'PIN',
              ),
            );
          }
        }
      } catch (_) {}
    }

    // 5. Live Photon OSM Geocoder (bounded to Ilocos Norte service area)
    if (combinedResults.length < 10) {
      final photonUri = Uri.parse(
        'https://photon.komoot.io/api/'
        '?q=${Uri.encodeComponent("$trimmed Ilocos Norte")}'
        '&lat=18.1960&lon=120.5938'
        '&bbox=$serviceMinLng,$serviceMinLat,$serviceMaxLng,$serviceMaxLat'
        '&limit=10',
      );
      try {
        final resp =
            await http.get(photonUri).timeout(const Duration(seconds: 4));
        if (resp.statusCode == 200) {
          final data = jsonDecode(resp.body) as Map<String, dynamic>;
          final features = data['features'] as List<dynamic>? ?? [];
          for (final feat in features) {
            final fMap = feat as Map<String, dynamic>;
            final geom = fMap['geometry'] as Map<String, dynamic>?;
            final props = fMap['properties'] as Map<String, dynamic>?;
            if (geom == null || props == null) continue;
            final coords = geom['coordinates'] as List<dynamic>?;
            if (coords == null || coords.length < 2) continue;
            final lon = (coords[0] as num).toDouble();
            final lat = (coords[1] as num).toDouble();

            // Strictly keep within Ilocos Norte service area
            if (!isWithinServiceArea(lat, lon)) {
              continue;
            }

            final pName = props['name']?.toString().trim() ?? '';
            final pStreet = props['street']?.toString().trim() ?? '';
            final pDistrict = props['district']?.toString().trim() ??
                props['locality']?.toString().trim() ??
                '';
            final pCity = props['city']?.toString().trim() ?? 'Laoag City';

            if (_isGenericAreaName(pName) && pStreet.isEmpty) continue;

            final labelParts = <String>[
              if (pName.isNotEmpty) pName,
              if (pStreet.isNotEmpty && pStreet != pName) pStreet,
              if (pDistrict.isNotEmpty && pDistrict != pName) pDistrict,
              if (pCity.isNotEmpty) pCity,
            ];
            if (labelParts.isNotEmpty) {
              addUnique(
                LocationPoint(
                  name: labelParts.take(3).join(', '),
                  latitude: lat,
                  longitude: lon,
                  zoneCode: 'PIN',
                ),
              );
            }
          }
        }
      } catch (_) {}
    }

    // 6. Live Nominatim Geocoder bounded strictly to Ilocos Norte (countrycodes=ph, bounded=1)
    if (combinedResults.length < 10) {
      final searchQuery = lowerQuery.contains('ilocos norte') ||
              lowerQuery.contains('laoag')
          ? trimmed
          : '$trimmed, Ilocos Norte';

      final nominatimUri = Uri.parse(
        'https://nominatim.openstreetmap.org/search'
        '?q=${Uri.encodeComponent(searchQuery)}'
        '&format=jsonv2'
        '&addressdetails=1'
        '&countrycodes=ph'
        '&viewbox=$_ilocosNorteViewbox'
        '&bounded=1'
        '&limit=8',
      );

      try {
        final response = await http.get(
          nominatimUri,
          headers: {
            'User-Agent':
                'PasadaNorteLaoagSmartParatransit/2.0 (laoag-pasadanorte.ph)',
            'Accept-Language': 'en-PH,en;q=0.9',
          },
        ).timeout(const Duration(seconds: 4));

        if (response.statusCode == 200) {
          final list = jsonDecode(response.body) as List<dynamic>;
          for (final raw in list) {
            final map = raw as Map<String, dynamic>;
            final lat = double.tryParse(map['lat']?.toString() ?? '');
            final lon = double.tryParse(map['lon']?.toString() ?? '');
            if (lat == null || lon == null) continue;

            if (!isWithinServiceArea(lat, lon)) {
              continue;
            }

            final formattedName = _formatDetailedAddress(map, trimmed);
            if (_isGenericAreaName(formattedName) &&
                !_isGenericAreaName(lowerQuery)) {
              continue;
            }
            addUnique(
              LocationPoint(
                name: formattedName,
                latitude: lat,
                longitude: lon,
                zoneCode: 'PIN',
              ),
            );
          }
        }
      } catch (_) {}
    }

    return combinedResults;
  }

  // Reverse geocodes any tapped coordinate on the map into its real landmark / street / barangay address
  static Future<String> reverseGeocodePoint(double lat, double lng) async {
    // 1. Prioritize live Supabase admin-curated landmarks (laoag_locations + toda_terminals) within 60m
    LocationPoint? nearestSupabase;
    double minSupabaseDistKm = double.infinity;
    final supabaseLandmarks = await _getSupabaseCuratedLandmarks();
    for (final p in supabaseLandmarks) {
      final d = calculateDistanceInKm(lat, lng, p.latitude, p.longitude);
      if (d < minSupabaseDistKm) {
        minSupabaseDistKm = d;
        nearestSupabase = p;
      }
    }
    if (nearestSupabase != null && minSupabaseDistKm <= 0.06) {
      return nearestSupabase.name;
    }

    // 2. Check local curated dataset (Laoag gazetteer + Ilocos Norte hubs) within 40 meters
    LocationPoint? nearestKnown;
    double minKnownDistKm = double.infinity;
    for (final p in [
      ...laoagComprehensiveGazetteer,
      ...ilocosNorteMunicipalHubs,
    ]) {
      final d = calculateDistanceInKm(lat, lng, p.latitude, p.longitude);
      if (d < minKnownDistKm) {
        minKnownDistKm = d;
        nearestKnown = p;
      }
    }
    if (nearestKnown != null && minKnownDistKm <= 0.04) {
      return nearestKnown.name;
    }

    // 3. Try Esri ArcGIS Reverse Geocoder (prioritizing PlaceName & ShortLabel over generic street)
    try {
      final arcgisRevUri = Uri.parse(
        'https://geocode.arcgis.com/arcgis/rest/services/World/GeocodeServer/reverseGeocode'
        '?location=$lng,$lat&outSR=4326&f=json',
      );
      final arcResp =
          await http.get(arcgisRevUri).timeout(const Duration(seconds: 3));
      if (arcResp.statusCode == 200) {
        final arcData = jsonDecode(arcResp.body) as Map<String, dynamic>;
        final addr = arcData['address'] as Map<String, dynamic>?;
        if (addr != null) {
          final placeName = (addr['PlaceName']?.toString() ?? '').trim();
          final shortLabel = (addr['ShortLabel']?.toString() ?? '').trim();
          final addressLabel = (addr['Address']?.toString() ?? '').trim();
          final nbrhd = (addr['Neighborhood']?.toString() ?? '').trim();
          final city = (addr['City']?.toString() ?? 'Laoag City').trim();

          final primary = placeName.isNotEmpty
              ? placeName
              : (shortLabel.isNotEmpty ? shortLabel : addressLabel);

          final parts = <String>[];
          if (primary.isNotEmpty && !_isGenericAreaName(primary)) {
            parts.add(primary);
          }
          if (addressLabel.isNotEmpty &&
              !parts.any(
                  (p) => p.toLowerCase().contains(addressLabel.toLowerCase()))) {
            parts.add(addressLabel);
          }
          if (nbrhd.isNotEmpty &&
              !parts
                  .any((p) => p.toLowerCase().contains(nbrhd.toLowerCase()))) {
            parts.add(nbrhd);
          }
          if (city.isNotEmpty &&
              !parts
                  .any((p) => p.toLowerCase().contains(city.toLowerCase()))) {
            parts.add(city);
          }
          if (parts.length >= 2) {
            return parts.take(3).join(', ');
          }
        }
      }
    } catch (_) {}

    // 4. Try Nominatim Reverse Geocoder (OSM)
    final uri = Uri.parse(
      'https://nominatim.openstreetmap.org/reverse'
      '?lat=$lat&lon=$lng&format=jsonv2&zoom=18&addressdetails=1',
    );

    try {
      final response = await http.get(
        uri,
        headers: {
          'User-Agent':
              'PasadaNorteLaoagSmartParatransit/2.0 (laoag-pasadanorte.ph)',
          'Accept-Language': 'en-PH,en;q=0.9',
        },
      ).timeout(const Duration(seconds: 4));

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final formatted = _formatDetailedAddress(data, '');
        if (formatted.isNotEmpty && !_isGenericAreaName(formatted)) {
          return formatted;
        }
      }
    } catch (_) {}

    // 5. Try Photon Reverse Geocoder (free OSM backup when Nominatim is sparse or rate-limited)
    try {
      final photonRevUri = Uri.parse(
        'https://photon.komoot.io/reverse?lat=$lat&lon=$lng',
      );
      final pResp =
          await http.get(photonRevUri).timeout(const Duration(seconds: 3));
      if (pResp.statusCode == 200) {
        final pData = jsonDecode(pResp.body) as Map<String, dynamic>;
        final features = pData['features'] as List<dynamic>? ?? [];
        if (features.isNotEmpty) {
          final props =
              (features.first as Map<String, dynamic>)['properties']
                  as Map<String, dynamic>?;
          if (props != null) {
            final pName = (props['name']?.toString() ?? '').trim();
            final pStreet = (props['street']?.toString() ?? '').trim();
            final pDistrict = (props['district']?.toString() ??
                    props['locality']?.toString() ??
                    '')
                .trim();
            final pCity = (props['city']?.toString() ?? 'Laoag City').trim();
            final parts = <String>[
              if (pName.isNotEmpty && !_isGenericAreaName(pName)) pName,
              if (pStreet.isNotEmpty && pStreet != pName) pStreet,
              if (pDistrict.isNotEmpty && pDistrict != pName) pDistrict,
              if (pCity.isNotEmpty) pCity,
            ];
            if (parts.isNotEmpty) {
              return parts.take(3).join(', ');
            }
          }
        }
      }
    } catch (_) {}

    // 6. Nearest known landmark fallback (preferring admin-curated Supabase landmark)
    final bestFallback = (nearestSupabase != null &&
            minSupabaseDistKm <= minKnownDistKm)
        ? nearestSupabase
        : nearestKnown;
    final bestDist = min(minSupabaseDistKm, minKnownDistKm);
    if (bestFallback != null && bestDist <= 0.8) {
      return bestDist <= 0.08
          ? bestFallback.name
          : 'Near ${bestFallback.name}';
    }

    return 'Pinned Location (${lat.toStringAsFixed(4)}, ${lng.toStringAsFixed(4)})';
  }

  // Computes actual road route distance and street-following geometry using:
  // 1. Valhalla OpenStreetMap Road Routing Engine (https://valhalla1.openstreetmap.de/route) — 100% Free, No API Key
  // 2. OSRM (Open Source Routing Machine — Primary + FOSSGIS Mirror) — 100% Free, No API Key
  // 3. Orthogonal Laoag street-grid fallback if completely offline (never a diagonal flying line).
  static Future<RouteResult> fetchRoadRoute(
    LocationPoint origin,
    LocationPoint destination,
  ) async {
    // 1. Try Valhalla OpenStreetMap Road Routing API (fast, high-precision street routing for tricycles/auto)
    try {
      final valhallaPayload = jsonEncode({
        'locations': [
          {'lat': origin.latitude, 'lon': origin.longitude},
          {'lat': destination.latitude, 'lon': destination.longitude},
        ],
        'costing': 'auto',
        'units': 'kilometers',
      });
      final valhallaUri = Uri.parse(
        'https://valhalla1.openstreetmap.de/route?json=${Uri.encodeComponent(valhallaPayload)}',
      );
      final valhallaResp = await http.get(
        valhallaUri,
        headers: {
          'User-Agent':
              'PasadaNorteLaoagSmartParatransit/2.0 (laoag-pasadanorte.ph)',
        },
      ).timeout(const Duration(seconds: 5));

      if (valhallaResp.statusCode == 200) {
        final data = jsonDecode(valhallaResp.body) as Map<String, dynamic>;
        final trip = data['trip'] as Map<String, dynamic>?;
        final summary = trip?['summary'] as Map<String, dynamic>?;
        final legs = trip?['legs'] as List<dynamic>?;
        if (summary != null && legs != null && legs.isNotEmpty) {
          final firstLeg = legs.first as Map<String, dynamic>;
          final encodedShape = firstLeg['shape'] as String? ?? '';
          final decodedPoints = _decodeValhallaPolyline6(encodedShape);
          if (decodedPoints.length >= 2) {
            final lengthKm = (summary['length'] as num).toDouble();
            final timeSeconds = (summary['time'] as num).toDouble();
            final densePoints =
                _densifyPolyline(decodedPoints, maxSegmentMeters: 18.0);
            return RouteResult(
              distanceKm: max(
                0.25,
                double.parse(lengthKm.toStringAsFixed(2)),
              ),
              durationMinutes: max(2, (timeSeconds / 60.0).ceil()),
              polylinePoints: densePoints,
              isRoadRoute: true,
            );
          }
        }
      }
    } catch (_) {
      // Fall through seamlessly to OSRM routing mirrors
    }

    // 2. OSRM Road Routing API (Primary + FOSSGIS Germany Backup Mirror)
    final endpoints = [
      'https://router.project-osrm.org/route/v1/driving/'
          '${origin.longitude},${origin.latitude};'
          '${destination.longitude},${destination.latitude}'
          '?overview=full&geometries=geojson&steps=true',
      'https://routing.openstreetmap.de/routed-car/route/v1/driving/'
          '${origin.longitude},${origin.latitude};'
          '${destination.longitude},${destination.latitude}'
          '?overview=full&geometries=geojson&steps=true',
    ];

    for (final endpoint in endpoints) {
      try {
        final response = await http.get(
          Uri.parse(endpoint),
          headers: {
            'User-Agent':
                'PasadaNorteLaoagSmartParatransit/2.0 (laoag-pasadanorte.ph)',
          },
        ).timeout(const Duration(seconds: 6));

        if (response.statusCode == 200) {
          final data = jsonDecode(response.body) as Map<String, dynamic>;
          final routes = data['routes'] as List<dynamic>?;
          if (routes != null && routes.isNotEmpty) {
            final route = routes.first as Map<String, dynamic>;
            final distanceMeters = (route['distance'] as num).toDouble();
            final durationSeconds = (route['duration'] as num).toDouble();
            final geometry = route['geometry'] as Map<String, dynamic>;
            final coordinates = geometry['coordinates'] as List<dynamic>;

            final points = coordinates.map((coord) {
              final pair = coord as List<dynamic>;
              return LatLng(
                (pair[1] as num).toDouble(),
                (pair[0] as num).toDouble(),
              );
            }).toList();

            if (points.length >= 2) {
              final densePoints =
                  _densifyPolyline(points, maxSegmentMeters: 18.0);
              return RouteResult(
                distanceKm: max(
                  0.25,
                  double.parse((distanceMeters / 1000.0).toStringAsFixed(2)),
                ),
                durationMinutes: max(2, (durationSeconds / 60.0).ceil()),
                polylinePoints: densePoints,
                isRoadRoute: true,
              );
            }
          }
        }
      } catch (_) {
        // Try next routing server
      }
    }

    // 3. Offline fallback: Orthogonal Laoag street-grid path (follows Laoag's NNE-SSW / WNW-ESE street grid
    // along Gen. Segundo Ave & J. P. Rizal St instead of flying diagonally through blocks)
    final gridPoints =
        _buildLaoagStreetGridFallbackPath(origin.latLng, destination.latLng);
    final straightKm = calculateDistanceInKm(
      origin.latitude,
      origin.longitude,
      destination.latitude,
      destination.longitude,
    );
    final estimatedRoadKm =
        double.parse((straightKm * 1.28).toStringAsFixed(2));
    final estimatedMins = max(2, (estimatedRoadKm / 0.35).ceil());

    return RouteResult(
      distanceKm: max(0.25, estimatedRoadKm),
      durationMinutes: estimatedMins,
      polylinePoints: _densifyPolyline(gridPoints, maxSegmentMeters: 18.0),
      isRoadRoute: false,
    );
  }

  // Decodes Valhalla's 6-decimal-precision encoded polyline (precision = 1e-6) into LatLng coordinates
  static List<LatLng> _decodeValhallaPolyline6(String encoded) {
    final List<LatLng> points = [];
    int index = 0;
    final int len = encoded.length;
    int lat = 0;
    int lng = 0;

    while (index < len) {
      int b;
      int shift = 0;
      int result = 0;
      do {
        if (index >= len) break;
        b = encoded.codeUnitAt(index++) - 63;
        result |= (b & 0x1f) << shift;
        shift += 5;
      } while (b >= 0x20);
      final int dlat = (result & 1) != 0 ? ~(result >> 1) : (result >> 1);
      lat += dlat;

      shift = 0;
      result = 0;
      do {
        if (index >= len) break;
        b = encoded.codeUnitAt(index++) - 63;
        result |= (b & 0x1f) << shift;
        shift += 5;
      } while (b >= 0x20);
      final int dlng = (result & 1) != 0 ? ~(result >> 1) : (result >> 1);
      lng += dlng;

      points.add(LatLng(lat / 1e6, lng / 1e6));
    }
    return points;
  }

  // Densifies a road polyline so live tricycle animation glides smoothly along every street corner
  static List<LatLng> _densifyPolyline(
    List<LatLng> points, {
    double maxSegmentMeters = 18.0,
  }) {
    if (points.length < 2) return points;
    final List<LatLng> result = [points.first];
    const Distance distanceCalc = Distance();

    for (int i = 0; i < points.length - 1; i++) {
      final p1 = points[i];
      final p2 = points[i + 1];
      final segMeters = distanceCalc.as(LengthUnit.Meter, p1, p2);
      if (segMeters > maxSegmentMeters) {
        final int subdivisions = (segMeters / maxSegmentMeters).ceil();
        for (int s = 1; s < subdivisions; s++) {
          final double t = s / subdivisions;
          result.add(
            LatLng(
              p1.latitude + (p2.latitude - p1.latitude) * t,
              p1.longitude + (p2.longitude - p1.longitude) * t,
            ),
          );
        }
      }
      if (segMeters > 0.5) {
        result.add(p2);
      }
    }
    if (result.length < 2) {
      result.add(points.last);
    }
    return result;
  }

  // Laoag City's downtown street grid is rotated ~22 degrees NNE (Gen. Segundo Ave / AH26)
  // and ~112 degrees ESE (J. P. Rizal St). If offline, project onto the street grid axes
  // so the route turns at a 90-degree street intersection rather than cutting across buildings.
  static List<LatLng> _buildLaoagStreetGridFallbackPath(
    LatLng start,
    LatLng end,
  ) {
    const double angleRad = 22.0 * pi / 180.0;
    final double ux = sin(angleRad);
    final double uy = cos(angleRad);

    final double dLat = end.latitude - start.latitude;
    final double dLng = end.longitude - start.longitude;

    final double projAvenue = dLng * ux + dLat * uy;
    final LatLng corner = LatLng(
      start.latitude + projAvenue * uy,
      start.longitude + projAvenue * ux,
    );

    return [start, corner, end];
  }

  /// Computes perpendicular distance in meters from a coordinate [point]
  /// to the nearest road segment in [polyline].
  static double distanceToPolylineMeters(LatLng point, List<LatLng> polyline) {
    if (polyline.isEmpty) return double.infinity;
    if (polyline.length == 1) {
      return calculateDistanceInKm(
        point.latitude,
        point.longitude,
        polyline.first.latitude,
        polyline.first.longitude,
      ) * 1000.0;
    }

    const double metersPerLatDegree = 111132.0;
    final double metersPerLngDegree = 111132.0 * cos(point.latitude * pi / 180.0);

    double minDistanceMeters = double.infinity;

    for (int i = 0; i < polyline.length - 1; i++) {
      final a = polyline[i];
      final b = polyline[i + 1];

      final double ax = (a.longitude - point.longitude) * metersPerLngDegree;
      final double ay = (a.latitude - point.latitude) * metersPerLatDegree;
      final double bx = (b.longitude - point.longitude) * metersPerLngDegree;
      final double by = (b.latitude - point.latitude) * metersPerLatDegree;

      final double segDx = bx - ax;
      final double segDy = by - ay;
      final double segLenSq = segDx * segDx + segDy * segDy;

      double t = 0.0;
      if (segLenSq > 1e-6) {
        t = ((-ax) * segDx + (-ay) * segDy) / segLenSq;
        t = t.clamp(0.0, 1.0);
      }

      final double nearestX = ax + t * segDx;
      final double nearestY = ay + t * segDy;
      final double distMeters = sqrt(nearestX * nearestX + nearestY * nearestY);

      if (distMeters < minDistanceMeters) {
        minDistanceMeters = distMeters;
      }
    }

    return minDistanceMeters;
  }

  // ===========================================================================
  // 10 Laoag City Primary Zones (Z01 to Z10) — Verified Exact OSM Coordinates
  // (10 zones × 56 days × 12 operating hours = 6,720 zone-hour intervals;
  // 5,040 training zone-hours in Weeks 1–6; 1,680 held-out test zone-hours in Weeks 7–8;
  // 3,500–5,000 actual completed trips)
  // ===========================================================================
  static const List<LocationPoint> laoagPrimaryZones = [
    LocationPoint(
      name: 'Laoag City Public Market & Commercial Complex, J. P. Rizal St, Laoag City',
      latitude: 18.194096,
      longitude: 120.595856,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'Mariano Marcos State University (MMSU CIT / CTE), P. Gomez St, Laoag City',
      latitude: 18.203595,
      longitude: 120.593643,
      zoneCode: 'Z02',
    ),
    LocationPoint(
      name: 'Laoag Sinking Bell Tower & City Plaza, A. Mabini St, Laoag City',
      latitude: 18.194837,
      longitude: 120.593428,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'Laoag City General Hospital (LCGH), Brgy. 40 Nalbo, Laoag City',
      latitude: 18.188288,
      longitude: 120.577282,
      zoneCode: 'Z04',
    ),
    LocationPoint(
      name: 'Gov. Roque B. Ablan Sr. Memorial Hospital (GRBASMH), P. Gomez St, Laoag City',
      latitude: 18.199532,
      longitude: 120.601269,
      zoneCode: 'Z05',
    ),
    LocationPoint(
      name: 'Ilocos Norte Provincial Capitol & Aurora Park, J. P. Rizal Ave, Laoag City',
      latitude: 18.196379,
      longitude: 120.593120,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'Northwestern University (NWU), Airport Access Rd, Brgy. 47 Bengcag, Laoag City',
      latitude: 18.186885,
      longitude: 120.570424,
      zoneCode: 'Z07',
    ),
    LocationPoint(
      name: 'Robinsons Place Ilocos, Manila North Rd (San Nicolas–Laoag Boundary)',
      latitude: 18.179153,
      longitude: 120.592467,
      zoneCode: 'Z08',
    ),
    LocationPoint(
      name: 'Partas Bus Terminal & Gilbert Bridge North Approach, J. P. Rizal West, Laoag City',
      latitude: 18.199593,
      longitude: 120.584575,
      zoneCode: 'Z09',
    ),
    LocationPoint(
      name: 'Laoag International Airport (LAO Terminal), Airport Rd, Brgy. 35 Gabu, Laoag City',
      latitude: 18.182039,
      longitude: 120.533831,
      zoneCode: 'Z10',
    ),
  ];

  // ===========================================================================
  // Comprehensive Verified Gazetteer of Laoag City (Exact OpenStreetMap / Google Tile Coordinates)
  // ===========================================================================
  static const List<LocationPoint> _laoagCoreGazetteer = [
    ...laoagPrimaryZones,

    // --- Fast Food, Restaurants & Cafes (Exact Verified Coordinates) ---
    LocationPoint(
      name: 'Jollibee Laoag Bacarra Road, Gen. Segundo Ave, Brgy. 9, Laoag City',
      latitude: 18.197513,
      longitude: 120.594617,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'Jollibee Laoag Downtown, F. R. Castro St cor. Rizal St, Laoag City',
      latitude: 18.193918,
      longitude: 120.594704,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'Jollibee Laoag Airport Road, Airport Access Rd, Brgy. 47 Bengcag, Laoag City',
      latitude: 18.186185,
      longitude: 120.570058,
      zoneCode: 'Z07',
    ),
    LocationPoint(
      name: "Dunkin' Laoag Bacarra Road, Gen. Segundo Ave cor. Lagasca St, Laoag City",
      latitude: 18.198255,
      longitude: 120.595036,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: "Dunkin' Carmen Tower, J. P. Rizal St, Brgy. 15, Laoag City",
      latitude: 18.194033,
      longitude: 120.596987,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'Chowking Laoag Bacarra Road, Gen. Segundo Ave, Brgy. 8, Laoag City',
      latitude: 18.199040,
      longitude: 120.595469,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'Chowking Laoag Downtown, F. R. Castro St, Brgy. 12, Laoag City',
      latitude: 18.194158,
      longitude: 120.594371,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: "McDonald's Laoag General Segundo Ave (Bacarra Rd), Laoag City",
      latitude: 18.200133,
      longitude: 120.596073,
      zoneCode: 'Z02',
    ),
    LocationPoint(
      name: "McDonald's Laoag Plaza, Juan Luna St cor. Rizal St, Laoag City",
      latitude: 18.194354,
      longitude: 120.592719,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: "McDonald's Laoag Airport Rotunda, Balaccad Rd, Laoag City",
      latitude: 18.184263,
      longitude: 120.566494,
      zoneCode: 'Z07',
    ),
    LocationPoint(
      name: 'Mang Inasal Laoag, J. P. Rizal St, Downtown Laoag City',
      latitude: 18.195210,
      longitude: 120.594850,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'Greenwich Pizza Laoag, J. P. Rizal St cor. Mabini St, Laoag City',
      latitude: 18.195480,
      longitude: 120.594120,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'KFC Laoag Downtown, J. P. Rizal St, Brgy. 11, Laoag City',
      latitude: 18.195650,
      longitude: 120.593950,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'La Preciosa Fine Dining & Bakery, J. P. Rizal St, Laoag City',
      latitude: 18.197620,
      longitude: 120.590210,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'Saramsam Ylocano Restaurant, Giron St, Brgy. 7-A, Laoag City',
      latitude: 18.196840,
      longitude: 120.591890,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'Dawag Restaurant & Cafe, Paco Roman St, Laoag City',
      latitude: 18.196689,
      longitude: 120.593800,
      zoneCode: 'Z03',
    ),

    // --- Malls, Supermarkets & Commercial Hubs ---
    LocationPoint(
      name: 'SM City Laoag & Wetlands Park, Airport Ave, Laoag City',
      latitude: 18.189536,
      longitude: 120.587060,
      zoneCode: 'Z04',
    ),
    LocationPoint(
      name: 'Savemore Market Laoag (J. P. Rizal St Branch), Brgy. 14, Laoag City',
      latitude: 18.195414,
      longitude: 120.595138,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'Savemore Market Laoag (West Rizal Ave Branch), Brgy. 10, Laoag City',
      latitude: 18.196746,
      longitude: 120.591825,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'Puregold Laoag Downtown, J. P. Rizal St cor. Nolasco St, Laoag City',
      latitude: 18.194706,
      longitude: 120.594560,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'Puregold Laoag North, Apolinario Castro Ave, Brgy. 1, Laoag City',
      latitude: 18.203957,
      longitude: 120.598499,
      zoneCode: 'Z02',
    ),
    LocationPoint(
      name: 'Novo Department Store Laoag, J. P. Rizal St, Laoag City',
      latitude: 18.194920,
      longitude: 120.595280,
      zoneCode: 'Z01',
    ),

    // --- Bus, Jeepney & TODA Terminals ---
    LocationPoint(
      name: 'Fariñas Trans Bus Terminal, M. V. Fariñas St cor. Castro St, Laoag City',
      latitude: 18.196037,
      longitude: 120.591169,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'GV Florida Bus Terminal, Gen. Segundo Ave / Hernando St, Laoag City',
      latitude: 18.198120,
      longitude: 120.593480,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'Laoag-Batac-Paoay Jeepney Terminal, Hernando St, Brgy. 7-A, Laoag City',
      latitude: 18.196531,
      longitude: 120.590850,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'Maria De Leon Bus Terminal, J. P. Rizal St cor. Tupaz St, Laoag City',
      latitude: 18.195980,
      longitude: 120.592150,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'RCJ Bus Lines Terminal, F. R. Castro Ave, Laoag City',
      latitude: 18.197250,
      longitude: 120.591420,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'Laoag-Bacarra-Pasuquin Jeepney Terminal, A. Mabini St, Laoag City',
      latitude: 18.195840,
      longitude: 120.594820,
      zoneCode: 'Z01',
    ),

    // --- Universities, Colleges & Schools (Verified Exact Coordinates & Plus Codes) ---
    LocationPoint(
      name: 'Ilocos Norte College of Arts and Trades (INCAT), 6H3V+F83, P. Gomez, Laoag City, 2900 Ilocos Norte',
      latitude: 18.203500,
      longitude: 120.592639,
      zoneCode: 'Z02',
    ),
    LocationPoint(
      name: 'Ilocos Norte National High School (INNHS), 6H3R+MFX, Gov. Roque B. Ablan, Laoag City, Ilocos Norte',
      latitude: 18.204056,
      longitude: 120.591583,
      zoneCode: 'Z02',
    ),
    LocationPoint(
      name: 'STI College Laoag, 5HVW+JPP, Laoag City, 2900 Ilocos Norte',
      latitude: 18.194111,
      longitude: 120.596889,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'AMA Computer University (AMA Laoag), 5HVW+GJ8, Pacific Building, II Don E. Ruiz Street and Abadilla Street, Laoag City, Ilocos Norte',
      latitude: 18.193750,
      longitude: 120.596722,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'Divine Word College of Laoag (DWCL), Gen. Segundo Ave, Brgy. 55-B Salet-Bulangon, Laoag City',
      latitude: 18.204606,
      longitude: 120.599355,
      zoneCode: 'Z02',
    ),
    LocationPoint(
      name: 'Holy Spirit Academy of Laoag (HSAL), 506 F. R. Castro Ave, Brgy. 17 San Francisco, Laoag City',
      latitude: 18.193972,
      longitude: 120.592950,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'Shamrock Elementary School, Mayor Mamerto Remigio St, Brgy. 12 San Isidro, Laoag City',
      latitude: 18.203002,
      longitude: 120.593362,
      zoneCode: 'Z02',
    ),
    LocationPoint(
      name: 'Data Center College of the Philippines (DCCP) Laoag, A. G. Tupaz Ave, Brgy. 14 Santo Tomas, Laoag City',
      latitude: 18.195037,
      longitude: 120.590764,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'Gabu National High School, Laoag-Balaccad Rd, Brgy. 34-B Gabu Norte East, Laoag City',
      latitude: 18.185753,
      longitude: 120.529027,
      zoneCode: 'Z10',
    ),

    // --- Hospitals & Medical Centers ---
    LocationPoint(
      name: 'The Black Nazarene Hospital, Inc., Col. Bonoan St, Laoag City',
      latitude: 18.173998,
      longitude: 120.593015,
      zoneCode: 'Z08',
    ),
    LocationPoint(
      name: 'Karmelli Clinic and Hospital, Legazpi St, Brgy. 29 Santo Tomas, Laoag City',
      latitude: 18.191764,
      longitude: 120.610535,
      zoneCode: 'Z05',
    ),
    LocationPoint(
      name: 'Ranada General Hospital, Balintawak St, Brgy. 11 Santa Balbina, Laoag City',
      latitude: 18.196576,
      longitude: 120.592132,
      zoneCode: 'Z06',
    ),

    // --- Civic Landmarks, Churches, Parks & Hotels ---
    LocationPoint(
      name: 'St. William the Hermit Cathedral (Laoag Cathedral), Juan Luna St, Laoag City',
      latitude: 18.193870,
      longitude: 120.593577,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'Laoag City Hall, A. G. Tupaz St, Brgy. 10 San Jose, Laoag City',
      latitude: 18.195021,
      longitude: 120.591763,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'Museo Ilocos Norte, V. Llanes St cor. Rizal St, Brgy. 10, Laoag City',
      latitude: 18.196480,
      longitude: 120.592490,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'Ferdinand E. Marcos Memorial Stadium, J. P. Rizal St, Laoag City',
      latitude: 18.197420,
      longitude: 120.590890,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'Ilocos Norte Centennial Arena, Airport Ave, Brgy. 47 Bengcag, Laoag City',
      latitude: 18.187920,
      longitude: 120.573410,
      zoneCode: 'Z07',
    ),
    LocationPoint(
      name: 'Fort Ilocandia Resort Hotel & Casino, Brgy. 37 Calayab, Laoag City',
      latitude: 18.155838,
      longitude: 120.522230,
      zoneCode: 'Z10',
    ),
    LocationPoint(
      name: 'Java Hotel, Gen. Segundo Ave (Bacarra Rd), Brgy. 55-B Salet, Laoag City',
      latitude: 18.209492,
      longitude: 120.602733,
      zoneCode: 'Z02',
    ),
    LocationPoint(
      name: 'Isabel Suites, Gen. Segundo Ave (Bacarra Rd), Brgy. 8, Laoag City',
      latitude: 18.198620,
      longitude: 120.595210,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'Texicano Hotel, J. P. Rizal St, Brgy. 10 San Jose, Laoag City',
      latitude: 18.196120,
      longitude: 120.592780,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'UKL Ever Resort Hotel, Airport Rd, Brgy. 47 Bengcag, Laoag City',
      latitude: 18.186420,
      longitude: 120.568920,
      zoneCode: 'Z07',
    ),

    // --- Major Laoag City Streets (Exact Verified Coordinates) ---
    LocationPoint(
      name: 'General Segundo Avenue (Bacarra Road / AH26), Laoag City',
      latitude: 18.197800,
      longitude: 120.594750,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'J. P. Rizal Street (Downtown Commercial Strip), Laoag City',
      latitude: 18.195500,
      longitude: 120.594200,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'Lagasca Street, Brgy. 9 Santa Angela, Laoag City',
      latitude: 18.197045,
      longitude: 120.593829,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'Paco Roman Street, Brgy. 9 Santa Angela, Laoag City',
      latitude: 18.196689,
      longitude: 120.593800,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'A. Mabini Street, Brgy. 13, Laoag City',
      latitude: 18.201942,
      longitude: 120.593246,
      zoneCode: 'Z02',
    ),
    LocationPoint(
      name: 'M. H. del Pilar Street, Brgy. 16 San Jacinto, Laoag City',
      latitude: 18.196852,
      longitude: 120.594749,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'P. Gomez Street, Brgy. 23 San Matias, Laoag City',
      latitude: 18.201760,
      longitude: 120.596591,
      zoneCode: 'Z05',
    ),
    LocationPoint(
      name: 'F. R. Castro Street, Brgy. 10 San Jose, Laoag City',
      latitude: 18.195029,
      longitude: 120.592120,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'V. Llanes Street, Brgy. 10 San Jose, Laoag City',
      latitude: 18.196617,
      longitude: 120.592546,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'Hernando Street / Avenue, Brgy. 7-A, Laoag City',
      latitude: 18.196531,
      longitude: 120.590850,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'Balintawak Street, Brgy. 10 San Jose, Laoag City',
      latitude: 18.194572,
      longitude: 120.591069,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'M. Nolasco Street, Brgy. 14 Santo Tomas, Laoag City',
      latitude: 18.194873,
      longitude: 120.593921,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'Abadilla Street, Brgy. 15 San Guillermo, Laoag City',
      latitude: 18.194320,
      longitude: 120.595680,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'Juan Luna Street, Brgy. 11 Santa Balbina, Laoag City',
      latitude: 18.194120,
      longitude: 120.593150,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'A. G. Tupaz Street, Brgy. 10 San Jose, Laoag City',
      latitude: 18.195280,
      longitude: 120.591890,
      zoneCode: 'Z06',
    ),
    LocationPoint(
      name: 'Andres Castro Street, Brgy. 15 San Guillermo, Laoag City',
      latitude: 18.195820,
      longitude: 120.596120,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'S. Fonacier Street, Brgy. 14 Santo Tomas, Laoag City',
      latitude: 18.195640,
      longitude: 120.595240,
      zoneCode: 'Z01',
    ),
    LocationPoint(
      name: 'Don E. Ruiz Street, Brgy. 4 San Guillermo, Laoag City',
      latitude: 18.200150,
      longitude: 120.594420,
      zoneCode: 'Z02',
    ),
    LocationPoint(
      name: 'Gov. Julio Agcaoili Street, Brgy. 7-B, Laoag City',
      latitude: 18.197950,
      longitude: 120.593850,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'Domingo Samonte Street, Brgy. 11 Santa Balbina, Laoag City',
      latitude: 18.193250,
      longitude: 120.593420,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'Primo Lazaro Street, Brgy. 12 San Isidro, Laoag City',
      latitude: 18.193480,
      longitude: 120.595820,
      zoneCode: 'Z03',
    ),
    LocationPoint(
      name: 'Apolinario Castro Avenue, Brgy. 1 San Lorenzo, Laoag City',
      latitude: 18.203120,
      longitude: 120.596480,
      zoneCode: 'Z02',
    ),
  ];

  // Core offline gazetteer (major TODA zones, terminals, schools, hospitals, key landmarks)
  static const List<LocationPoint> laoagComprehensiveGazetteer = _laoagCoreGazetteer;

  // Alias for compatibility
  static const List<LocationPoint> laoagLandmarks = laoagPrimaryZones;
}
