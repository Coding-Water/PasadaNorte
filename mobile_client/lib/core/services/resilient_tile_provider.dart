import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';

/// Resilient disk-cached [TileProvider] for weak mobile data connections:
/// 1. Serves previously viewed Laoag/Ilocos Norte tiles instantly from disk cache.
/// 2. Deduplicates in-flight requests and shards subdomains (Google `mt0`-`mt3`, Carto `a`-`d`).
/// 3. Uses bounded `HttpClient` timeouts with request abort + stale socket reset on failure.
/// 4. Circuit-breaks unhealthy tile hosts (3 failures -> 60s cooldown) across Google, Carto, OSM/Esri.
/// 5. Evicts failed tiles from Flutter's `ImageCache` and triggers debounced reloads.
class ResilientCachedTileProvider extends TileProvider {
  static final ResilientCachedTileProvider instance =
      ResilientCachedTileProvider._();

  static const List<String> _cartoSubdomains = ['a', 'b', 'c', 'd'];
  static const List<int> _autoRetryDelaysSec = [3, 6, 10, 15, 20];
  static const Duration _requestTimeout = Duration(seconds: 5);
  static const Duration _providerCooldown = Duration(seconds: 60);
  static const int _failureThreshold = 3;

  static HttpClient _httpClient = _buildHttpClient();
  static DateTime? _lastClientResetAt;
  static final Map<String, Future<Uint8List>> _inFlight = {};
  static Directory? _cacheDir;

  static final Map<String, int> _providerFailures = {};
  static final Map<String, DateTime> _providerCooldownUntil = {};

  static final StreamController<void> _resetController =
      StreamController<void>.broadcast();
  static Timer? _autoRetryTimer;
  static int _autoRetryAttempt = 0;
  static bool _hasPendingTileFailures = false;

  static Stream<void> get resetStream => _resetController.stream;
  static bool get hasPendingTileFailures => _hasPendingTileFailures;

  ResilientCachedTileProvider._()
      : super(
          headers: <String, String>{
            'User-Agent': 'PasadaNorte/1.0 (ph.laoag.pasadanorte)',
          },
        );

  static HttpClient _buildHttpClient() {
    return HttpClient()
      ..connectionTimeout = const Duration(seconds: 4)
      ..idleTimeout = const Duration(seconds: 10)
      ..maxConnectionsPerHost = 6;
  }

  static bool get _isWidgetTest => WidgetsBinding.instance.runtimeType
      .toString()
      .contains('TestWidgetsFlutterBinding');

  static void _resetHttpClient({bool throttle = true}) {
    final now = DateTime.now();
    if (throttle &&
        _lastClientResetAt != null &&
        now.difference(_lastClientResetAt!) < const Duration(seconds: 10)) {
      return;
    }
    _lastClientResetAt = now;
    final old = _httpClient;
    _httpClient = _buildHttpClient();
    try {
      old.close(force: true);
    } catch (_) {}
  }

  /// Clears failure state (optionally preserving cooldowns) and signals reload listeners.
  static void triggerReload({bool clearCooldowns = true}) {
    _autoRetryTimer?.cancel();
    _autoRetryTimer = null;
    _autoRetryAttempt = 0;
    if (clearCooldowns) {
      _providerFailures.clear();
      _providerCooldownUntil.clear();
    }
    _hasPendingTileFailures = false;
    _resetHttpClient(throttle: false);
    if (!_resetController.isClosed) {
      _resetController.add(null);
    }
  }

  static void _scheduleAutoRetry() {
    if (_isWidgetTest || _autoRetryTimer != null) return;
    if (_autoRetryAttempt >= _autoRetryDelaysSec.length) return;
    final delay = Duration(seconds: _autoRetryDelaysSec[_autoRetryAttempt]);
    _autoRetryAttempt++;
    _autoRetryTimer = Timer(delay, () {
      _autoRetryTimer = null;
      _providerFailures.clear();
      _providerCooldownUntil.clear();
      _resetHttpClient(throttle: false);
      if (!_resetController.isClosed) {
        _resetController.add(null);
      }
    });
  }

  static Directory _getCacheDir() {
    if (_cacheDir != null) return _cacheDir!;
    final dir = Directory('${Directory.systemTemp.path}/pasadanorte_map_tiles');
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    _cacheDir = dir;
    return dir;
  }

