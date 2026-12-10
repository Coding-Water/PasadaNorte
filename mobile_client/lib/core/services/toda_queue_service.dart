import 'location_service.dart';

enum QueueStatus {
  outsideTerminal,
  queued,
  departingWithPassenger,
  passingThrough,
  stuckInTraffic,
  wrongToda,
  autoPassed,
  mockGpsBlocked,
}

class TodaTerminal {
  final String id;
  final String name;
  final String todaCode;
  final LocationPoint centerPoint;
  double radiusMeters;
  final int dwellTimeSeconds;
  final double speedLimitKmh;

  TodaTerminal({
    required this.id,
    required this.name,
    required this.todaCode,
    required this.centerPoint,
    required this.radiusMeters,
    this.dwellTimeSeconds = 30,
    this.speedLimitKmh = 5.0,
  });

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'toda_code': todaCode,
      'latitude': centerPoint.latitude,
      'longitude': centerPoint.longitude,
      'radius_meters': radiusMeters,
      'dwell_time_seconds': dwellTimeSeconds,
      'speed_limit_kmh': speedLimitKmh,
    };
  }

  factory TodaTerminal.fromJson(Map<String, dynamic> json) {
    return TodaTerminal(
      id: json['id'],
      name: json['name'],
      todaCode: json['toda_code'] ?? 'GENERAL-TODA',
      centerPoint: LocationPoint(
        name: json['name'],
        latitude: (json['latitude'] as num).toDouble(),
        longitude: (json['longitude'] as num).toDouble(),
      ),
      radiusMeters: (json['radius_meters'] as num).toDouble(),
      dwellTimeSeconds: json['dwell_time_seconds'] ?? 30,
      speedLimitKmh: (json['speed_limit_kmh'] as num?)?.toDouble() ?? 5.0,
    );
  }
}

class TodaQueueService {
  /// Populated dynamically from Supabase `toda_terminals` created in Web Admin.
  static final List<TodaTerminal> laoagTerminals = [];

  static void replaceTerminalsFromSupabase(List<Map<String, dynamic>> rows) {
    final parsed = <TodaTerminal>[];
    for (final row in rows) {
      final id = row['id']?.toString();
      final name = row['name']?.toString();
      final lat = (row['latitude'] as num?)?.toDouble();
      final lng = (row['longitude'] as num?)?.toDouble();
      if (id == null || name == null || lat == null || lng == null) continue;
      parsed.add(
        TodaTerminal(
          id: id,
          name: name,
          todaCode: (row['toda_code'] ?? 'TODA').toString(),
          centerPoint: LocationPoint(
            name: name,
            latitude: lat,
            longitude: lng,
          ),
          radiusMeters: (row['radius_meters'] as num?)?.toDouble() ?? 25.0,
          dwellTimeSeconds:
              (row['min_stop_dwell_seconds'] as num?)?.toInt() ??
                  (row['dwell_time_seconds'] as num?)?.toInt() ??
                  30,
          speedLimitKmh:
              (row['join_speed_limit_kmh'] as num?)?.toDouble() ??
                  (row['speed_limit_kmh'] as num?)?.toDouble() ??
                  5.0,
        ),
      );
    }
    laoagTerminals
      ..clear()
      ..addAll(parsed);
  }

  static const double speedCheckoutThresholdKmh = 10.0;
  static const int autoPassSeconds = 15;

  // Finds nearest TODA terminal to a given GPS coordinate
  static ({TodaTerminal terminal, double distanceMeters}) findNearestTerminal(
    double lat,
    double lng,
  ) {
    if (laoagTerminals.isEmpty) {
      return (
        terminal: TodaTerminal(
          id: 'unassigned',
          name: 'No TODA Pila Configured',
          todaCode: 'NONE',
          centerPoint: LocationPoint(
            name: 'Laoag City',
            latitude: lat,
            longitude: lng,
          ),
          radiusMeters: 25.0,
        ),
        distanceMeters: double.infinity,
      );
    }
    TodaTerminal nearest = laoagTerminals.first;
    double minDistance = double.infinity;

    for (final term in laoagTerminals) {
      final distKm = LocationService.calculateDistanceInKm(
        lat,
        lng,
        term.centerPoint.latitude,
        term.centerPoint.longitude,
      );
      final distMeters = distKm * 1000;
      if (distMeters < minDistance) {
        minDistance = distMeters;
        nearest = term;
      }
    }

    return (terminal: nearest, distanceMeters: minDistance);
  }

