import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/services/demand_forecast_service.dart';
import '../../../core/services/driver_stats_service.dart';
import '../../../core/services/location_service.dart';
import '../../../core/services/resilient_tile_provider.dart';
import '../../../core/services/session_cache_service.dart';
import '../../../core/services/sound_alert_service.dart';
import '../../../core/services/supabase_service.dart';
import '../../../core/services/toda_queue_service.dart';
import '../../../core/services/system_notification_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../auth/views/welcome_onboarding_screen.dart';
import 'driver_account_screen.dart';
import 'driver_active_trip_screen.dart';
import 'driver_activity_screen.dart';

class DriverMapDutyScreen extends StatefulWidget {
  final String fullName;

  const DriverMapDutyScreen({
    super.key,
    required this.fullName,
  });

  @override
  State<DriverMapDutyScreen> createState() => _DriverMapDutyScreenState();
}

class _DriverMapDutyScreenState extends State<DriverMapDutyScreen>
    with WidgetsBindingObserver {
  int _currentIndex = 0;
  bool _isOnline = false;
  bool _isNetworkOffline = false;
  Timer? _connectivityTimer;
  bool _showHotspots = false; // Default OFF so driver map is clean and does not cause dizziness
  bool _isHybridSatellite = false; // Google Roadmap vs Google Hybrid Satellite
  LatLng _driverLocation = LocationService.cachedUserHomeLocation.latLng;
  bool _hasRealGpsFix = false;
  String _driverPhone = '';
  String? _driverProfilePhotoUrl;
  Position? _lastGpsPosition;
  final MapController _mapController = MapController();
  List<DemandZoneForecast> _zoneForecasts = [];
  StreamSubscription<Position>? _driverGpsSub;
  Timer? _presenceHeartbeatTimer;
  Timer? _pilaDwellTimer;
  Timer? _fifoDispatchDelayTimer;
  DateTime? _terminalEnteredAt;
  String? _queuedTerminalId;

  void _returnToPasadaNorteHome() {
    if (_driverPhone.isNotEmpty) {
      unawaited(
        SupabaseService.setDriverDutyStatus(
          phoneNumber: _driverPhone,
          isOnline: false,
        ),
      );
    }
    unawaited(SessionCacheService.clearSession());
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (_) => const WelcomeOnboardingScreen()),
      (route) => false,
    );
  }

  StreamSubscription<Map<String, dynamic>>? _rideRequestedSubscription;
  StreamSubscription<List<Map<String, dynamic>>>? _todaTerminalsSub;
  StreamSubscription<List<Map<String, dynamic>>>? _driverAppSub;
  StreamSubscription<List<Map<String, dynamic>>>? _pilaDriversSub;
  StreamSubscription<String>? _notifTapSub;
  bool _isDispatchDialogOpen = false;
  bool _isOnActiveTrip = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    SupabaseService.activeRenewalAlertNotifier.addListener(_onRenewalAlertChanged);
    _notifTapSub = SystemNotificationService.onNotificationTap.listen(_handleNotificationTabSwitch);
    if (SystemNotificationService.pendingPayload != null) {
      final p = SystemNotificationService.pendingPayload!;
      WidgetsBinding.instance.addPostFrameCallback((_) => _handleNotificationTabSwitch(p));
    }
    _loadForecast();
    _listenToRealtimeDispatches();
    _listenToTodaTerminals();
    _listenToDriverApplication();
    _listenToLivePilaDrivers();
    _syncInitialRenewalState();
    _initDriverGps();
    _startConnectivityMonitor();
  }

  void _startConnectivityMonitor() {
    _connectivityTimer?.cancel();
    _connectivityTimer = Timer.periodic(const Duration(seconds: 6), (_) async {
      if (!mounted || !_isOnline) return;
      final hasNet = await SupabaseService.hasWifiOrDataForCall();
      if (!mounted) return;
      final wasOffline = _isNetworkOffline;
      if (_isNetworkOffline != !hasNet) {
        setState(() => _isNetworkOffline = !hasNet);
      }
      if (wasOffline && hasNet && _isOnline) {
        unawaited(_refreshLivePilaQueues());
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_driverPhone.isEmpty) return;
    if (state == AppLifecycleState.detached && _isOnline) {
      unawaited(
        SupabaseService.setDriverDutyStatus(
          phoneNumber: _driverPhone,
          isOnline: false,
        ),
      );
    } else if (state == AppLifecycleState.resumed) {
      if (ResilientCachedTileProvider.hasPendingTileFailures) {
        ResilientCachedTileProvider.triggerReload(clearCooldowns: false);
      }
      if (_isOnline) {
        unawaited(
          SupabaseService.setDriverDutyStatus(
            phoneNumber: _driverPhone,
            isOnline: true,
            lat: _driverLocation.latitude,
            lng: _driverLocation.longitude,
          ),
        );
      }
    }
  }

  String _activeTerminalId() {
    if (_queuedTerminalId != null && _queuedTerminalId!.isNotEmpty) {
      return _queuedTerminalId!;
    }
    final toda = DriverStatsService.todaAssociation.trim().toLowerCase();
    for (final t in TodaQueueService.laoagTerminals) {
      if (t.todaCode.toLowerCase() == toda) return t.id;
    }
    return TodaQueueService.laoagTerminals.isNotEmpty
        ? TodaQueueService.laoagTerminals.first.id
        : '';
  }

  Future<void> _initDriverGps() async {
    try {
      final pos = await LocationService.getCurrentValidGpsPosition();
      if (mounted &&
          pos != null &&
          LocationService.isWithinServiceArea(pos.latitude, pos.longitude)) {
        final next = LatLng(pos.latitude, pos.longitude);
        _hasRealGpsFix = true;
        LocationService.cachedUserHomeLocation = LocationPoint(
          name: LocationService.cachedUserHomeLocation.name,
          latitude: pos.latitude,
          longitude: pos.longitude,
          zoneCode: 'GPS',
        );
        setState(() => _driverLocation = next);
        try {
          _mapController.move(next, 17.5);
        } catch (_) {}
        _evaluateDriverPilaPresence(pos);
      }
    } catch (_) {}

    try {
      _driverGpsSub?.cancel();
      _driverGpsSub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.bestForNavigation,
          distanceFilter: 0,
        ),
      ).listen((pos) {
        if (!mounted ||
            !LocationService.isWithinServiceArea(pos.latitude, pos.longitude)) {
          return;
        }
        if (_hasRealGpsFix && pos.accuracy.isFinite && pos.accuracy > 35.0) {
          return;
        }
        final isFirst = !_hasRealGpsFix;
        _hasRealGpsFix = true;
        _lastGpsPosition = pos;
        final next = LatLng(pos.latitude, pos.longitude);
        LocationService.cachedUserHomeLocation = LocationPoint(
          name: LocationService.cachedUserHomeLocation.name,
          latitude: pos.latitude,
          longitude: pos.longitude,
          zoneCode: 'GPS',
        );
        setState(() => _driverLocation = next);
        if (isFirst) {
          try {
            _mapController.move(next, 17.5);
          } catch (_) {}
        }
        _evaluateDriverPilaPresence(pos);
      }, onError: (_) {});
    } catch (_) {}
  }

  Future<void> _recenterOnRealGps() async {
    ResilientCachedTileProvider.triggerReload(clearCooldowns: true);
    final pos = await LocationService.getCurrentValidGpsPosition();
    if (!mounted) return;
    if (pos != null &&
        LocationService.isWithinServiceArea(pos.latitude, pos.longitude)) {
      final next = LatLng(pos.latitude, pos.longitude);
      _hasRealGpsFix = true;
      _lastGpsPosition = pos;
      setState(() => _driverLocation = next);
      _mapController.move(next, 17.5);
      _evaluateDriverPilaPresence(pos);
    } else {
      _mapController.move(_driverLocation, 17.5);
      if (pos == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Enable device GPS and Location permission to track your live location.',
            ),
            backgroundColor: Colors.orange,
          ),
        );
      }
    }
  }

  void _evaluateDriverPilaPresence([Position? pos]) {
    if (pos != null) {
      _lastGpsPosition = pos;
    }
    final lat = pos?.latitude ?? _lastGpsPosition?.latitude ?? _driverLocation.latitude;
    final lng = pos?.longitude ?? _lastGpsPosition?.longitude ?? _driverLocation.longitude;
    final rawSpeed = pos?.speed ?? _lastGpsPosition?.speed ?? 0.0;

    if (!_isOnline || _isOnActiveTrip || TodaQueueService.laoagTerminals.isEmpty) {
      _terminalEnteredAt = null;
      if (_queuedTerminalId != null) {
        final prevId = _queuedTerminalId!;
        _queuedTerminalId = null;
        TodaQueueService.dequeueDriverForTrip(prevId, widget.fullName);
        if (_driverPhone.isNotEmpty) {
          unawaited(
            SupabaseService.setDriverDutyStatus(
              phoneNumber: _driverPhone,
              isOnline: _isOnline,
              lat: lat,
              lng: lng,
              inPilaTerminalId: null,
              updatePila: true,
            ),
          );
        }
        if (mounted) setState(() {});
      }
      return;
    }

    final driverToda = DriverStatsService.todaAssociation.trim();
    final hasAssignedToda =
        driverToda.isNotEmpty && driverToda != 'No Assigned TODA Yet';

    // Prefer terminals matching the driver's assigned TODA code so an adjacent
    // terminal of a different TODA never shadows the driver's own Pila geofence.
    TodaTerminal? targetTerminal;
    double targetDistanceMeters = double.infinity;
    if (hasAssignedToda) {
      for (final term in TodaQueueService.laoagTerminals) {
        if (term.todaCode.trim().toLowerCase() != driverToda.toLowerCase()) {
          continue;
        }
        final distM = LocationService.calculateDistanceInKm(
              lat,
              lng,
              term.centerPoint.latitude,
              term.centerPoint.longitude,
            ) *
            1000.0;
        if (distM < targetDistanceMeters) {
          targetDistanceMeters = distM;
          targetTerminal = term;
        }
      }
    }
    if (targetTerminal == null) {
      final nearest = TodaQueueService.findNearestTerminal(lat, lng);
      targetTerminal = nearest.terminal;
      targetDistanceMeters = nearest.distanceMeters;
    }

    final speedKmh = (rawSpeed.isFinite && rawSpeed >= 0) ? rawSpeed * 3.6 : 0.0;
    final todaMatches = !hasAssignedToda ||
        driverToda.toLowerCase() == targetTerminal.todaCode.trim().toLowerCase();

    if (targetDistanceMeters <= targetTerminal.radiusMeters &&
        speedKmh <= targetTerminal.speedLimitKmh &&
        todaMatches) {
      _terminalEnteredAt ??= DateTime.now();
      final dwellSeconds =
          DateTime.now().difference(_terminalEnteredAt!).inSeconds;
      if (dwellSeconds >= targetTerminal.dwellTimeSeconds &&
          _queuedTerminalId != targetTerminal.id) {
        _queuedTerminalId = targetTerminal.id;
        TodaQueueService.enqueueDriverAtTail(
          targetTerminal.id,
          widget.fullName,
          DriverStatsService.bodyNumber,
        );
        if (_driverPhone.isNotEmpty) {
          unawaited(
            SupabaseService.setDriverDutyStatus(
              phoneNumber: _driverPhone,
              isOnline: true,
              lat: lat,
              lng: lng,
              inPilaTerminalId: targetTerminal.id,
              updatePila: true,
            ).then((_) => _refreshLivePilaQueues()),
          );
        }
        if (mounted) setState(() {});
      }
    } else {
      _terminalEnteredAt = null;
      if (_queuedTerminalId != null) {
        final prevId = _queuedTerminalId!;
        _queuedTerminalId = null;
        TodaQueueService.dequeueDriverForTrip(prevId, widget.fullName);
        if (_driverPhone.isNotEmpty) {
          unawaited(
            SupabaseService.setDriverDutyStatus(
              phoneNumber: _driverPhone,
              isOnline: true,
              lat: lat,
              lng: lng,
              inPilaTerminalId: null,
              updatePila: true,
            ),
          );
        }
        if (mounted) setState(() {});
      }
    }
  }

  void _handleNotificationTabSwitch(String payload) {
    if (!mounted) return;
    if (payload == 'document_renewal_grace') {
      setState(() => _currentIndex = 2);
    } else if (payload == 'document_renewal_approved' || payload == 'dispatch_offer') {
      setState(() => _currentIndex = 0);
    } else if (payload == 'trip_completed') {
      setState(() => _currentIndex = 1);
    }
  }

  void _onRenewalAlertChanged() {
    if (!mounted) return;
    setState(() {
      if (SupabaseService.activeRenewalAlertNotifier.value != null) {
        _isOnline = false;
      }
    });
  }

  Future<void> _syncInitialRenewalState() async {
    final session = await SessionCacheService.getSavedSession();
    final phone = session?.phoneNumber.trim() ?? '';
    _driverPhone = phone;
    if (session != null && !session.isPendingReview) {
      DriverStatsService.isFranchiseActive = true;
      DriverStatsService.lastInspectionStatus = 'Passed (MINC Verified)';
      if (mounted) setState(() {});
    }
    if (phone.isEmpty) return;
    unawaited(
      SupabaseService.setDriverDutyStatus(
        phoneNumber: phone,
        isOnline: _isOnline,
        lat: _driverLocation.latitude,
        lng: _driverLocation.longitude,
        inPilaTerminalId: null,
        updatePila: true,
      ),
    );
    final appRow = await SupabaseService.getDriverApplicationByPhone(phone);
    if (!mounted || appRow == null) return;
    final resolvedPhoto = await SupabaseService.resolveDocumentDisplayUrl(
      appRow['profile_photo_url']?.toString(),
    );
    if (resolvedPhoto != null && mounted) {
      _driverProfilePhotoUrl = resolvedPhoto;
    }
    if (appRow['toda_code'] != null &&
        appRow['toda_code'].toString().trim().isNotEmpty) {
      DriverStatsService.todaAssociation = appRow['toda_code'].toString().trim();
    }
    if (appRow['plate_or_mv_file'] != null &&
        appRow['plate_or_mv_file'].toString().trim().isNotEmpty) {
      DriverStatsService.plateNumber = appRow['plate_or_mv_file'].toString().trim();
      DriverStatsService.bodyNumber = appRow['plate_or_mv_file'].toString().trim();
    } else if (appRow['toda_code'] != null &&
        appRow['toda_code'].toString().trim().isNotEmpty) {
      DriverStatsService.bodyNumber = appRow['toda_code'].toString().trim();
    }
    final appStatus =
        (appRow['application_status'] ?? '').toString().trim().toLowerCase();
    if (appStatus == 'approved') {
      DriverStatsService.isFranchiseActive = true;
      DriverStatsService.lastInspectionStatus = 'Passed (MINC Verified)';
      if (mounted) setState(() {});
    }
    if (appRow['renewal_notice_sent_at'] != null ||
        appRow['renewal_grace_until'] != null) {
      await SupabaseService.handleIncomingRenewalNotice(
        {
          'phone_number': phone,
          'driver_name': appRow['full_name'] ?? widget.fullName,
          'expired_docs': appRow['expired_docs'] ??
              [
                {'label': "Professional Driver's License"},
                {'label': 'LTO OR/CR'},
                {'label': 'MTOP / Tricycle Franchise'},
              ],
          'grace_until': appRow['renewal_grace_until'],
          'message': appRow['renewal_notice_message'],
        },
        currentDriverPhone: phone,
        currentDriverName: widget.fullName,
      );
    }
  }

  Future<void> _listenToDriverApplication() async {
    try {
      final session = await SessionCacheService.getSavedSession();
      final savedPhone = session?.phoneNumber.trim() ?? '';
      if (savedPhone.isNotEmpty) _driverPhone = savedPhone;

      final baseStream = Supabase.instance.client
          .from('driver_applications')
          .stream(primaryKey: ['id']);
      final filteredStream = savedPhone.isNotEmpty
          ? baseStream.eq('phone_number', savedPhone)
          : baseStream.eq('full_name', widget.fullName.trim());

      _driverAppSub = filteredStream.listen((rows) {
        if (rows.isEmpty) return;
        final matched = rows.first;

        final todaCode = (matched['toda_code'] ?? '').toString().trim();
        final plateNo = (matched['plate_or_mv_file'] ?? '').toString().trim();
        final rawPhoto = (matched['profile_photo_url'] ?? '').toString().trim();
        if (rawPhoto.isNotEmpty && _driverProfilePhotoUrl == null) {
          unawaited(
            SupabaseService.resolveDocumentDisplayUrl(rawPhoto).then((url) {
              if (url != null && mounted) {
                setState(() => _driverProfilePhotoUrl = url);
              }
            }),
          );
        }
        final appStatus =
            (matched['application_status'] ?? '').toString().trim().toLowerCase();

        if (plateNo.isNotEmpty) {
          DriverStatsService.plateNumber = plateNo;
          DriverStatsService.bodyNumber = plateNo;
        }
        if (todaCode.isNotEmpty && todaCode.toLowerCase() != 'unassigned') {
          DriverStatsService.todaAssociation = todaCode;
          if (plateNo.isEmpty) {
            DriverStatsService.bodyNumber = todaCode;
          }
          DriverStatsService.mincFranchiseNumber = 'Franchise Active ($todaCode)';
        }
        if (appStatus == 'approved') {
          DriverStatsService.isFranchiseActive = true;
          DriverStatsService.lastInspectionStatus = 'Passed (MINC Verified)';
        } else {
          DriverStatsService.isFranchiseActive = false;
          _isOnline = false;
        }
        if (matched['renewal_notice_sent_at'] != null ||
            matched['renewal_grace_until'] != null) {
          unawaited(
            SupabaseService.handleIncomingRenewalNotice(
              {
                'phone_number': savedPhone,
                'driver_name': matched['full_name'] ?? widget.fullName,
                'grace_until': matched['renewal_grace_until'],
                'message': matched['renewal_notice_message'],
              },
              currentDriverPhone: savedPhone,
              currentDriverName: widget.fullName,
            ),
          );
        }
        if (mounted) {
          setState(() {});
          if (_isOnline && _hasRealGpsFix) _evaluateDriverPilaPresence();
        }
      }, onError: (_) {});
    } catch (_) {}
  }

  void _listenToTodaTerminals() {
    try {
      _todaTerminalsSub = Supabase.instance.client
          .from('toda_terminals')
          .stream(primaryKey: ['id'])
          .listen((rows) {
        TodaQueueService.replaceTerminalsFromSupabase(rows);
        if (mounted) {
          setState(() {});
          if (_isOnline && _hasRealGpsFix) _evaluateDriverPilaPresence();
        }
      }, onError: (_) {});
    } catch (_) {}
  }

  void _applyLivePilaRows(List<Map<String, dynamic>> rows) {
    TodaQueueService.syncQueuesFromSupabaseDrivers(
      rows,
      currentDriverName: widget.fullName,
      currentDriverPhone: _driverPhone,
    );
    // Keep _queuedTerminalId aligned with authoritative cloud FIFO state
    if (_queuedTerminalId != null &&
        !TodaQueueService.isDriverQueued(
          _queuedTerminalId!,
          driverName: widget.fullName,
        )) {
      // Wait for our own setDriverDutyStatus echo before clearing local state
    } else {
      for (final t in TodaQueueService.laoagTerminals) {
        if (TodaQueueService.isDriverQueued(t.id, driverName: widget.fullName)) {
          _queuedTerminalId = t.id;
          break;
        }
      }
    }
    if (mounted) setState(() {});
  }

  Future<void> _refreshLivePilaQueues() async {
    try {
      final rows = await Supabase.instance.client
          .from('driver_applications')
          .select(
            'id, full_name, phone_number, plate_or_mv_file, toda_code, '
            'is_online, in_pila_terminal_id, pila_joined_at, last_seen_at',
          )
          .eq('is_online', true);
      if (!mounted) return;
      _applyLivePilaRows(
        (rows as List)
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList(),
      );
    } catch (_) {}
  }

  void _listenToLivePilaDrivers() {
    unawaited(_refreshLivePilaQueues());
    try {
      _pilaDriversSub = Supabase.instance.client
          .from('driver_applications')
          .stream(primaryKey: ['id'])
          .eq('is_online', true)
          .listen(_applyLivePilaRows, onError: (_) {});
    } catch (_) {}
  }

  void _listenToRealtimeDispatches() {
    try {
      SupabaseService.getDispatchChannel();
      _rideRequestedSubscription =
          SupabaseService.onRideRequested.listen((payload) async {
        if (!_isOnline || !mounted || _isDispatchDialogOpen || _isOnActiveTrip) {
          return;
        }
        // Always pull latest cloud Pila order before computing FIFO delay so
        // Rank #2 never fires simultaneously with Rank #1.
        try {
          await _refreshLivePilaQueues()
              .timeout(const Duration(milliseconds: 900));
        } catch (_) {}
        if (!_isOnline || !mounted || _isDispatchDialogOpen || _isOnActiveTrip) {
          return;
        }
        final delaySeconds = TodaQueueService.computeDispatchDelaySeconds(
          queuedTerminalId: _queuedTerminalId,
          driverName: widget.fullName,
        );
        if (delaySeconds <= 0) {
          _handleIncomingRealRideRequest(payload);
          return;
        }
        final rideId = (payload['ride_id'] ?? '').toString();
        final myRank = (_queuedTerminalId != null && _queuedTerminalId!.isNotEmpty)
            ? TodaQueueService.getCurrentDriverRank(
                _queuedTerminalId!,
                driverName: widget.fullName,
              )
            : 0;
        _fifoDispatchDelayTimer?.cancel();
        StreamSubscription<Map<String, dynamic>>? acceptedSub;
        StreamSubscription<Map<String, dynamic>>? stageSub;
        void cancelWait() {
          _fifoDispatchDelayTimer?.cancel();
          acceptedSub?.cancel();
          stageSub?.cancel();
        }
        acceptedSub = SupabaseService.onRideAccepted.listen((acc) {
          final accId = (acc['ride_id'] ?? '').toString();
          if (rideId.isEmpty || accId == rideId) cancelWait();
        });
        stageSub = SupabaseService.onTripStageUpdate.listen((ev) {
          final evId = (ev['ride_id'] ?? '').toString();
          if (rideId.isNotEmpty && evId != rideId) return;
          final stage = (ev['stage'] ?? '').toString();
          if (stage == 'canceled_by_passenger') {
            cancelWait();
          } else if (stage == 'driver_skipped_dispatch' && myRank > 1) {
            final skippedRank = (ev['skipped_rank'] as num?)?.toInt() ?? 0;
            if (skippedRank == myRank - 1) {
              cancelWait();
              if (_isOnline && mounted && !_isDispatchDialogOpen && !_isOnActiveTrip) {
                _handleIncomingRealRideRequest(payload);
              }
            }
          }
        });
        _fifoDispatchDelayTimer = Timer(Duration(seconds: delaySeconds), () {
          acceptedSub?.cancel();
          stageSub?.cancel();
          if (_isOnline && mounted && !_isDispatchDialogOpen && !_isOnActiveTrip) {
            _handleIncomingRealRideRequest(payload);
          }
        });
      });
    } catch (_) {}
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _presenceHeartbeatTimer?.cancel();
    _connectivityTimer?.cancel();
    _pilaDwellTimer?.cancel();
    _fifoDispatchDelayTimer?.cancel();
    _driverGpsSub?.cancel();
    if (_driverPhone.isNotEmpty && _isOnline) {
      unawaited(
        SupabaseService.setDriverDutyStatus(
          phoneNumber: _driverPhone,
          isOnline: false,
        ),
      );
    }
    SupabaseService.activeRenewalAlertNotifier.removeListener(_onRenewalAlertChanged);
    _notifTapSub?.cancel();
    _rideRequestedSubscription?.cancel();
    _todaTerminalsSub?.cancel();
    _driverAppSub?.cancel();
    _pilaDriversSub?.cancel();
    super.dispose();
  }

  Future<void> _loadForecast() async {
    // 1 & 3: Demand forecasting is automatic based on current wall-clock hour & weekday
    final now = DateTime.now();
    final currentHour = now.hour;
    final isWeekday = now.weekday <= 5; // Monday=1 to Friday=5 is weekday

    final forecasts = await DemandForecastService.getHourlyForecast(
      hourOfDay: currentHour,
      isWeekday: isWeekday,
    );
    if (!mounted) return;
    setState(() {
      _zoneForecasts = forecasts;
    });
  }

  void _toggleDutyStatus() {
    if (SupabaseService.activeRenewalAlertNotifier.value != null) {
      setState(() => _isOnline = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Document renewal required: Open Account (bottom right) to resend expired files before accepting passengers.',
          ),
          backgroundColor: Color(0xFFDC2626),
        ),
      );
      return;
    }
    if (!DriverStatsService.isFranchiseActive) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'MINC / TODA approval is required before going online for duty.',
          ),
          backgroundColor: Colors.redAccent,
        ),
      );
      return;
    }
    setState(() {
      _isOnline = !_isOnline;
    });
    _presenceHeartbeatTimer?.cancel();
    _connectivityTimer?.cancel();
    _pilaDwellTimer?.cancel();
    if (_isOnline) {
      _presenceHeartbeatTimer = Timer.periodic(
        const Duration(seconds: 45),
        (_) {
          if (_isOnline && _driverPhone.isNotEmpty) {
            unawaited(
              SupabaseService.setDriverDutyStatus(
                phoneNumber: _driverPhone,
                isOnline: true,
                lat: _driverLocation.latitude,
                lng: _driverLocation.longitude,
              ),
            );
          }
        },
      );
      // Re-evaluate stationary dwell every 3 seconds so parked drivers inside a
      // TODA geofence auto-join once dwellTimeSeconds elapses without needing movement,
      // and periodically refresh cloud Pila ranks as a realtime fallback.
      var dwellTick = 0;
      _pilaDwellTimer = Timer.periodic(
        const Duration(seconds: 3),
        (_) {
          dwellTick++;
          if (_isOnline && !_isOnActiveTrip && _hasRealGpsFix && mounted) {
            _evaluateDriverPilaPresence();
          }
          if (_isOnline && !_isOnActiveTrip && mounted && dwellTick % 2 == 0) {
            unawaited(_refreshLivePilaQueues());
          }
        },
      );
      if (_driverPhone.isNotEmpty) {
        unawaited(
          SupabaseService.setDriverDutyStatus(
            phoneNumber: _driverPhone,
            isOnline: true,
            lat: _driverLocation.latitude,
            lng: _driverLocation.longitude,
            inPilaTerminalId: null,
            updatePila: true,
          ),
        );
      }
      unawaited(_recenterOnRealGps());
    } else {
      _terminalEnteredAt = null;
      if (_queuedTerminalId != null) {
        final prevId = _queuedTerminalId!;
        _queuedTerminalId = null;
        TodaQueueService.dequeueDriverForTrip(prevId, widget.fullName);
      }
      if (_driverPhone.isNotEmpty) {
        unawaited(
          SupabaseService.setDriverDutyStatus(
            phoneNumber: _driverPhone,
            isOnline: false,
            lat: _driverLocation.latitude,
            lng: _driverLocation.longitude,
            inPilaTerminalId: null,
            updatePila: true,
          ),
        );
      }
    }
  }

  void _handleIncomingRealRideRequest(Map<String, dynamic> request) {
    if (SupabaseService.activeRenewalAlertNotifier.value != null) return;
    if (_isDispatchDialogOpen) return;
    _isDispatchDialogOpen = true;

    int remainingSeconds = TodaQueueService.autoPassSeconds; // 15 seconds
    Timer? countdownTimer;
    StreamSubscription<Map<String, dynamic>>? cancelOfferSub;

    final String passengerName = (request['passenger_name'] as String?) ?? 'Commuter';
    final String passengerCategory = (request['passenger_category'] as String?) ?? 'REGULAR';
    final String pickupName = (request['pickup_name'] as String?) ?? 'Laoag Central Terminal & Public Market';
    final double pickupLat = (request['pickup_lat'] as num?)?.toDouble() ?? 18.194096;
    final double pickupLng = (request['pickup_lng'] as num?)?.toDouble() ?? 120.595856;
    final String dropoffName = (request['dropoff_name'] as String?) ?? 'Destination';
    final double dropoffLat = (request['dropoff_lat'] as num?)?.toDouble() ?? 18.203595;
    final double dropoffLng = (request['dropoff_lng'] as num?)?.toDouble() ?? 120.593643;
    final double distanceKm = (request['distance_km'] as num?)?.toDouble() ?? 1.25;
    final double fare = (request['fare'] as num?)?.toDouble() ?? 20.0;
    final double regularFare = (request['regular_fare'] as num?)?.toDouble() ?? fare;
    final String rideId = (request['ride_id'] ?? '').toString();
    final String paymentMethod = (request['payment_method'] as String?) ?? 'Cash';
    final String? deliveryNotes = request['delivery_notes'] as String?;

    // Trigger native audio chime and heavy haptics immediately for hands-free driver alert
    SoundAlertService.playDispatchOfferChime();
    SystemNotificationService.showNewDispatchOfferNotification(
      passengerName: passengerName,
      pickup: pickupName,
      fare: fare,
    );

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            cancelOfferSub ??= SupabaseService.onTripStageUpdate.listen((payload) {
              final incomingRideId = (payload['ride_id'] ?? '').toString();
              if (incomingRideId.isNotEmpty &&
                  rideId.isNotEmpty &&
                  incomingRideId != rideId) {
                return;
              }
              final stage = (payload['stage'] ?? '').toString();
              if (stage == 'canceled_by_passenger') {
                countdownTimer?.cancel();
                cancelOfferSub?.cancel();
                SoundAlertService.stop();
                _isDispatchDialogOpen = false;
                if (dialogContext.mounted && Navigator.canPop(dialogContext)) {
                  Navigator.pop(dialogContext);
                }
                if (mounted) {
                  ScaffoldMessenger.of(this.context)
                    ..hideCurrentSnackBar()
                    ..showSnackBar(
                      const SnackBar(
                        content: Text('Passenger canceled the ride search.'),
                        backgroundColor: AppTheme.cancelRed,
                      ),
                    );
                }
              }
            });
            countdownTimer ??= Timer.periodic(const Duration(seconds: 1), (timer) {
              if (remainingSeconds <= 1) {
                timer.cancel();
                cancelOfferSub?.cancel();
                SoundAlertService.stop();
                _isDispatchDialogOpen = false;
                if (Navigator.canPop(dialogContext)) {
                  Navigator.pop(dialogContext);
                }
              } else {
                setDialogState(() {
                  remainingSeconds--;
                });
              }
            });

            final cleanPayment = paymentMethod
                .replaceAll(RegExp(r'\s*\(.*?\)'), '')
                .trim();
            final displayPayment = cleanPayment.isEmpty ? 'Cash' : cleanPayment;

            return AlertDialog(
              backgroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
              titlePadding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
              contentPadding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
              actionsPadding: const EdgeInsets.fromLTRB(20, 4, 20, 18),
              title: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: AppTheme.accentEmeraldLight,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Icon(Icons.local_taxi_rounded, color: AppTheme.accentEmerald, size: 22),
                  ),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text(
                      'New Ride Request',
                      style: TextStyle(color: AppTheme.primarySlate, fontSize: 17, fontWeight: FontWeight.w800),
                    ),
                  ),
                  Semantics(
                    container: true,
                    liveRegion: true,
                    label: '$remainingSeconds seconds remaining to accept ride',
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFEF3C7),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFFFDE68A)),
                      ),
                      child: Text(
                        '${remainingSeconds}s',
                        style: const TextStyle(color: Color(0xFFB45309), fontWeight: FontWeight.w900, fontSize: 13),
                      ),
                    ),
                  ),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Passenger & Category
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          passengerName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: AppTheme.primarySlate,
                            fontWeight: FontWeight.w800,
                            fontSize: 15,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: AppTheme.accentEmeraldLight,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          passengerCategory,
                          style: const TextStyle(
                            color: AppTheme.accentEmerald,
                            fontWeight: FontWeight.w800,
                            fontSize: 10.5,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  // Compact Pickup -> Dropoff Card
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: Colors.grey.shade200),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Padding(
                              padding: EdgeInsets.only(top: 3),
                              child: Icon(Icons.circle, size: 10, color: AppTheme.accentEmerald),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                pickupName,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: AppTheme.primarySlate,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Padding(
                              padding: EdgeInsets.only(top: 3),
                              child: Icon(Icons.location_on_rounded, size: 12, color: Color(0xFFEF4444)),
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: Text(
                                dropoffName,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: AppTheme.primarySlate,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '${distanceKm.toStringAsFixed(2)} km trip',
                          style: TextStyle(color: Colors.grey.shade600, fontSize: 12, fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
                  if (deliveryNotes != null && deliveryNotes.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      'Note: $deliveryNotes',
                      style: const TextStyle(color: Color(0xFFD97706), fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                  ],
                  const SizedBox(height: 14),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        '₱${fare.toStringAsFixed(2)}',
                        style: const TextStyle(
                          color: AppTheme.primarySlate,
                          fontSize: 26,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF1F5F9),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          displayPayment,
                          style: const TextStyle(
                            color: AppTheme.primarySlate,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    countdownTimer?.cancel();
                    cancelOfferSub?.cancel();
                    SoundAlertService.stop();
                    _isDispatchDialogOpen = false;
                    Navigator.pop(dialogContext);
                    if (rideId.isNotEmpty) {
                      final termId = _activeTerminalId();
                      final myRank = termId.isNotEmpty
                          ? TodaQueueService.getCurrentDriverRank(
                              termId,
                              driverName: widget.fullName,
                            )
                          : 0;
                      unawaited(
                        SupabaseService.broadcastTripStageUpdate(
                          stage: 'driver_skipped_dispatch',
                          rideId: rideId,
                          extra: {
                            'skipped_rank': myRank,
                            'driver_name': widget.fullName,
                          },
                        ),
                      );
                    }
                  },
                  child: Text('Skip', style: TextStyle(color: Colors.grey.shade700, fontWeight: FontWeight.w700)),
                ),
                ElevatedButton(
                  onPressed: () async {
                    countdownTimer?.cancel();
                    cancelOfferSub?.cancel();
                    SoundAlertService.stop();
                    _isDispatchDialogOpen = false;
                    Navigator.pop(dialogContext);

                    final claimed = await SupabaseService.claimRideRequest(
                      rideId: rideId,
                      driverPhone: _driverPhone,
                      driverName: widget.fullName,
                    );
                    if (!claimed) {
                      if (mounted) {
                        ScaffoldMessenger.of(this.context)
                          ..hideCurrentSnackBar()
                          ..showSnackBar(
                            const SnackBar(
                              content: Text('Ride already accepted by another driver.'),
                              backgroundColor: AppTheme.cancelRed,
                            ),
                          );
                      }
                      return;
                    }

                    // Broadcast ride acceptance to Supabase Realtime WebSocket channel
                    unawaited(
                      SupabaseService.broadcastRideAccepted(
                        driverName: widget.fullName,
                        todaName: DriverStatsService.todaAssociation,
                        bodyNumber: DriverStatsService.bodyNumber,
                        plateNumber: DriverStatsService.plateNumber,
                        phone: _driverPhone,
                        vehicleHeadline:
                            '${DriverStatsService.todaAssociation} • Plate ${DriverStatsService.plateNumber}',
                        driverLat: _driverLocation.latitude,
                        driverLng: _driverLocation.longitude,
                        extra: {
                          'ride_id': rideId,
                          if (_driverProfilePhotoUrl != null &&
                              _driverProfilePhotoUrl!.isNotEmpty)
                            'driver_photo_url': _driverProfilePhotoUrl,
                        },
                      ),
                    );

                    // Dequeue driver from terminal queue when accepting passenger trip
                    final termId = _activeTerminalId();
                    if (termId.isNotEmpty) {
                      TodaQueueService.dequeueDriverForTrip(termId, widget.fullName);
                    }
                    _queuedTerminalId = null;
                    _terminalEnteredAt = null;
                    if (_driverPhone.isNotEmpty) {
                      unawaited(
                        SupabaseService.setDriverDutyStatus(
                          phoneNumber: _driverPhone,
                          isOnline: true,
                          lat: _driverLocation.latitude,
                          lng: _driverLocation.longitude,
                          inPilaTerminalId: null,
                          updatePila: true,
                        ),
                      );
                    }

                    _isOnActiveTrip = true;
                    if (!mounted) return;
                    bool? stayOnline = true;
                    try {
                      stayOnline = await Navigator.push<bool>(
                        this.context,
                        MaterialPageRoute(
                          builder: (_) => DriverActiveTripScreen(
                            rideId: rideId.isEmpty ? null : rideId,
                            driverName: widget.fullName,
                            driverPhone: _driverPhone,
                            driverPhotoUrl: _driverProfilePhotoUrl,
                            passengerName: passengerName,
                            passengerPhone:
                                (request['passenger_phone'] ?? '').toString(),
                            passengerCategory: passengerCategory,
                            initialDriverLocation: _driverLocation,
                            pickupPoint: LocationPoint(
                              latitude: pickupLat,
                              longitude: pickupLng,
                              name: pickupName,
                              zoneCode: 'Z01',
                            ),
                            dropoffPoint: LocationPoint(
                              latitude: dropoffLat,
                              longitude: dropoffLng,
                              name: dropoffName,
                              zoneCode: 'Z02',
                            ),
                            distanceKm: distanceKm,
                            regularFare: regularFare,
                            discountedFare: fare,
                            paymentMethod: paymentMethod,
                          ),
                        ),
                      );
                    } finally {
                      _isOnActiveTrip = false;
                    }
                    if (stayOnline == false && _isOnline) {
                      _isOnline = false;
                      _presenceHeartbeatTimer?.cancel();
                      if (_driverPhone.isNotEmpty) {
                        unawaited(
                          SupabaseService.setDriverDutyStatus(
                            phoneNumber: _driverPhone,
                            isOnline: false,
                            lat: _driverLocation.latitude,
                            lng: _driverLocation.longitude,
                            inPilaTerminalId: null,
                            updatePila: true,
                          ),
                        );
                      }
                    }
                    if (mounted) {
                      setState(() {});
                    }
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.accentEmerald,
                    foregroundColor: Colors.white,
                    minimumSize: const Size(130, 46),
                  ),
                  child: const Text('ACCEPT RIDE'),
                ),
              ],
            );
          },
        );
      },
    ).then((_) {
      countdownTimer?.cancel();
      cancelOfferSub?.cancel();
      _isDispatchDialogOpen = false;
    });
  }

  void _showShiftEarningsSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.white,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(32)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        "Today's Shift Earnings",
                        style: TextStyle(
                          color: AppTheme.primarySlate,
                          fontSize: 20,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      Text(
                        'Laoag City TODA',
                        style: TextStyle(color: Colors.grey.shade600, fontSize: 12),
                      ),
                    ],
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: AppTheme.accentEmeraldLight,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Text(
                      'ACTIVE SHIFT',
                      style: TextStyle(
                        color: AppTheme.accentEmerald,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              // Main Earnings Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    colors: [AppTheme.accentEmerald, AppTheme.accentEmeraldDark],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  borderRadius: BorderRadius.circular(AppTheme.radiusPill),
                  boxShadow: AppTheme.level1Shadow,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'TOTAL GROSS FARE TODAY',
                      style: TextStyle(
                        color: Color(0xFFA7F3D0),
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.5,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '₱${DriverStatsService.todayTotalEarnings.toStringAsFixed(2)}',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 34,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.18),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('Cash Collected', style: TextStyle(color: Colors.white, fontSize: 11)),
                                const SizedBox(height: 2),
                                Text(
                                  '₱${DriverStatsService.cashEarnings.toStringAsFixed(2)}',
                                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 14),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.18),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('GCash QR', style: TextStyle(color: Colors.white, fontSize: 11)),
                                const SizedBox(height: 2),
                                Text(
                                  '₱${DriverStatsService.gcashEarnings.toStringAsFixed(2)}',
                                  style: const TextStyle(color: Color(0xFF93C5FD), fontWeight: FontWeight.w800, fontSize: 14),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              // Trips & Hours stats
              Row(
                children: [
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: Colors.grey.shade200),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Completed Trips', style: TextStyle(color: Colors.grey.shade600, fontSize: 11)),
                          const SizedBox(height: 4),
                          Text(
                            '${DriverStatsService.todayCompletedTrips} dispatches',
                            style: const TextStyle(color: AppTheme.primarySlate, fontSize: 15, fontWeight: FontWeight.w800),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: Colors.grey.shade200),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Online Duty Time', style: TextStyle(color: Colors.grey.shade600, fontSize: 11)),
                          const SizedBox(height: 4),
                          Text(
                            '${DriverStatsService.todayHoursOnline} hours',
                            style: const TextStyle(color: AppTheme.primarySlate, fontSize: 15, fontWeight: FontWeight.w800),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              const Text(
                'RECENT COMPLETED TRIPS',
                style: TextStyle(
                  color: AppTheme.primarySlate,
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.5,
                ),
              ),
              const SizedBox(height: 8),
              // List of recent trips
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 210),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: DriverStatsService.recentTrips.length,
                  separatorBuilder: (_, __) => Divider(color: Colors.grey.shade200, height: 12),
                  itemBuilder: (context, idx) {
                    final t = DriverStatsService.recentTrips[idx];
                    return Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                t.route,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: AppTheme.primarySlate,
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '${t.passengerName} • ${_formatTimeAgo(t.timestamp)}',
                                style: TextStyle(color: Colors.grey.shade500, fontSize: 11),
                              ),
                            ],
                          ),
                        ),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Text(
                              '₱${t.fare.toStringAsFixed(2)}',
                              style: const TextStyle(
                                color: AppTheme.primarySlate,
                                fontWeight: FontWeight.w800,
                                fontSize: 13.5,
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: t.isCash ? AppTheme.accentEmeraldLight : const Color(0xFFDBEAFE),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                t.isCash ? 'CASH' : 'GCASH',
                                style: TextStyle(
                                  color: t.isCash ? AppTheme.accentEmerald : const Color(0xFF1D4ED8),
                                  fontSize: 9,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    );
                  },
                ),
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                height: 50,
                child: ElevatedButton(
                  onPressed: () => Navigator.pop(ctx),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.accentEmerald,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
                  ),
                  child: const Text('DISMISS', style: TextStyle(fontWeight: FontWeight.w800)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showDigitalPilaStatusSheet() async {
    try {
      await _refreshLivePilaQueues()
          .timeout(const Duration(milliseconds: 900));
    } catch (_) {}
    if (!mounted) return;
    final termId = _activeTerminalId();
    final queue = termId.isEmpty
        ? <PilaDriverUnit>[]
        : TodaQueueService.getTerminalQueue(termId, driverName: widget.fullName);
    final dynamicRank = termId.isEmpty
        ? 0
        : TodaQueueService.getCurrentDriverRank(termId, driverName: widget.fullName);
    final isQueued = dynamicRank > 0;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => SafeArea(
        child: Container(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.85,
          ),
          padding: const EdgeInsets.fromLTRB(22, 16, 22, 24),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 42,
                    height: 4.5,
                    decoration: BoxDecoration(
                      color: Colors.grey.shade300,
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: isQueued ? const Color(0xFFFEF3C7) : const Color(0xFFF1F5F9),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: isQueued ? const Color(0xFFFDE68A) : const Color(0xFFCBD5E1)),
                      ),
                      child: Text(
                        isQueued ? 'PILA #$dynamicRank OF ${queue.length}' : 'NOT QUEUED • EN ROUTE',
                        style: TextStyle(
                          color: isQueued ? const Color(0xFFB45309) : const Color(0xFF475569),
                          fontWeight: FontWeight.w900,
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        'Digital Pila Queue Status',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                          color: AppTheme.primarySlate,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: const Color(0xFFE2E8F0)),
                  ),
                  child: Column(
                    children: [
                      _buildPilaInfoRow(
                        icon: Icons.store_mall_directory_rounded,
                        title: 'Terminal',
                        value: DriverStatsService.todaAssociation,
                      ),
                      const Divider(height: 18),
                      _buildPilaInfoRow(
                        icon: Icons.badge_outlined,
                        title: 'Unit Plate',
                        value: DriverStatsService.bodyNumber == 'Pending'
                            ? 'Pending assignment'
                            : '#${DriverStatsService.bodyNumber}',
                      ),
                      const Divider(height: 18),
                      _buildPilaInfoRow(
                        icon: Icons.verified_user_outlined,
                        title: 'Station Area',
                        value: isQueued ? 'Inside station' : 'Outside station',
                        valueColor: isQueued ? const Color(0xFF059669) : const Color(0xFFD97706),
                      ),
                      const Divider(height: 18),
                      _buildPilaInfoRow(
                        icon: Icons.alt_route_rounded,
                        title: 'Queue Position',
                        value: isQueued
                            ? '#$dynamicRank in line'
                            : 'Not in queue',
                        valueColor: isQueued ? const Color(0xFF059669) : const Color(0xFFD97706),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                const Text(
                  'Live Terminal Dispatch Line',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: AppTheme.primarySlate),
                ),
                const SizedBox(height: 8),
                ...TodaQueueService.getTerminalQueue(termId, driverName: widget.fullName).map((unit) {
                  final bool isMe = unit.isCurrentDriver;
                  final int rank = unit.rank;
                  return Container(
                    margin: const EdgeInsets.only(bottom: 6),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: isMe ? const Color(0xFFF0FDF4) : Colors.white,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: isMe ? AppTheme.accentEmerald : Colors.grey.shade200),
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 24,
                          height: 24,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: isMe ? AppTheme.accentEmerald : (rank == 1 ? const Color(0xFFF59E0B) : Colors.grey.shade200),
                          ),
                          child: Center(
                            child: Text(
                              '#$rank',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w900,
                                color: (isMe || rank == 1) ? Colors.white : Colors.black87,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            isMe ? '${widget.fullName} (YOU)' : unit.driverName,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: isMe ? FontWeight.w800 : FontWeight.w600,
                              color: isMe ? AppTheme.accentEmerald : AppTheme.primarySlate,
                            ),
                          ),
                        ),
                        Text(
                          unit.bodyNumber,
                          style: TextStyle(fontSize: 11, color: Colors.grey.shade600, fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                  );
                }),
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    onPressed: () => Navigator.pop(ctx),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppTheme.accentEmerald,
                      foregroundColor: Colors.white,
                      minimumSize: const Size(double.infinity, 50),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    ),
                    child: const Text('DISMISS', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPilaInfoRow({
    required IconData icon,
    required String title,
    required String value,
    Color? valueColor,
  }) {
    return Row(
      children: [
        Icon(icon, size: 18, color: const Color(0xFF64748B)),
        const SizedBox(width: 10),
        Text(title, style: TextStyle(fontSize: 12.5, color: Colors.grey.shade600, fontWeight: FontWeight.w600)),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w800,
              color: valueColor ?? AppTheme.primarySlate,
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }

  void _showFranchiseProfileSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.white,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(32)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Container(
                    width: 52,
                    height: 52,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: AppTheme.accentEmeraldLight,
                      border: Border.all(color: AppTheme.accentEmerald, width: 2),
                    ),
                    child: const Center(
                      child: Text(
                        '🛺',
                        style: TextStyle(fontSize: 26),
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          DriverStatsService.driverFullName,
                          style: const TextStyle(
                            color: AppTheme.primarySlate,
                            fontSize: 16.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          DriverStatsService.todaAssociation,
                          style: TextStyle(color: Colors.grey.shade600, fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              // Verified Banner
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: AppTheme.accentEmeraldLight,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: AppTheme.accentEmerald.withValues(alpha: 0.3)),
                ),
                child: const Row(
                  children: [
                    Icon(Icons.verified_rounded, color: AppTheme.accentEmerald, size: 20),
                    SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'LAOAG CITY MINC FRANCHISE ACTIVE & VERIFIED',
                        style: TextStyle(
                          color: AppTheme.accentEmerald,
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.3,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              // Franchise Details Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: Colors.grey.shade200),
                ),
                child: Column(
                  children: [
                    _buildProfileRow('Tricycle Body #', '#${DriverStatsService.bodyNumber}'),
                    Divider(color: Colors.grey.shade200, height: 16),
                    _buildProfileRow('LTO Plate Number', DriverStatsService.plateNumber),
                    Divider(color: Colors.grey.shade200, height: 16),
                    _buildProfileRow('MINC Franchise ID', DriverStatsService.mincFranchiseNumber),
                    Divider(color: Colors.grey.shade200, height: 16),
                    _buildProfileRow('Franchise Validity', DriverStatsService.franchiseExpiry),
                    Divider(color: Colors.grey.shade200, height: 16),
                    _buildProfileRow('LTO Registration Expiry', DriverStatsService.ltoRegistrationExpiry),
                    Divider(color: Colors.grey.shade200, height: 16),
                    _buildProfileRow('Annual Inspection', DriverStatsService.lastInspectionStatus),
                  ],
                ),
              ),
              const SizedBox(height: 18),
              SizedBox(
                width: double.infinity,
                height: 50,
                child: ElevatedButton(
                  onPressed: () => Navigator.pop(ctx),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.accentEmerald,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
                  ),
                  child: const Text('CLOSE PROFILE', style: TextStyle(fontWeight: FontWeight.w800)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildProfileRow(String label, String value) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(color: Colors.grey.shade600, fontSize: 12.5),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.end,
            style: const TextStyle(
              color: AppTheme.primarySlate,
              fontWeight: FontWeight.w700,
              fontSize: 12.5,
            ),
          ),
        ),
      ],
    );
  }

  void _showSosEmergencyDialog() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        title: const Row(
          children: [
            Icon(Icons.emergency_rounded, color: Colors.redAccent, size: 28),
            SizedBox(width: 10),
            Text(
              'EMERGENCY SOS',
              style: TextStyle(color: AppTheme.primarySlate, fontSize: 17, fontWeight: FontWeight.w800),
            ),
          ],
        ),
        content: Text(
          'Broadcast high-priority distress beacon immediately to Laoag PNP Headquarters & TODA Central Dispatch with your live GPS coordinates?',
          style: TextStyle(color: Colors.grey.shade700, fontSize: 13.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text('Cancel', style: TextStyle(color: Colors.grey.shade600)),
          ),
          ElevatedButton(
            onPressed: () async {
              Navigator.pop(ctx);
              await SupabaseService.broadcastSosAlert(
                driverName: widget.fullName,
                latitude: _driverLocation.latitude,
                longitude: _driverLocation.longitude,
                reason: 'DUTY_MAP_SOS_ALERT',
              );
              if (mounted) {
                              }
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red.shade700,
              foregroundColor: Colors.white,
            ),
            child: const Text('BROADCAST SOS', style: TextStyle(fontWeight: FontWeight.w800)),
          ),
        ],
      ),
    );
  }

  String _formatTimeAgo(DateTime dt) {
    final diff = DateTime.now().difference(dt);
    if (diff.inMinutes < 60) {
      return '${diff.inMinutes}m ago';
    } else {
      return '${diff.inHours}h ${diff.inMinutes % 60}m ago';
    }
  }

  @override
  Widget build(BuildContext context) {
    final visibleZones = _zoneForecasts.where((z) => z.isVisibleOnHeatmap).toList();

    return PopScope(
      canPop: _currentIndex == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _currentIndex != 0) {
          setState(() => _currentIndex = 0);
        }
      },
      child: Scaffold(
        body: IndexedStack(
          index: _currentIndex,
          children: [
            Stack(
          children: [
            // 1. Full-Bleed Google Map with Driver Location, TODA Station, and Optional Hotspots
            Positioned.fill(
              bottom: 88,
              child: FlutterMap(
                mapController: _mapController,
                options: MapOptions(
                  initialCenter: _driverLocation,
                  initialZoom: 17.5,
                ),
                children: [
                  TileLayer(
                    urlTemplate: _isHybridSatellite
                        ? 'https://mt1.google.com/vt/lyrs=y&x={x}&y={y}&z={z}'
                        : 'https://mt1.google.com/vt/lyrs=m&x={x}&y={y}&z={z}',
                    userAgentPackageName: 'ph.laoag.pasadanorte',
                    tileProvider: ResilientCachedTileProvider.instance,
                    reset: ResilientCachedTileProvider.resetStream,
                    panBuffer: 0,
                    evictErrorTileStrategy: EvictErrorTileStrategy.notVisible,
                  ),
                  // Hotspot Demand Circles - ONLY rendered when _showHotspots is true (Default: OFF)
                  if (_showHotspots) ...[
                    CircleLayer(
                      circles: visibleZones.map((zone) {
                        return CircleMarker(
                          point: zone.center,
                          radius: zone.radiusMeters * 1.25,
                          useRadiusInMeter: true,
                          color: zone.heatColor.withValues(alpha: 0.18),
                          borderStrokeWidth: 0,
                        );
                      }).toList(),
                    ),
                    CircleLayer(
                      circles: visibleZones.map((zone) {
                        return CircleMarker(
                          point: zone.center,
                          radius: zone.radiusMeters * 0.75,
                          useRadiusInMeter: true,
                          color: zone.heatColor.withValues(alpha: 0.38),
                          borderColor: zone.heatColor.withValues(alpha: 0.75),
                          borderStrokeWidth: 1.5,
                        );
                      }).toList(),
                    ),
                  ],
                  // Live TODA Pila Geofence Circles (Synced from Web Admin)
                  if (TodaQueueService.laoagTerminals.isNotEmpty)
                    CircleLayer(
                      circles: TodaQueueService.laoagTerminals.map((term) {
                        return CircleMarker(
                          point: LatLng(
                            term.centerPoint.latitude,
                            term.centerPoint.longitude,
                          ),
                          radius: term.radiusMeters,
                          useRadiusInMeter: true,
                          color: AppTheme.accentEmerald.withValues(alpha: 0.14),
                          borderColor: AppTheme.accentEmerald.withValues(alpha: 0.7),
                          borderStrokeWidth: 2.0,
                        );
                      }).toList(),
                    ),
                  // Marker Layer: Driver Location (YOU) & Live TODA Pila Pins
                  MarkerLayer(
                    markers: [
                      // Driver Location Marker (High Visibility)
                      Marker(
                        point: _driverLocation,
                        width: 76,
                        height: 76,
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            Container(
                              width: 66,
                              height: 66,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: AppTheme.accentEmerald.withValues(alpha: 0.20),
                                border: Border.all(
                                  color: AppTheme.accentEmerald.withValues(alpha: 0.50),
                                  width: 1.5,
                                ),
                              ),
                            ),
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: AppTheme.primarySlate,
                                      borderRadius: BorderRadius.circular(6),
                                      boxShadow: const [
                                        BoxShadow(color: Colors.black26, blurRadius: 4, offset: Offset(0, 1)),
                                      ],
                                    ),
                                    child: Text(
                                      DriverStatsService.bodyNumber == 'Pending'
                                          ? 'YOU'
                                          : 'YOU (#${DriverStatsService.bodyNumber})',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 9,
                                        fontWeight: FontWeight.w900,
                                        letterSpacing: 0.3,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Container(
                                    width: 32,
                                    height: 32,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: AppTheme.accentEmerald,
                                      border: Border.all(color: Colors.white, width: 2.5),
                                      boxShadow: const [
                                        BoxShadow(color: Colors.black38, blurRadius: 6, offset: Offset(0, 2)),
                                      ],
                                    ),
                                    child: const Icon(
                                      Icons.two_wheeler_rounded,
                                      color: Colors.white,
                                      size: 18,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      // Live TODA Pila Pins from Admin Web Portal
                      ...TodaQueueService.laoagTerminals.map(
                        (term) => Marker(
                          point: LatLng(
                            term.centerPoint.latitude,
                            term.centerPoint.longitude,
                          ),
                          width: 140,
                          height: 38,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: AppTheme.primarySlate,
                                width: 1.2,
                              ),
                              boxShadow: const [
                                BoxShadow(color: Colors.black12, blurRadius: 4),
                              ],
                            ),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  const Icon(
                                    Icons.local_taxi_rounded,
                                    size: 12,
                                    color: AppTheme.accentEmerald,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    '${term.name} (${term.radiusMeters.toStringAsFixed(0)}m)',
                                    style: const TextStyle(
                                      fontSize: 9,
                                      fontWeight: FontWeight.w800,
                                      color: AppTheme.primarySlate,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),

          // 2. Floating Top Bar (Uber Driver Style Online/Offline Pill + Pila Rank Card)
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14.0, vertical: 10.0),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _buildCircleAction(
                            icon: Icons.home_rounded,
                            tooltip: 'Back to Home',
                            onTap: _returnToPasadaNorteHome,
                          ),
                          const SizedBox(width: 8),
                          _buildCircleAction(
                            icon: _isHybridSatellite ? Icons.map_rounded : Icons.satellite_alt_rounded,
                            tooltip: _isHybridSatellite ? 'Standard Map' : 'Satellite Map',
                            onTap: () => setState(() => _isHybridSatellite = !_isHybridSatellite),
                          ),
                        ],
                      ),
                      const SizedBox(width: 8),
                      // Center Duty Status Pill
                      Flexible(
                        child: GestureDetector(
                          onTap: _toggleDutyStatus,
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 250),
                            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                            decoration: BoxDecoration(
                              color: _isOnline ? AppTheme.accentEmerald : AppTheme.primarySlate,
                              borderRadius: BorderRadius.circular(30),
                              boxShadow: const [
                                BoxShadow(color: Colors.black26, blurRadius: 10, offset: Offset(0, 3)),
                              ],
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  _isOnline ? Icons.sensors_rounded : Icons.power_settings_new_rounded,
                                  color: Colors.white,
                                  size: 18,
                                ),
                                const SizedBox(width: 6),
                                Flexible(
                                  child: Text(
                                    _isOnline ? 'Online' : 'Offline • Tap to go online',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.w800,
                                      fontSize: 13,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),

                  // Automatic non-blocking offline banner (appears only on real network drop)
                  if (_isNetworkOffline)
                    Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: const Color(0xFFB45309),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: const Row(
                        children: [
                          Icon(Icons.wifi_off_rounded, color: Colors.white, size: 17),
                          SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'No internet connection — reconnecting automatically...',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),

                  // Driver Metrics Quick Action Bar (Clean White Architecture)
                  Row(
                    children: [
                      // Earnings Action Card
                      Expanded(
                        child: GestureDetector(
                          onTap: _showShiftEarningsSheet,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(color: Colors.grey.shade200),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.08),
                                  blurRadius: 8,
                                  offset: const Offset(0, 2),
                                ),
                              ],
                            ),
                            child: Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(6),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFFEF3C7),
                                    shape: BoxShape.circle,
                                    border: Border.all(color: const Color(0xFFFDE68A)),
                                  ),
                                  child: const Icon(Icons.account_balance_wallet_rounded, color: Color(0xFFD97706), size: 16),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text('EARNINGS', style: TextStyle(color: Colors.grey.shade600, fontSize: 9, fontWeight: FontWeight.w700)),
                                      Text(
                                        '₱${DriverStatsService.todayTotalEarnings.toStringAsFixed(0)}',
                                        style: const TextStyle(color: AppTheme.primarySlate, fontSize: 13, fontWeight: FontWeight.w800),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      // Tricycle & Franchise Profile Card
                      Expanded(
                        child: GestureDetector(
                          onTap: _showFranchiseProfileSheet,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(color: Colors.grey.shade200),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.08),
                                  blurRadius: 8,
                                  offset: const Offset(0, 2),
                                ),
                              ],
                            ),
                            child: Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(6),
                                  decoration: const BoxDecoration(
                                    color: AppTheme.accentEmeraldLight,
                                    shape: BoxShape.circle,
                                  ),
                                  child: const Icon(Icons.verified_rounded, color: AppTheme.accentEmerald, size: 16),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text('TODA UNIT', style: TextStyle(color: Colors.grey.shade600, fontSize: 9, fontWeight: FontWeight.w700)),
                                      Text(
                                        DriverStatsService.todaAssociation.isNotEmpty &&
                                                DriverStatsService.todaAssociation !=
                                                    'No Assigned TODA Yet'
                                            ? DriverStatsService.todaAssociation
                                            : DriverStatsService.plateNumber,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(color: AppTheme.primarySlate, fontSize: 12.5, fontWeight: FontWeight.w800),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      // Emergency SOS Panic Button
                      Tooltip(
                        message: 'Emergency SOS',
                        child: Semantics(
                          button: true,
                          label: 'Emergency SOS, Broadcast alert to Laoag PNP and TODA Dispatch',
                          child: InkWell(
                            onTap: _showSosEmergencyDialog,
                            borderRadius: BorderRadius.circular(16),
                            child: Container(
                              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: const Color(0xFFEF4444),
                                borderRadius: BorderRadius.circular(16),
                                boxShadow: [
                                  BoxShadow(
                                    color: const Color(0xFFEF4444).withValues(alpha: 0.3),
                                    blurRadius: 8,
                                    offset: const Offset(0, 2),
                                  ),
                                ],
                              ),
                              child: const Icon(Icons.emergency_rounded, color: Colors.white, size: 24),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),

          // 3. Bottom Driver Pila Queue Status Bar
          Align(
            alignment: Alignment.bottomCenter,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
              decoration: const BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
                boxShadow: [
                  BoxShadow(color: Colors.black12, blurRadius: 16, offset: Offset(0, -4)),
                ],
              ),
              child: Builder(
                builder: (context) {
                  final termId = _activeTerminalId();
                  final currentDynamicRank = termId.isEmpty
                      ? 0
                      : TodaQueueService.getCurrentDriverRank(
                          termId,
                          driverName: widget.fullName,
                        );
                  final isDriverInQueue = currentDynamicRank > 0;
                  String pilaLabel;
                  if (isDriverInQueue) {
                    pilaLabel =
                        'Pila #$currentDynamicRank - ${DriverStatsService.todaAssociation}';
                  } else if (!_isOnline) {
                    pilaLabel = 'Go online to join a Pila';
                  } else if (TodaQueueService.laoagTerminals.isNotEmpty) {
                    final nearest = TodaQueueService.findNearestTerminal(
                      _driverLocation.latitude,
                      _driverLocation.longitude,
                    );
                    final distM = nearest.distanceMeters.round();
                    pilaLabel = distM < 1000
                        ? '${distM}m from ${nearest.terminal.todaCode}'
                        : '${(distM / 1000).toStringAsFixed(1)}km from ${nearest.terminal.todaCode}';
                  } else {
                    pilaLabel = 'Not in Pila • Outside Bay';
                  }

                  return Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _showDigitalPilaStatusSheet,
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(0, 48),
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                          ),
                          icon: const Icon(Icons.format_list_numbered_rounded, size: 18),
                          label: const Text(
                            'Queue Status',
                            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        flex: 2,
                        child: ElevatedButton(
                          onPressed: _showDigitalPilaStatusSheet,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: isDriverInQueue
                                ? AppTheme.accentEmerald
                                : AppTheme.primarySlate,
                            foregroundColor: Colors.white,
                            minimumSize: const Size(0, 48),
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                          ),
                          child: Text(
                            pilaLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),

          // 4. Floating Action Buttons (Above Bottom Sheet)
          // 4a. Bottom Left: Hotspot Flame Toggle
          Positioned(
            left: 16,
            bottom: 120,
            child: _buildCircleAction(
              icon: _showHotspots ? Icons.local_fire_department_rounded : Icons.local_fire_department_outlined,
              color: _showHotspots ? const Color(0xFFEF4444) : AppTheme.primarySlate,
              onTap: () {
                setState(() => _showHotspots = !_showHotspots);
                              },
            ),
          ),

          // 4b. Bottom Right: Recenter on Driver Location
          Positioned(
            right: 16,
            bottom: 120,
            child: _buildCircleAction(
              icon: Icons.my_location_rounded,
              onTap: _recenterOnRealGps,
            ),
          ),
        ],
      ),
            DriverActivityScreen(fullName: widget.fullName),
            DriverAccountScreen(fullName: widget.fullName),
          ],
        ),
        bottomNavigationBar: Container(
          decoration: const BoxDecoration(
            color: Colors.white,
            border: Border(
              top: BorderSide(color: Color(0xFFF1F5F9), width: 1.2),
            ),
          ),
          child: BottomNavigationBar(
            currentIndex: _currentIndex,
            onTap: (index) => setState(() => _currentIndex = index),
            backgroundColor: Colors.white,
            elevation: 0,
            selectedItemColor: AppTheme.accentEmerald,
            unselectedItemColor: Colors.grey.shade500,
            selectedLabelStyle: const TextStyle(
              fontWeight: FontWeight.w700,
              fontSize: 11.5,
            ),
            unselectedLabelStyle: const TextStyle(
              fontWeight: FontWeight.w500,
              fontSize: 11.5,
            ),
            type: BottomNavigationBarType.fixed,
            items: [
              const BottomNavigationBarItem(
                icon: Icon(Icons.home_outlined),
                activeIcon: Icon(Icons.home_rounded),
                label: 'Home',
              ),
              const BottomNavigationBarItem(
                icon: Icon(Icons.receipt_long_outlined),
                activeIcon: Icon(Icons.receipt_long_rounded),
                label: 'Activity',
              ),
              BottomNavigationBarItem(
                icon: _buildAccountNavIcon(active: false),
                activeIcon: _buildAccountNavIcon(active: true),
                label: 'Account',
              ),
            ],
          ),
        ),
    ),
    );
  }

  Widget _buildAccountNavIcon({required bool active}) {
    final alert = SupabaseService.activeRenewalAlertNotifier.value;
    final icon = Icon(
      active ? Icons.person_rounded : Icons.person_outline_rounded,
    );
    if (alert == null) return icon;

    final isOnReview = alert['renewal_status'] == 'on_review';
    final dotColor =
        isOnReview ? const Color(0xFFF59E0B) : const Color(0xFFDC2626);

    return Stack(
      clipBehavior: Clip.none,
      children: [
        icon,
        Positioned(
          right: -3,
          top: -2,
          child: Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(
              color: dotColor,
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white, width: 1.5),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildCircleAction({
    required IconData icon,
    required VoidCallback onTap,
    String? tooltip,
    Color? color,
  }) {
    final btn = Material(
      color: Colors.white,
      shape: const CircleBorder(),
      elevation: 4,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(13.0),
          child: Icon(icon, size: 22, color: color ?? AppTheme.primarySlate),
        ),
      ),
    );
    if (tooltip == null || tooltip.isEmpty) return btn;
    return Tooltip(message: tooltip, child: Semantics(button: true, label: tooltip, child: btn));
  }
}