  /// Generates a collision-free cache filename separating map styles (Streets vs Satellite).
  @visibleForTesting
  static String cacheKeyFor(String url, TileCoordinates coords) {
    final styleTag = url.contains('lyrs=y')
        ? 'sat'
        : (url.contains('openstreetmap.org') ? 'osm' : 'str');
    // 32-bit FNV-1a hash of the full URL so tail coordinates never collide styles
    int hash = 0x811c9dc5;
    for (final unit in url.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    final hex = hash.toRadixString(16).padLeft(8, '0');
    return 'z${coords.z}_x${coords.x}_y${coords.y}_${styleTag}_$hex.tile';
  }

  /// Verifies bytes represent an actual PNG, JPEG, or WebP image (not an HTML/JSON error).
  /// Uniform coastal/flat PNG tiles are as small as 67 bytes.
  @visibleForTesting
  static bool isValidImageBytes(Uint8List bytes) {
    if (bytes.lengthInBytes < 67) return false;
    // PNG: 89 50 4E 47
    final isPng = bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47;
    // JPEG: FF D8 FF
    final isJpg = bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF;
    // WebP: RIFF....WEBP
    final isWebp = bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50;
    return isPng || isJpg || isWebp;
  }

  static String _shardGoogleHost(String primaryUrl, TileCoordinates coords) {
    final shard = (coords.x + coords.y) & 3;
    return primaryUrl.replaceFirst(
      'https://mt1.google.com/',
      'https://mt$shard.google.com/',
    );
  }

  /// Returns ordered, deduplicated tile URLs with deterministic host sharding and fallbacks.
  @visibleForTesting
  static List<String> resolveCandidateUrls(
    String primaryUrl,
    TileCoordinates coords,
  ) {
    final candidates = <String>[];
    final shard = (coords.x + coords.y) & 3;
    final isSatellite = primaryUrl.contains('lyrs=y');

    void addUnique(String url) {
      if (!candidates.contains(url)) {
        candidates.add(url);
      }
    }

    if (isSatellite) {
      addUnique(_shardGoogleHost(primaryUrl, coords));
      final safeZ = coords.z > 18 ? 18 : coords.z;
      final shift = coords.z - safeZ;
      final x = coords.x >> shift;
      final y = coords.y >> shift;
      addUnique(
        'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/$safeZ/$y/$x',
      );
      return candidates;
    }

    addUnique(_shardGoogleHost(primaryUrl, coords));
    final cartoSub = _cartoSubdomains[shard];
    addUnique(
      'https://$cartoSub.basemaps.cartocdn.com/rastertiles/voyager/${coords.z}/${coords.x}/${coords.y}.png',
    );
    addUnique(
      'https://tile.openstreetmap.org/${coords.z}/${coords.x}/${coords.y}.png',
    );
    return candidates;
  }

  @visibleForTesting
  static String resolveFallbackUrl(String primaryUrl, TileCoordinates coords) {
    final candidates = resolveCandidateUrls(primaryUrl, coords);
    if (candidates.length > 1) return candidates[1];
    return candidates.first;
  }

  static String _providerKeyFor(String url) {
    if (url.contains('google.com')) return 'google';
    if (url.contains('cartocdn.com')) return 'carto';
    if (url.contains('openstreetmap.org')) return 'osm';
    if (url.contains('arcgisonline.com')) return 'esri';
    return Uri.tryParse(url)?.host ?? url;
  }

  @visibleForTesting
  static void recordProviderOutcome(
    String url, {
    required bool success,
    DateTime? now,
  }) {
    final key = _providerKeyFor(url);
    final timestamp = now ?? DateTime.now();
    if (success) {
      _providerFailures.remove(key);
      _providerCooldownUntil.remove(key);
      return;
    }
    final nextCount = (_providerFailures[key] ?? 0) + 1;
    _providerFailures[key] = nextCount;
    if (nextCount >= _failureThreshold) {
      _providerCooldownUntil[key] = timestamp.add(_providerCooldown);
    }
  }

  @visibleForTesting
  static bool isProviderInCooldown(String url, {DateTime? now}) {
    final key = _providerKeyFor(url);
    final until = _providerCooldownUntil[key];
    if (until == null) return false;
    final timestamp = now ?? DateTime.now();
    if (timestamp.isBefore(until)) return true;
    _providerCooldownUntil.remove(key);
    _providerFailures.remove(key);
    return false;
  }

  @visibleForTesting
  static void resetHealthForTesting() {
    _autoRetryTimer?.cancel();
    _autoRetryTimer = null;
    _autoRetryAttempt = 0;
    _hasPendingTileFailures = false;
    _providerFailures.clear();
    _providerCooldownUntil.clear();
    _inFlight.clear();
  }

  /// Deduplicates concurrent fetches without returning the removed [Future] from `whenComplete`
  /// (arrow syntax `_inFlight.remove(key)` would make the future await itself forever).
  @visibleForTesting
  static Future<Uint8List> deduplicateInFlight(
    String key,
    Future<Uint8List> Function() loader,
  ) {
    final existing = _inFlight[key];
    if (existing != null) return existing;

    final future = loader().whenComplete(() {
      _inFlight.remove(key);
    });

    _inFlight[key] = future;
    return future;
  }

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) {
    final primaryUrl = getTileUrl(coordinates, options);
    final candidateUrls = resolveCandidateUrls(primaryUrl, coordinates);
    final reqHeaders = <String, String>{
      'User-Agent': 'PasadaNorte/1.0 (ph.laoag.pasadanorte)',
      ...headers,
    };

    return _ResilientTileImageProvider(
      primaryUrl: primaryUrl,
      candidateUrls: candidateUrls,
      coordinates: coordinates,
      headers: reqHeaders,
    );
  }