  static QueueStatus evaluateQueueStatus({
    required double currentLat,
    required double currentLng,
    required double currentSpeedKmh,
    required TodaTerminal terminal,
    String? driverTodaCode,
    bool hasPassenger = false,
    int dwellSeconds = 0,
    bool isMockGps = false,
  }) {
    // Hardware-level Mock GPS Detection Sentinel (City Ord. 2023-005 / ISO/IEC 25010)
    if (isMockGps || LocationService.hasMockLocationViolation) {
      return QueueStatus.mockGpsBlocked;
    }

    if (hasPassenger) {
      return QueueStatus.outsideTerminal;
    }

    if (driverTodaCode != null && driverTodaCode.isNotEmpty && driverTodaCode != terminal.todaCode) {
      return QueueStatus.wrongToda;
    }

    double distanceInKm = LocationService.calculateDistanceInKm(
      currentLat,
      currentLng,
      terminal.centerPoint.latitude,
      terminal.centerPoint.longitude,
    );

    double distanceMeters = distanceInKm * 1000;

    if (distanceMeters > terminal.radiusMeters) {
      if (currentSpeedKmh > speedCheckoutThresholdKmh) {
        return QueueStatus.departingWithPassenger;
      }
      return QueueStatus.outsideTerminal;
    }

    if (currentSpeedKmh > terminal.speedLimitKmh) {
      return QueueStatus.passingThrough;
    }

    if (dwellSeconds < terminal.dwellTimeSeconds) {
      return QueueStatus.stuckInTraffic;
    }

    return QueueStatus.queued;
  }

  // ==========================================================================
  // Dynamic FIFO Queue State per TODA Terminal (Eliminates Static Hardcoding)
  // ==========================================================================
  static final Map<String, List<PilaDriverUnit>> _queues = {
    'term_01': [],
    'term_02': [],
    'term_03': [],
    'term_04': [],
    'term_05': [],
  };

  static bool _matchesDriverUnit(
    PilaDriverUnit unit, {
    String? driverName,
    String? driverPhone,
  }) {
    final cleanPhone = (driverPhone ?? '').trim();
    if (cleanPhone.isNotEmpty &&
        unit.phoneNumber != null &&
        unit.phoneNumber!.trim().isNotEmpty) {
      return unit.phoneNumber!.trim() == cleanPhone;
    }
    final cleanName = (driverName ?? '').trim().toLowerCase();
    if (cleanName.isEmpty) return false;
    return unit.driverName.trim().toLowerCase() == cleanName;
  }

  static List<PilaDriverUnit> getTerminalQueue(
    String terminalId, {
    String? driverName,
    String? driverPhone,
  }) {
    final list = _queues[terminalId] ?? [];
    return list.map((u) {
      final bool isMe = (driverName == null && driverPhone == null)
          ? u.isCurrentDriver
          : _matchesDriverUnit(
              u,
              driverName: driverName,
              driverPhone: driverPhone,
            );
      return u.copyWith(isCurrentDriver: isMe);
    }).toList();
  }

  static int getCurrentDriverRank(
    String terminalId, {
    String? driverName,
    String? driverPhone,
  }) {
    final list = getTerminalQueue(
      terminalId,
      driverName: driverName,
      driverPhone: driverPhone,
    );
    for (final u in list) {
      if (u.isCurrentDriver) return u.rank;
    }
    return 0; // 0 indicates not currently queued in terminal
  }

  static bool isDriverQueued(
    String terminalId, {
    String? driverName,
    String? driverPhone,
  }) {
    return getCurrentDriverRank(
          terminalId,
          driverName: driverName,
          driverPhone: driverPhone,
        ) >
        0;
  }

  /// Syncs live multi-driver FIFO queues across all phones from Supabase
  /// `driver_applications` rows ordered by `pila_joined_at ASC`.
  static void syncQueuesFromSupabaseDrivers(
    List<Map<String, dynamic>> rows, {
    required String currentDriverName,
    String? currentDriverPhone,
    DateTime? nowUtc,
  }) {
    final now = nowUtc ?? DateTime.now().toUtc();
    final grouped = <String, List<Map<String, dynamic>>>{};
    for (final row in rows) {
      if (row['is_online'] != true) continue;
      final termId = (row['in_pila_terminal_id'] ?? '').toString().trim();
      if (termId.isEmpty) continue;
      final rawSeen = row['last_seen_at']?.toString();
      if (rawSeen != null && rawSeen.isNotEmpty) {
        final seenAt = DateTime.tryParse(rawSeen)?.toUtc();
        if (seenAt != null && now.difference(seenAt).inSeconds > 180) {
          continue;
        }
      }
      grouped.putIfAbsent(termId, () => []).add(row);
    }

    final cleanCurrentPhone = (currentDriverPhone ?? '').trim();
    final cleanCurrentName = currentDriverName.trim().toLowerCase();

    _queues.clear();
    for (final entry in grouped.entries) {
      final drivers = entry.value;
      drivers.sort((a, b) {
        final aDt = DateTime.tryParse(a['pila_joined_at']?.toString() ?? '')
                ?.toUtc() ??
            now;
        final bDt = DateTime.tryParse(b['pila_joined_at']?.toString() ?? '')
                ?.toUtc() ??
            now;
        final cmp = aDt.compareTo(bDt);
        if (cmp != 0) return cmp;
        return (a['id'] ?? '').toString().compareTo((b['id'] ?? '').toString());
      });

      final units = <PilaDriverUnit>[];
      for (var i = 0; i < drivers.length; i++) {
        final d = drivers[i];
        final name = (d['full_name'] ?? 'Driver').toString().trim();
        final phone = (d['phone_number'] ?? '').toString().trim();
        final plate = (d['plate_or_mv_file'] ?? d['toda_code'] ?? '').toString().trim();
        final isMe = (cleanCurrentPhone.isNotEmpty && phone == cleanCurrentPhone) ||
            (cleanCurrentName.isNotEmpty && name.toLowerCase() == cleanCurrentName);
        final rank = i + 1;
        units.add(
          PilaDriverUnit(
            rank: rank,
            bodyNumber: plate.isNotEmpty ? plate : '#$rank',
            driverName: name,
            phoneNumber: phone.isNotEmpty ? phone : null,
            status: rank == 1
                ? 'Next to Board (First in Line)'
                : 'In Terminal Queue (#$rank)',
            isCurrentDriver: isMe,
          ),
        );
      }
      _queues[entry.key] = units;
    }
  }

  /// Returns how many seconds this driver should wait before receiving a ride
  /// offer so that FIFO #1 drivers in TODA Pila get first priority.
  /// - Rank #1 in Pila: 0s (immediate)
  /// - Rank #N in Pila: (N - 1) * autoPassSeconds
  /// - Roaming outside Pila while another driver is queued: autoPassSeconds
  /// - Roaming when no Pila has queued drivers: 0s (immediate)
  static int computeDispatchDelaySeconds({
    required String? queuedTerminalId,
    required String driverName,
  }) {
    if (queuedTerminalId != null && queuedTerminalId.isNotEmpty) {
      final rank = getCurrentDriverRank(queuedTerminalId, driverName: driverName);
      if (rank <= 1) return 0;
      return (rank - 1) * autoPassSeconds;
    }
    final hasAnyQueuedDriver = _queues.values.any((q) => q.isNotEmpty);
    return hasAnyQueuedDriver ? autoPassSeconds : 0;
  }

  // Dequeues driver when taking a passenger: subsequent drivers move up in line
  static void dequeueDriverForTrip(
    String terminalId,
    String driverName, {
    String? driverPhone,
  }) {
    final list = _queues[terminalId];
    if (list == null || list.isEmpty) return;
    final index = list.indexWhere(
      (u) => _matchesDriverUnit(
        u,
        driverName: driverName,
        driverPhone: driverPhone,
      ),
    );

    if (index != -1) {
      list.removeAt(index);
      for (int i = 0; i < list.length; i++) {
        list[i].rank = i + 1;
        if (i == 0) {
          list[i] = list[i].copyWith(status: 'Next to Board (First in Line)');
        }
      }
    }
  }