  static Future<Uint8List> _fetchTileBytes({
    required String primaryUrl,
    required List<String> candidateUrls,
    required TileCoordinates coordinates,
    required Map<String, String> headers,
  }) {
    return deduplicateInFlight(
      primaryUrl,
      () => _fetchTileBytesInternal(
        primaryUrl: primaryUrl,
        candidateUrls: candidateUrls,
        coordinates: coordinates,
        headers: headers,
      ),
    );
  }

  static Future<Uint8List?> _downloadSingleUrl(
    String url,
    Map<String, String> headers,
  ) async {
    HttpClientRequest? req;
    try {
      final bytes = await () async {
        req = await _httpClient.getUrl(Uri.parse(url));
        headers.forEach((k, v) => req!.headers.set(k, v));
        final resp = await req!.close();
        if (resp.statusCode != HttpStatus.ok) {
          await resp.drain<void>().catchError((_) {});
          return null;
        }
        return consolidateHttpClientResponseBytes(resp);
      }().timeout(_requestTimeout);

      if (bytes != null && isValidImageBytes(bytes)) {
        return bytes;
      }
      return null;
    } catch (_) {
      try {
        req?.abort();
      } catch (_) {}
      return null;
    }
  }

  static Future<Uint8List> _fetchTileBytesInternal({
    required String primaryUrl,
    required List<String> candidateUrls,
    required TileCoordinates coordinates,
    required Map<String, String> headers,
  }) async {
    final bool inTest = _isWidgetTest;
    File? cacheFile;

    if (!kIsWeb && !inTest) {
      try {
        final dir = _getCacheDir();
        cacheFile = File('${dir.path}/${cacheKeyFor(primaryUrl, coordinates)}');
        if (await cacheFile.exists()) {
          final cached = await cacheFile.readAsBytes();
          if (isValidImageBytes(cached)) {
            return cached;
          }
        }
      } catch (_) {}
    }

    final healthy = candidateUrls
        .where((url) => !isProviderInCooldown(url))
        .toList(growable: false);
    final urlsToTry = healthy.isNotEmpty ? healthy : candidateUrls;

    for (final url in urlsToTry) {
      final bytes = await _downloadSingleUrl(url, headers);
      if (bytes != null) {
        recordProviderOutcome(url, success: true);
        _autoRetryTimer?.cancel();
        _autoRetryTimer = null;
        _autoRetryAttempt = 0;
        _hasPendingTileFailures = false;
        if (cacheFile != null && !inTest) {
          final targetFile = cacheFile;
          unawaited(() async {
            try {
              final tmp = File(
                '${targetFile.path}.tmp.${DateTime.now().microsecondsSinceEpoch}',
              );
              await tmp.writeAsBytes(bytes, flush: false);
              await tmp.rename(targetFile.path);
            } catch (_) {}
          }());
        }
        return bytes;
      }
      recordProviderOutcome(url, success: false);
    }

    _hasPendingTileFailures = true;
    if (!inTest) {
      _resetHttpClient(throttle: true);
      _scheduleAutoRetry();
    }

    throw Exception(
      'Failed to load map tile z=${coordinates.z} x=${coordinates.x} y=${coordinates.y}',
    );
  }
}

class _ResilientTileImageProvider
    extends ImageProvider<_ResilientTileImageProvider> {
  final String primaryUrl;
  final List<String> candidateUrls;
  final TileCoordinates coordinates;
  final Map<String, String> headers;

  const _ResilientTileImageProvider({
    required this.primaryUrl,
    required this.candidateUrls,
    required this.coordinates,
    required this.headers,
  });

  @override
  Future<_ResilientTileImageProvider> obtainKey(
    ImageConfiguration configuration,
  ) {
    return SynchronousFuture<_ResilientTileImageProvider>(this);
  }

  @override
  ImageStreamCompleter loadImage(
    _ResilientTileImageProvider key,
    ImageDecoderCallback decode,
  ) {
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode),
      scale: 1.0,
      debugLabel: primaryUrl,
    );
  }

  Future<ui.Codec> _loadAsync(
    _ResilientTileImageProvider key,
    ImageDecoderCallback decode,
  ) async {
    try {
      final bytes = await ResilientCachedTileProvider._fetchTileBytes(
        primaryUrl: key.primaryUrl,
        candidateUrls: key.candidateUrls,
        coordinates: key.coordinates,
        headers: key.headers,
      );
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      return await decode(buffer);
    } catch (_) {
      scheduleMicrotask(() {
        PaintingBinding.instance.imageCache.evict(key);
      });
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is _ResilientTileImageProvider &&
        other.primaryUrl == primaryUrl &&
        other.coordinates == coordinates;
  }

  @override
  int get hashCode => Object.hash(primaryUrl, coordinates);
}