  // Enqueues driver at tail of FIFO line when returning to terminal geofence
  static int enqueueDriverAtTail(
    String terminalId,
    String driverName,
    String bodyNumber, {
    String? driverPhone,
  }) {
    final list = _queues.putIfAbsent(terminalId, () => []);
    final cleanBody = bodyNumber.trim();
    final existingIndex = list.indexWhere(
      (u) =>
          _matchesDriverUnit(
            u,
            driverName: driverName,
            driverPhone: driverPhone,
          ) ||
          (cleanBody.isNotEmpty &&
              cleanBody != 'Pending' &&
              cleanBody != 'Unassigned' &&
              u.bodyNumber == cleanBody),
    );

    if (existingIndex != -1) {
      return list[existingIndex].rank;
    }

    final newRank = list.length + 1;
    final newEntry = PilaDriverUnit(
      rank: newRank,
      bodyNumber: bodyNumber,
      driverName: driverName,
      phoneNumber: driverPhone,
      status: newRank == 1 ? 'Next to Board (First in Line)' : 'Just Queued (FIFO Line)',
      isCurrentDriver: true,
    );
    list.add(newEntry);
    return newRank;
  }

  static void resetQueuesForTesting() {
    _queues['term_01'] = [
      PilaDriverUnit(rank: 1, bodyNumber: '#0042', driverName: 'Eduardo "Manong Eddie" Castro', status: 'Next to Board (First in Line)', isCurrentDriver: true),
      PilaDriverUnit(rank: 2, bodyNumber: '#0012', driverName: 'Arturo Domingo', status: 'In Terminal Bay', isCurrentDriver: false),
      PilaDriverUnit(rank: 3, bodyNumber: '#2133', driverName: 'Nestor Valdez', status: 'In Terminal Bay', isCurrentDriver: false),
      PilaDriverUnit(rank: 4, bodyNumber: '#0835', driverName: 'Jaime Alcantara', status: 'In Terminal Bay', isCurrentDriver: false),
      PilaDriverUnit(rank: 5, bodyNumber: '#1058', driverName: 'Crisanto Agbayani', status: 'Standing by', isCurrentDriver: false),
    ];
    _queues['term_02'] = [
      PilaDriverUnit(rank: 1, bodyNumber: '#0019', driverName: 'Rogelio Pascual', status: 'Next to Board', isCurrentDriver: false),
      PilaDriverUnit(rank: 2, bodyNumber: '#1088', driverName: 'Marcos Barba', status: 'In Terminal Bay', isCurrentDriver: false),
      PilaDriverUnit(rank: 3, bodyNumber: '#0412', driverName: 'Emilio Farinas', status: 'Standing by', isCurrentDriver: false),
    ];
    _queues['term_03'] = [
      PilaDriverUnit(rank: 1, bodyNumber: '#0031', driverName: 'Ferdinand Corpuz', status: 'Next to Board', isCurrentDriver: false),
      PilaDriverUnit(rank: 2, bodyNumber: '#1062', driverName: 'Vicente Keon', status: 'In Terminal Bay', isCurrentDriver: false),
    ];
  }
}

class PilaDriverUnit {
  int rank;
  final String bodyNumber;
  final String driverName;
  final String? phoneNumber;
  final String status;
  final bool isCurrentDriver;

  PilaDriverUnit({
    required this.rank,
    required this.bodyNumber,
    required this.driverName,
    this.phoneNumber,
    required this.status,
    this.isCurrentDriver = false,
  });

  PilaDriverUnit copyWith({
    int? rank,
    String? bodyNumber,
    String? driverName,
    String? phoneNumber,
    String? status,
    bool? isCurrentDriver,
  }) {
    return PilaDriverUnit(
      rank: rank ?? this.rank,
      bodyNumber: bodyNumber ?? this.bodyNumber,
      driverName: driverName ?? this.driverName,
      phoneNumber: phoneNumber ?? this.phoneNumber,
      status: status ?? this.status,
      isCurrentDriver: isCurrentDriver ?? this.isCurrentDriver,
    );
  }
}
