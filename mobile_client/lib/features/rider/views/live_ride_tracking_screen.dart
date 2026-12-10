import 'dart:async';
import 'dart:math';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import '../../../core/services/location_service.dart';
import '../../../core/services/resilient_tile_provider.dart';
import '../../../core/services/session_cache_service.dart';
import '../../../core/services/sound_alert_service.dart';
import '../../../core/services/supabase_service.dart';
import '../../../core/services/system_notification_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../fare/services/fare_calculator_service.dart';
import '../models/activity_trip_model.dart';
import 'driver_voice_call_screen.dart';

enum _RidePhase {
  findingDriver, // Dispatching & finding a nearby TODA driver
  noDriverFound, // Search timed out with no driver accepting
  driverHeadingToPickup, // Driver is heading to passenger pickup location
  headingToDestination, // Passenger is on board heading to destination
  arrivedAtDestination, // Passenger has arrived at destination
}

class LiveRideTrackingScreen extends StatefulWidget {
  final String passengerName;
  final LocationPoint pickupPoint;
  final LocationPoint dropoffPoint;
  final List<LatLng> routePolyline;
  final FareBreakdown fareBreakdown;
  final String paymentMethod;
  final String deliveryNotes;
  final bool autoAcceptForTesting;
  final int searchTimeoutSeconds;

  const LiveRideTrackingScreen({
    super.key,
    required this.passengerName,
    required this.pickupPoint,
    required this.dropoffPoint,
    required this.routePolyline,
    required this.fareBreakdown,
    required this.paymentMethod,
    this.deliveryNotes = '',
    this.autoAcceptForTesting = false,
    this.searchTimeoutSeconds = 60,
  });

  @override
  State<LiveRideTrackingScreen> createState() => _LiveRideTrackingScreenState();
}

class _LiveRideTrackingScreenState extends State<LiveRideTrackingScreen>
    with SingleTickerProviderStateMixin {
  final MapController _mapController = MapController();
  Timer? _dispatchTimer;
  Timer? _trackingTimer;
  late AnimationController _radarPulseController;

  _RidePhase _ridePhase = _RidePhase.findingDriver;
  bool _isSheetExpanded = false;
  int _waitSecondsElapsed = 0;
  bool _showRiderAcceptedPrompt = false;
  Timer? _riderAcceptedPromptTimer;
  StreamSubscription<Map<String, dynamic>>? _rideAcceptedSubscription;
  StreamSubscription<Map<String, dynamic>>? _passengerChatSub;
  StreamSubscription<Map<String, dynamic>>? _callSignalSub;
  StreamSubscription<Map<String, dynamic>>? _stageUpdateSub;
  bool _recordedCompletedActivity = false;
  bool _isDriverArrivedAtPickup = false;
  bool _isReceivingLiveDriverTelemetry = false;
  DateTime? _lastCameraFollowAt;
  bool _isChatScreenOpen = false;
  bool _isCallScreenOpen = false;
  int _unreadChatCount = 0;
  String? _activeRideId;

  bool _matchesActiveRide(Map<String, dynamic> payload) {
    final incoming = (payload['ride_id'] ?? '').toString();
    return incoming.isEmpty ||
        _activeRideId == null ||
        incoming == _activeRideId;
  }

  // Phase 1: Street-snapped Tricycle Approach Path (from nearest TODA terminal to passenger pickup)
  List<LatLng> _tricycleApproachPath = [];
  int _currentApproachIndex = 0;
  int _etaToPassengerMinutes = 2;
  double _distanceToPassengerMeters = 420;

  // Phase 2: Street-snapped Passenger Journey Path (from pickupPoint to dropoffPoint)
  List<LatLng> _destinationRoutePath = [];
  int _currentDestinationIndex = 0;
  double _totalTripDistanceKm = 1.2;
  int _totalTripDurationMinutes = 4;
  double _remainingDestinationKm = 1.2;
  int _etaToDestinationMinutes = 4;

  // Live Vehicle Position & Accurate Forward Street Bearing (0 rad = North / Up)
  late LatLng _tricycleLivePos;
  double _tricycleBearingRadians = 0.0;

  // Selected Mood during this trip (0..4, default 3 = Happy)
  int _selectedMoodIndex = 3;
  final TextEditingController _lowRatingFeedbackController =
      TextEditingController();
  final Set<String> _selectedLowRatingReasons = <String>{};
  bool _showLowRatingError = false;
  bool _isCameraAutoFollowEnabled = true;
  bool _isRefreshingPassengerRoute = false;
  DateTime? _lastPassengerRerouteAt;
  String _passengerPhone = '';

  // Verified Driver & Vehicle Documentation Data (populated live from ride_accepted)
  late final Map<String, String> _matchedDriver = {
    'name': 'Assigned Driver',
    'rating': '5.0',
    'rideOrders': '0',
    'yearsExp': '1',
    'memberSince': 'PasadaNorte Verified',
    'toda': 'PasadaNorte TODA',
    'bodyNumber': '',
    'plateNumber': '',
    'phone': widget.autoAcceptForTesting ? '+63 917 840 2291' : '',
    'vehicleModel': 'PasadaNorte Tricycle',
    'color': 'Laoag City TODA',
    'vehicleHeadline': 'PasadaNorte Tricycle',
    'verifiedBadge': '1:1 Biometric & 4-Angle Vehicle Verified',
  };

  @override
  void initState() {
    super.initState();
    _radarPulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1800),
    );
    if (!WidgetsBinding
        .instance.platformDispatcher.accessibilityFeatures.disableAnimations) {
      _radarPulseController.repeat(reverse: true);
    }

    _totalTripDistanceKm = max(0.3, widget.fareBreakdown.distanceKm);
    _totalTripDurationMinutes =
        max(2, (_totalTripDistanceKm / 0.36).ceil().clamp(2, 25));
    _remainingDestinationKm = _totalTripDistanceKm;
    _etaToDestinationMinutes = _totalTripDurationMinutes;
    _activeRideId = 'RIDE_${DateTime.now().millisecondsSinceEpoch}';

    _destinationRoutePath = widget.routePolyline.length >= 2
        ? List<LatLng>.from(widget.routePolyline)
        : [widget.pickupPoint.latLng, widget.dropoffPoint.latLng];

    _tricycleLivePos = LocationPoint(
      name: 'Nearest Queued TODA Terminal',
      latitude: widget.pickupPoint.latitude + 0.0024,
      longitude: widget.pickupPoint.longitude - 0.0020,
      zoneCode: 'TODA',
    ).latLng;

    _prepareRoutesAndStartDispatch();

    try {
      SupabaseService.getDispatchChannel();
      _rideAcceptedSubscription =
          SupabaseService.onRideAccepted.listen((payload) {
        if (!_matchesActiveRide(payload)) return;
        if (_ridePhase == _RidePhase.findingDriver && mounted) {
          _dispatchTimer?.cancel();
          if (payload['driver_name'] != null) {
            _matchedDriver['name'] = payload['driver_name'] as String;
          }
          if (payload['vehicle_headline'] != null) {
            _matchedDriver['vehicleHeadline'] =
                payload['vehicle_headline'] as String;
          }
          if (payload['body_number'] != null) {
            _matchedDriver['bodyNumber'] = payload['body_number'] as String;
          }
          if (payload['phone'] != null) {
            _matchedDriver['phone'] = payload['phone'] as String;
          }
          if (payload['plate_number'] != null) {
            _matchedDriver['plateNumber'] = payload['plate_number'] as String;
          }
          if (payload['toda'] != null) {
            _matchedDriver['toda'] = payload['toda'] as String;
          }
          if (payload['driver_photo_url'] != null &&
              payload['driver_photo_url'].toString().trim().isNotEmpty) {
            _matchedDriver['photoUrl'] =
                payload['driver_photo_url'].toString().trim();
          }
          if (payload['driver_lat'] != null && payload['driver_lng'] != null) {
            final dLat = (payload['driver_lat'] as num).toDouble();
            final dLng = (payload['driver_lng'] as num).toDouble();
            _tricycleLivePos = LatLng(dLat, dLng);
            final distKm = LocationService.calculateDistanceInKm(
              dLat,
              dLng,
              widget.pickupPoint.latitude,
              widget.pickupPoint.longitude,
            );
            _distanceToPassengerMeters = (distKm * 1000.0).clamp(0.0, 50000.0);
            _etaToPassengerMinutes = max(1, (distKm / 0.30).ceil());
            unawaited(_refreshApproachPathFromRealDriver(dLat, dLng));
          }
          _beginDriverApproachPhase();
        }
      });
      _passengerChatSub = SupabaseService.onTripChatMessage.listen((msg) {
        if (!mounted || !_matchesActiveRide(msg)) return;
        final sender = (msg['sender'] ?? '').toString();
        if (sender == 'driver' && !_isChatScreenOpen) {
          setState(() {
            _unreadChatCount++;
          });
        }
      });
      _callSignalSub = SupabaseService.onTripCallSignal.listen((signal) {
        if (!mounted || !_matchesActiveRide(signal)) return;
        final callerRole = (signal['caller_role'] ?? '').toString();
        final state = (signal['state'] ?? '').toString();
        if (callerRole == 'driver' &&
            state == 'ringing' &&
            !_isCallScreenOpen) {
          _isCallScreenOpen = true;
          ScaffoldMessenger.of(context).hideCurrentSnackBar();
          Navigator.of(context, rootNavigator: true)
              .push(
                MaterialPageRoute(
                  builder: (_) => DriverVoiceCallScreen(
                    driverData: _matchedDriver,
                    isIncoming: true,
                    rideId: _activeRideId,
                  ),
                ),
              )
              .whenComplete(() {
            _isCallScreenOpen = false;
          });
        }
      });
      _stageUpdateSub = SupabaseService.onTripStageUpdate.listen((payload) {
        if (!mounted || !_matchesActiveRide(payload)) return;
        final stage = (payload['stage'] ?? '').toString();
        if (stage == 'driver_en_route_telemetry') {
          if (_ridePhase == _RidePhase.driverHeadingToPickup &&
              !_isDriverArrivedAtPickup) {
            _trackingTimer?.cancel();
            _isReceivingLiveDriverTelemetry = true;
            final lat = (payload['lat'] as num?)?.toDouble();
            final lng = (payload['lng'] as num?)?.toDouble();
            final meters = double.tryParse((payload['reason'] ?? '').toString());
            setState(() {
              if (lat != null && lng != null) {
                final nextPos = LatLng(lat, lng);
                _tricycleBearingRadians =
                    _computeBearingRadians(_tricycleLivePos, nextPos);
                _tricycleLivePos = nextPos;
                _currentApproachIndex = _findNearestPolylineIndex(
                  _tricycleApproachPath,
                  nextPos,
                  minIndex: _currentApproachIndex,
                );
              }
              if (meters != null) {
                _distanceToPassengerMeters = max(35.0, meters);
                _etaToPassengerMinutes =
                    max(1, (_distanceToPassengerMeters / 220).ceil());
              }
            });
            _followDriverApproach();
          }
        } else if (stage == 'arrivedAtPickup') {
          _trackingTimer?.cancel();
          setState(() {
            _isDriverArrivedAtPickup = true;
            _tricycleLivePos = widget.pickupPoint.latLng;
            _distanceToPassengerMeters = 0;
            _etaToPassengerMinutes = 0;
          });
          SystemNotificationService.showDriverArrivedNotification(
            driverName: _matchedDriver['name'] ?? 'Assigned Driver',
            pickupLocation: widget.pickupPoint.name,
            plateNumber: _matchedDriver['plateNumber'] ?? _matchedDriver['bodyNumber'],
          );
        } else if (stage == 'inTransitToDropoff') {
          _isDriverArrivedAtPickup = false;
          if (_ridePhase != _RidePhase.headingToDestination) {
            _beginHeadingToDestinationPhase();
          }
        } else if (stage == 'driver_route_updated') {
          final rawPoly = payload['polyline'];
          if (rawPoly is List && rawPoly.length >= 2) {
            final parsed = <LatLng>[];
            for (final pt in rawPoly) {
              if (pt is List && pt.length >= 2 && pt[0] is num && pt[1] is num) {
                parsed.add(LatLng((pt[0] as num).toDouble(), (pt[1] as num).toDouble()));
              }
            }
            if (parsed.length >= 2 && mounted) {
              final forStage = (payload['for_stage'] ?? '').toString();
              setState(() {
                if (forStage == 'enRouteToPickup' ||
                    _ridePhase == _RidePhase.driverHeadingToPickup) {
                  _tricycleApproachPath = parsed;
                  _currentApproachIndex = 0;
                } else {
                  _destinationRoutePath = parsed;
                  _currentDestinationIndex = 0;
                }
              });
            }
          }
        } else if (stage == 'driver_in_transit_telemetry') {
          if (_ridePhase == _RidePhase.headingToDestination) {
            _trackingTimer?.cancel();
            _isReceivingLiveDriverTelemetry = true;
            final lat = (payload['lat'] as num?)?.toDouble();
            final lng = (payload['lng'] as num?)?.toDouble();
            final meters = double.tryParse((payload['reason'] ?? '').toString());
            LatLng? movedPos;
            setState(() {
              if (lat != null && lng != null) {
                final nextPos = LatLng(lat, lng);
                movedPos = nextPos;
                _tricycleBearingRadians =
                    _computeBearingRadians(_tricycleLivePos, nextPos);
                _tricycleLivePos = nextPos;
                _currentDestinationIndex = _findNearestPolylineIndex(
                  _destinationRoutePath,
                  nextPos,
                  minIndex: _currentDestinationIndex,
                );
              }
              if (meters != null) {
                _remainingDestinationKm = max(0.035, meters / 1000.0);
                _etaToDestinationMinutes =
                    max(1, (_remainingDestinationKm / 0.36).ceil());
              }
            });
            if (movedPos != null) {
              unawaited(_maybeRefreshPassengerDestinationRoute(movedPos!));
            }
            _followActiveDestinationJourney();
          }
        } else if (stage == 'tripCompleted') {
          if (_ridePhase != _RidePhase.arrivedAtDestination) {
            _triggerArrivedAtDestinationPhase();
          }
        } else if (stage == 'canceled_by_driver') {
          _trackingTimer?.cancel();
          _dispatchTimer?.cancel();
          _riderAcceptedPromptTimer?.cancel();
          SoundAlertService.stop();
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(
              const SnackBar(
                content: Text(
                  'Driver canceled the dispatch. Returning to booking screen...',
                ),
                backgroundColor: AppTheme.cancelRed,
              ),
            );
          Navigator.of(context, rootNavigator: true)
              .popUntil((route) => route.isFirst);
        }
      });
    } catch (_) {}
  }

  Future<void> _maybeRefreshPassengerDestinationRoute(LatLng driverPos) async {
    if (_isRefreshingPassengerRoute || _destinationRoutePath.length < 2) return;
    final offRouteMeters = LocationService.distanceToPolylineMeters(
      driverPos,
      _destinationRoutePath,
    );
    if (offRouteMeters <= 38.0) return;
    final now = DateTime.now();
    if (_lastPassengerRerouteAt != null &&
        now.difference(_lastPassengerRerouteAt!) < const Duration(seconds: 6)) {
      return;
    }
    _isRefreshingPassengerRoute = true;
    _lastPassengerRerouteAt = now;
    try {
      final refreshed = await LocationService.fetchRoadRoute(
        LocationPoint(
          latitude: driverPos.latitude,
          longitude: driverPos.longitude,
          name: 'Driver Live GPS',
        ),
        widget.dropoffPoint,
      );
      if (mounted && refreshed.polylinePoints.length >= 2) {
        setState(() {
          _destinationRoutePath = refreshed.polylinePoints;
          _currentDestinationIndex = 0;
        });
      }
    } catch (_) {
    } finally {
      _isRefreshingPassengerRoute = false;
    }
  }

  // Accurate spherical bearing in radians where 0 = North (up), pi/2 = East (right)
  double _computeBearingRadians(LatLng from, LatLng to) {
    final dLat = to.latitude - from.latitude;
    final dLng = to.longitude - from.longitude;
    if (dLat.abs() < 1e-7 && dLng.abs() < 1e-7) {
      return _tricycleBearingRadians;
    }
    final lat1 = from.latitude * pi / 180.0;
    final lat2 = to.latitude * pi / 180.0;
    final dLon = (to.longitude - from.longitude) * pi / 180.0;
    final y = sin(dLon) * cos(lat2);
    final x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon);
    return atan2(y, x);
  }

  // Looks ahead along the polyline so the vehicle always points cleanly toward the next road segment
  double _computeForwardBearingOnPath(List<LatLng> path, int index) {
    if (path.length < 2) return _tricycleBearingRadians;
    final int clampedIdx = index.clamp(0, path.length - 1);
    final LatLng current = path[clampedIdx];

    for (int nextIdx = clampedIdx + 1; nextIdx < path.length; nextIdx++) {
      final candidate = path[nextIdx];
      final dLat = (candidate.latitude - current.latitude).abs();
      final dLng = (candidate.longitude - current.longitude).abs();
      if (dLat > 2e-5 || dLng > 2e-5) {
        return _computeBearingRadians(current, candidate);
      }
    }

    if (clampedIdx > 0) {
      return _computeBearingRadians(path[clampedIdx - 1], current);
    }
    return _tricycleBearingRadians;
  }

  Future<void> _refreshApproachPathFromRealDriver(
    double driverLat,
    double driverLng,
  ) async {
    try {
      final driverOrigin = LocationPoint(
        name: 'Driver Location',
        latitude: driverLat,
        longitude: driverLng,
        zoneCode: 'TODA',
      );
      final route = await LocationService.fetchRoadRoute(
        driverOrigin,
        widget.pickupPoint,
      );
      if (!mounted) return;
      if (route.polylinePoints.length >= 2) {
        setState(() {
          _tricycleApproachPath = route.polylinePoints;
          _currentApproachIndex = 0;
          _tricycleBearingRadians =
              _computeForwardBearingOnPath(_tricycleApproachPath, 0);
          _distanceToPassengerMeters =
              (route.distanceKm * 1000.0).clamp(0.0, 50000.0);
          _etaToPassengerMinutes = max(1, route.durationMinutes);
        });
      }
    } catch (_) {}
  }

  Future<void> _prepareRoutesAndStartDispatch() async {
    final todaStartPoint = LocationPoint(
      name: 'Laoag TODA Terminal Dispatch Point',
      latitude: widget.pickupPoint.latitude + 0.0024,
      longitude: widget.pickupPoint.longitude - 0.0020,
      zoneCode: 'TODA',
    );

    final approachRoute = await LocationService.fetchRoadRoute(
      todaStartPoint,
      widget.pickupPoint,
    );

    if (_destinationRoutePath.length < 4) {
      final destRoute = await LocationService.fetchRoadRoute(
        widget.pickupPoint,
        widget.dropoffPoint,
      );
      if (destRoute.polylinePoints.length >= 2) {
        _destinationRoutePath = destRoute.polylinePoints;
        _totalTripDistanceKm = destRoute.distanceKm;
        _totalTripDurationMinutes = destRoute.durationMinutes;
      }
    }

    if (!mounted) return;
    setState(() {
      _tricycleApproachPath = approachRoute.polylinePoints.isNotEmpty
          ? approachRoute.polylinePoints
          : [todaStartPoint.latLng, widget.pickupPoint.latLng];
      _currentApproachIndex = 0;
      _tricycleLivePos = _tricycleApproachPath.first;
      _tricycleBearingRadians =
          _computeForwardBearingOnPath(_tricycleApproachPath, 0);
      _distanceToPassengerMeters =
          (approachRoute.distanceKm * 1000).clamp(120, 1200);
      _etaToPassengerMinutes = approachRoute.durationMinutes.clamp(1, 4);
    });

    // Load passenger phone safely before broadcasting (bounded timeout + try/catch
    // so tests without SharedPreferences mock never block or throw).
    try {
      final savedSession = await SessionCacheService.getSavedSession()
          .timeout(const Duration(milliseconds: 200));
      final phone = savedSession?.phoneNumber.trim() ?? '';
      if (phone.isNotEmpty) _passengerPhone = phone;
    } catch (_) {}

    SupabaseService.joinRideChannel(_activeRideId);

    // Broadcast ride request to all online drivers via Supabase Realtime WebSocket
    unawaited(
      SupabaseService.broadcastRideRequest(
        rideId: _activeRideId,
        passengerName: widget.passengerName,
        passengerPhone: _passengerPhone,
        pickupName: widget.pickupPoint.name,
        pickupLat: widget.pickupPoint.latitude,
        pickupLng: widget.pickupPoint.longitude,
        dropoffName: widget.dropoffPoint.name,
        dropoffLat: widget.dropoffPoint.latitude,
        dropoffLng: widget.dropoffPoint.longitude,
        fare: widget.fareBreakdown.finalFare,
        regularFare: widget.fareBreakdown.grossFare,
        distanceKm: widget.fareBreakdown.distanceKm,
        passengerCategory: widget.fareBreakdown.category.name.toUpperCase(),
        paymentMethod: widget.paymentMethod,
        deliveryNotes: widget.deliveryNotes,
      ),
    );

    _startWaitingForAcceptance();
  }

  void _startWaitingForAcceptance() {
    _dispatchTimer?.cancel();
    _dispatchTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) return;
      setState(() {
        _waitSecondsElapsed++;
      });
      // Fast-forward only if explicitly enabled for automated unit tests
      if (widget.autoAcceptForTesting && _waitSecondsElapsed >= 3) {
        timer.cancel();
        _beginDriverApproachPhase();
        return;
      }
      if (!widget.autoAcceptForTesting &&
          _waitSecondsElapsed >= widget.searchTimeoutSeconds) {
        timer.cancel();
        _radarPulseController.stop();
        unawaited(
          SupabaseService.broadcastTripStageUpdate(
            stage: 'canceled_by_passenger',
            reason: 'Search timed out — no drivers available',
            rideId: _activeRideId,
          ),
        );
        setState(() {
          _ridePhase = _RidePhase.noDriverFound;
        });
      }
    });
  }

  void _retryDriverSearch() {
    _dispatchTimer?.cancel();
    _activeRideId = 'RIDE-${DateTime.now().millisecondsSinceEpoch}';
    setState(() {
      _waitSecondsElapsed = 0;
      _ridePhase = _RidePhase.findingDriver;
    });
    _radarPulseController.repeat();
    unawaited(
      SupabaseService.broadcastRideRequest(
        rideId: _activeRideId,
        passengerName: widget.passengerName,
        passengerPhone: _passengerPhone,
        pickupName: widget.pickupPoint.name,
        pickupLat: widget.pickupPoint.latitude,
        pickupLng: widget.pickupPoint.longitude,
        dropoffName: widget.dropoffPoint.name,
        dropoffLat: widget.dropoffPoint.latitude,
        dropoffLng: widget.dropoffPoint.longitude,
        fare: widget.fareBreakdown.finalFare,
        regularFare: widget.fareBreakdown.subtotal,
        distanceKm: widget.fareBreakdown.distanceKm,
        passengerCategory: widget.fareBreakdown.category.name.toUpperCase(),
        paymentMethod: widget.paymentMethod,
        deliveryNotes: widget.deliveryNotes,
      ),
    );
    _startWaitingForAcceptance();
  }

  void _beginDriverApproachPhase() {
    if (!mounted) return;
    try {
      HapticFeedback.mediumImpact();
    } catch (_) {}
    setState(() {
      _ridePhase = _RidePhase.driverHeadingToPickup;
      _showRiderAcceptedPrompt = true;
    });

    // Immediate ring noise and vibration alert when driver accepts
    SoundAlertService.playDispatchOfferChime();
    SystemNotificationService.showDriverAcceptedNotification(
      driverName: _matchedDriver['name'] ?? 'Assigned Driver',
      bodyNumber: _matchedDriver['bodyNumber'] ?? '',
    );

    _riderAcceptedPromptTimer?.cancel();
    _riderAcceptedPromptTimer = Timer(const Duration(seconds: 3), () {
      _dismissRiderAcceptedPrompt();
    });

    if (!widget.autoAcceptForTesting) {
      // Live mode: tricycle marker moves only on real driver GPS telemetry updates.
      _followDriverApproach();
      return;
    }

    final double initialDistMeters =
        _distanceToPassengerMeters > 0 ? _distanceToPassengerMeters : 400;
    final int initialEtaMins =
        _etaToPassengerMinutes > 0 ? _etaToPassengerMinutes : 2;
    final int divisor = widget.autoAcceptForTesting ? 10 : 25;
    final int stepIncrement =
        max(1, (_tricycleApproachPath.length / divisor).ceil());
    final int maxApproachIndex = widget.autoAcceptForTesting
        ? max(0, _tricycleApproachPath.length - 1)
        : (_tricycleApproachPath.length > 3
            ? _tricycleApproachPath.length - 3
            : max(0, _tricycleApproachPath.length - 1));

    _trackingTimer?.cancel();
    _trackingTimer = Timer.periodic(
        Duration(milliseconds: widget.autoAcceptForTesting ? 550 : 650),
        (timer) {
      if (!mounted) return;
      if (_isDriverArrivedAtPickup || _isReceivingLiveDriverTelemetry) {
        timer.cancel();
        return;
      }
      if (_tricycleApproachPath.length > 1 &&
          _currentApproachIndex < maxApproachIndex) {
        setState(() {
          _currentApproachIndex = min(
            maxApproachIndex,
            _currentApproachIndex + stepIncrement,
          );
          _tricycleLivePos = _tricycleApproachPath[_currentApproachIndex];
          _tricycleBearingRadians = _computeForwardBearingOnPath(
            _tricycleApproachPath,
            _currentApproachIndex,
          );

          final remainingRatio = 1.0 -
              (_currentApproachIndex / (_tricycleApproachPath.length - 1));
          final minMeters = widget.autoAcceptForTesting ? 0.0 : 35.0;
          _distanceToPassengerMeters =
              (initialDistMeters * remainingRatio).clamp(minMeters, initialDistMeters);
          _etaToPassengerMinutes =
              (initialEtaMins * remainingRatio).ceil().clamp(1, initialEtaMins);
        });
        _followDriverApproach();
      } else {
        timer.cancel();
        // In automated tests (autoAcceptForTesting), fast-forward to Phase 2.
        if (widget.autoAcceptForTesting) {
          _beginHeadingToDestinationPhase();
        }
      }
    });
  }

  @override
  void reassemble() {
    super.reassemble();
  }

  // PHASE 2: Rider takes passenger and heads along road route from Point A (Pickup) to Point B (Destination)
  void _beginHeadingToDestinationPhase() {
    _trackingTimer?.cancel();
    _isReceivingLiveDriverTelemetry = false;
    if (!mounted) return;

    setState(() {
      _ridePhase = _RidePhase.headingToDestination;
      _isSheetExpanded = false;
      _currentDestinationIndex = 0;
      _tricycleLivePos = _destinationRoutePath.first;
      // Immediately orient the tricycle along the street toward the passenger's destination!
      _tricycleBearingRadians =
          _computeForwardBearingOnPath(_destinationRoutePath, 0);
      _remainingDestinationKm = _totalTripDistanceKm;
      _etaToDestinationMinutes = _totalTripDurationMinutes;
    });

    SystemNotificationService.showTripStartedNotification(
      dropoffLocation: widget.dropoffPoint.name,
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _fitDestinationRouteBounds();
      }
    });

    if (!widget.autoAcceptForTesting) {
      // Live mode: wait for real driver GPS telemetry and tripCompleted stage updates.
      return;
    }

    // Automated tests only: advance along the road polyline
    final int stepIncrement =
        max(1, (_destinationRoutePath.length / 25).ceil());
    final int maxDestIndex = widget.autoAcceptForTesting
        ? max(0, _destinationRoutePath.length - 1)
        : (_destinationRoutePath.length > 3
            ? _destinationRoutePath.length - 3
            : max(0, _destinationRoutePath.length - 1));

    _trackingTimer =
        Timer.periodic(const Duration(milliseconds: 650), (timer) {
      if (!mounted || _isReceivingLiveDriverTelemetry) {
        timer.cancel();
        return;
      }
      if (_destinationRoutePath.length > 1 &&
          _currentDestinationIndex < maxDestIndex) {
        setState(() {
          _currentDestinationIndex = min(
            maxDestIndex,
            _currentDestinationIndex + stepIncrement,
          );
          _tricycleLivePos = _destinationRoutePath[_currentDestinationIndex];
          _tricycleBearingRadians = _computeForwardBearingOnPath(
            _destinationRoutePath,
            _currentDestinationIndex,
          );

          final remainingRatio = 1.0 -
              (_currentDestinationIndex / (_destinationRoutePath.length - 1));
          final minKm = widget.autoAcceptForTesting ? 0.0 : 0.035;
          _remainingDestinationKm =
              (_totalTripDistanceKm * remainingRatio).clamp(
            minKm,
            _totalTripDistanceKm,
          );
          _etaToDestinationMinutes =
              (_totalTripDurationMinutes * remainingRatio)
                  .ceil()
                  .clamp(1, _totalTripDurationMinutes);
        });
        _followActiveDestinationJourney();
      } else {
        timer.cancel();
        if (widget.autoAcceptForTesting) {
          _triggerArrivedAtDestinationPhase();
        }
      }
    });
  }

  // PHASE 3: Passenger has arrived at their destination
  void _triggerArrivedAtDestinationPhase() {
    _trackingTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _ridePhase = _RidePhase.arrivedAtDestination;
      _isSheetExpanded = false;
      _currentDestinationIndex = _destinationRoutePath.length - 1;
      _tricycleLivePos = widget.dropoffPoint.latLng;
      _remainingDestinationKm = 0.0;
      _etaToDestinationMinutes = 0;
    });
    if (!_recordedCompletedActivity) {
      _recordedCompletedActivity = true;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      ActivityRepository.addTrip(
        ActivityTrip(
          id: 'TRIP-$nowMs',
          title: widget.dropoffPoint.name,
          dateTime: DateTime.now(),
          status: ActivityStatus.completed,
          vehicleType: widget.deliveryNotes.trim().isNotEmpty
              ? 'PasaDeliver Express'
              : 'PasadaNorte Tricycle',
          vehicleSubtitle:
              '${widget.fareBreakdown.distanceKm.toStringAsFixed(1)} km · Completed',
          pickupLocation: widget.pickupPoint.name,
          dropoffLocation: widget.dropoffPoint.name,
          tripFare: widget.fareBreakdown.grossFare,
          discount: widget.fareBreakdown.discountAmount,
          paymentMethod: widget.paymentMethod,
          transactionId: 'TRX${nowMs.toString().substring(4)}',
          bookingId: 'BKG${nowMs.toString().substring(6)}',
          driverName: _matchedDriver['name'] ?? 'Assigned Driver',
          driverVehicle:
              _matchedDriver['vehicleHeadline'] ?? 'PasadaNorte Tricycle',
          isDelivery: widget.deliveryNotes.trim().isNotEmpty,
          packageDescription: widget.deliveryNotes.trim().isNotEmpty
              ? widget.deliveryNotes.trim()
              : null,
        ),
      );
    }
    SystemNotificationService.showTripCompletedNotification(
      fareAmount: widget.fareBreakdown.finalFare,
      paymentMethod: 'Cash',
    );
    _mapController.move(widget.dropoffPoint.latLng, 17.5);
  }

  void _fitDestinationRouteBounds() {
    try {
      final pointsToFit = <LatLng>[
        widget.pickupPoint.latLng,
        _tricycleLivePos,
        widget.dropoffPoint.latLng,
        ..._destinationRoutePath,
      ];
      final bounds = LatLngBounds.fromPoints(pointsToFit);
      _mapController.fitCamera(
        CameraFit.bounds(
          bounds: bounds,
          padding: const EdgeInsets.fromLTRB(54, 150, 54, 95),
          maxZoom: 17.5,
        ),
      );
    } catch (_) {
      _mapController.move(widget.dropoffPoint.latLng, 17.5);
    }
  }

  int _findNearestPolylineIndex(
    List<LatLng> path,
    LatLng pos, {
    int minIndex = 0,
  }) {
    if (path.isEmpty) return 0;
    final start = minIndex.clamp(0, path.length - 1);
    int bestIdx = start;
    double bestDistSq = double.infinity;
    for (int i = start; i < path.length; i++) {
      final dLat = path[i].latitude - pos.latitude;
      final dLng = path[i].longitude - pos.longitude;
      final distSq = dLat * dLat + dLng * dLng;
      if (distSq < bestDistSq) {
        bestDistSq = distSq;
        bestIdx = i;
      }
    }
    return bestIdx;
  }

  // Smoothly updates the map camera as the vehicle moves from Point A toward Point B
  // so both the moving tricycle and the destination (Point B) remain clearly framed on screen
  void _followActiveDestinationJourney() {
    if (!_isCameraAutoFollowEnabled) return;
    if (_isReceivingLiveDriverTelemetry) {
      final now = DateTime.now();
      if (_lastCameraFollowAt != null &&
          now.difference(_lastCameraFollowAt!) <
              const Duration(milliseconds: 1200)) {
        return;
      }
      _lastCameraFollowAt = now;
    }
    try {
      final remainingSlice = _destinationRoutePath.sublist(
        _currentDestinationIndex.clamp(0, _destinationRoutePath.length - 1),
      );
      final points = <LatLng>[
        _tricycleLivePos,
        widget.dropoffPoint.latLng,
        ...remainingSlice,
      ];
      final bounds = LatLngBounds.fromPoints(points);
      _mapController.fitCamera(
        CameraFit.bounds(
          bounds: bounds,
          padding: const EdgeInsets.fromLTRB(62, 155, 62, 100),
          maxZoom: 17.5,
        ),
      );
    } catch (_) {}
  }

  // Smoothly updates map camera so passenger watches the approaching tricycle close in
  // without needing to swipe or pan the screen
  void _followDriverApproach() {
    if (!_isCameraAutoFollowEnabled) return;
    if (_isReceivingLiveDriverTelemetry) {
      final now = DateTime.now();
      if (_lastCameraFollowAt != null &&
          now.difference(_lastCameraFollowAt!) <
              const Duration(milliseconds: 1200)) {
        return;
      }
      _lastCameraFollowAt = now;
    }
    try {
      final points = <LatLng>[
        _tricycleLivePos,
        widget.pickupPoint.latLng,
      ];
      final bounds = LatLngBounds.fromPoints(points);
      _mapController.fitCamera(
        CameraFit.bounds(
          bounds: bounds,
          padding: const EdgeInsets.fromLTRB(54, 150, 54, 110),
          maxZoom: 17.8,
        ),
      );
    } catch (_) {
      _mapController.move(_tricycleLivePos, 17.5);
    }
  }

  // Dynamic reroute listener when driver deviates due to traffic/road repairs
  void simulateDriverDetour() async {
    if (_ridePhase != _RidePhase.headingToDestination) return;
    final detourOrigin = LocationPoint(
      latitude: _tricycleLivePos.latitude + 0.00045,
      longitude: _tricycleLivePos.longitude - 0.00040,
      name: 'Driver Detour Point',
    );
    try {
      final detourResult = await LocationService.fetchRoadRoute(detourOrigin, widget.dropoffPoint);
      if (mounted && detourResult.polylinePoints.length >= 2) {
        setState(() {
          _destinationRoutePath = detourResult.polylinePoints;
          _currentDestinationIndex = 0;
          _tricycleLivePos = detourResult.polylinePoints.first;
          _remainingDestinationKm = detourResult.distanceKm;
        });
        _fitDestinationRouteBounds();
              }
    } catch (_) {}
  }

  void _dismissRiderAcceptedPrompt() {
    _riderAcceptedPromptTimer?.cancel();
    SoundAlertService.stop();
    if (mounted) {
      setState(() {
        _showRiderAcceptedPrompt = false;
      });
    }
  }

  @override
  void dispose() {
    _dispatchTimer?.cancel();
    _trackingTimer?.cancel();
    _riderAcceptedPromptTimer?.cancel();
    SoundAlertService.stop();
    _rideAcceptedSubscription?.cancel();
    _passengerChatSub?.cancel();
    _callSignalSub?.cancel();
    _stageUpdateSub?.cancel();
    _radarPulseController.dispose();
    _lowRatingFeedbackController.dispose();
    SupabaseService.leaveRideChannel();
    super.dispose();
  }

  Future<void> _confirmPassengerSos() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.sos_rounded, color: AppTheme.cancelRed, size: 28),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                'Emergency SOS Alert',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
              ),
            ),
          ],
        ),
        content: const Text(
          'Send an urgent distress alert with your live GPS location to Laoag City PNP & MINC Dispatch?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: AppTheme.cancelRed,
              foregroundColor: Colors.white,
              minimumSize: const Size(0, 44),
            ),
            child: const Text('SEND SOS'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final ok = await SupabaseService.broadcastSosAlert(
      driverName: '${widget.passengerName} (Passenger)',
      latitude: widget.pickupPoint.latitude,
      longitude: widget.pickupPoint.longitude,
      reason: 'PASSENGER_ACTIVE_RIDE_SOS',
    );
    if (!mounted) return;
    if (ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Emergency SOS sent to Laoag PNP & MINC Dispatch.'),
          backgroundColor: AppTheme.cancelRed,
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('No internet — tap Call 911 for direct emergency help.'),
          backgroundColor: AppTheme.cancelRed,
          action: SnackBarAction(
            label: 'CALL 911',
            textColor: Colors.white,
            onPressed: () => SupabaseService.launchCellularPhoneCall('911'),
          ),
        ),
      );
    }
  }

  void _recenterMap() {
    _isCameraAutoFollowEnabled = true;
    if (_ridePhase == _RidePhase.headingToDestination) {
      _fitDestinationRouteBounds();
    } else if (_ridePhase == _RidePhase.arrivedAtDestination) {
      _mapController.move(widget.dropoffPoint.latLng, 17.5);
    } else {
      _mapController.move(widget.pickupPoint.latLng, 17.5);
    }
  }

  String _formatRemainingDestinationDistance() {
    if (_remainingDestinationKm < 1.0) {
      final meters = max(20, (_remainingDestinationKm * 1000).round());
      return '$meters m';
    }
    return '${_remainingDestinationKm.toStringAsFixed(1)} km';
  }

  // Driver Information + PasadaNorte 4-Angle Tricycle Documentation
  void _openDriverInformationScreen() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _DriverInformationScreen(
          driverData: _matchedDriver,
          onOpenChat: _openDriverChatScreen,
          onOpenCall: _openDriverVoiceCallScreen,
        ),
      ),
    );
  }

  // In-App Chat with Driver
  void _openDriverChatScreen() {
    setState(() {
      _unreadChatCount = 0;
      _isChatScreenOpen = true;
    });
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _DriverChatScreen(
          driverData: _matchedDriver,
          passengerName: widget.passengerName,
          pickupName: widget.pickupPoint.name,
          rideId: _activeRideId,
          onOpenCall: _openDriverVoiceCallScreen,
        ),
      ),
    ).whenComplete(() {
      if (mounted) {
        setState(() {
          _isChatScreenOpen = false;
          _unreadChatCount = 0;
        });
      } else {
        _isChatScreenOpen = false;
      }
    });
  }

  // Voice Call Screen: Wi-Fi / Data WebRTC audio call first (zero call load),
  // with automatic fallback to cellular phone dialer (`tel:`) when offline.
  Future<void> _openDriverVoiceCallScreen() async {
    if (_isCallScreenOpen) return;
    final rawDriverPhone = (_matchedDriver['phone'] ?? '').trim();
    final driverPhone = rawDriverPhone.isNotEmpty
        ? rawDriverPhone
        : (SupabaseService.debugForceOnlineForCall != null ? '+639178402291' : '');
    final hasOnline = await SupabaseService.hasWifiOrDataForCall();
    if (!mounted) return;
    if (!hasOnline) {
      if (driverPhone.isEmpty) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(
              content: Text('No Wi-Fi/Data and driver phone number is unavailable.'),
              backgroundColor: AppTheme.cancelRed,
            ),
          );
        return;
      }
      await SupabaseService.launchCellularPhoneCall(driverPhone);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Text('No Wi-Fi/Data: Switching to mobile phone call...'),
            backgroundColor: AppTheme.primarySlate,
          ),
        );
      return;
    }
    if (!mounted) return;
    _isCallScreenOpen = true;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    Navigator.of(context, rootNavigator: true)
        .push(
          MaterialPageRoute(
            builder: (_) => DriverVoiceCallScreen(
              driverData: _matchedDriver,
              isIncoming: false,
              rideId: _activeRideId,
            ),
          ),
        )
        .whenComplete(() {
      _isCallScreenOpen = false;
    });
    unawaited(
      SupabaseService.sendTripCallSignal(
        callerRole: 'passenger',
        callerName: widget.passengerName,
        callerPhone: _passengerPhone.isNotEmpty ? _passengerPhone : '+63 917 849 2038',
        state: 'ringing',
        rideId: _activeRideId,
      ),
    );
  }

  // Cancel Ride:
  // - If still searching for a driver (_RidePhase.findingDriver), cancel immediately without asking the post-acceptance reason survey.
  // - Only ask "Why are you cancelling?" (_CancelRideReasonScreen) once a driver has already accepted the booking.
  void _openCancelRideScreen() {
    if (_ridePhase == _RidePhase.findingDriver ||
        _ridePhase == _RidePhase.noDriverFound) {
      _dispatchTimer?.cancel();
      _trackingTimer?.cancel();
      if (_ridePhase == _RidePhase.findingDriver) {
        SupabaseService.broadcastTripStageUpdate(
          stage: 'canceled_by_passenger',
          reason: 'Canceled search before driver acceptance',
          rideId: _activeRideId,
        );
      }
      if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
      return;
    }

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _CancelRideReasonScreen(
          onConfirmedCancel: (reason) {
            final nowMs = DateTime.now().millisecondsSinceEpoch;
            ActivityRepository.addTrip(
              ActivityTrip(
                id: 'TRIP-CANCEL-$nowMs',
                title: widget.dropoffPoint.name,
                dateTime: DateTime.now(),
                status: ActivityStatus.canceled,
                vehicleType: 'PasadaNorte Tricycle',
                vehicleSubtitle: 'Canceled ($reason)',
                pickupLocation: widget.pickupPoint.name,
                dropoffLocation: widget.dropoffPoint.name,
                tripFare: widget.fareBreakdown.subtotal,
                discount: widget.fareBreakdown.discountAmount,
                paymentMethod: 'Cash (Pay Driver Directly)',
                transactionId: 'TRX${nowMs.toString().substring(4)}',
                bookingId: 'BKG${nowMs.toString().substring(6)}',
                driverName: _matchedDriver['name'] ?? 'Assigned Driver',
                driverVehicle: _matchedDriver['vehicleHeadline'] ??
                    'PasadaNorte Tricycle',
              ),
            );
            SupabaseService.broadcastTripStageUpdate(
              stage: 'canceled_by_passenger',
              reason: reason,
              rideId: _activeRideId,
            );
          },
        ),
      ),
    );
  }

  void _handleBackPressed() {
    if (_ridePhase == _RidePhase.findingDriver ||
        _ridePhase == _RidePhase.noDriverFound) {
      _openCancelRideScreen();
      return;
    }
    if (_ridePhase == _RidePhase.driverHeadingToPickup) {
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: Colors.white,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: const Text(
            'Active Booking in Progress',
            style: TextStyle(
              color: AppTheme.primarySlate,
              fontSize: 17,
              fontWeight: FontWeight.w800,
            ),
          ),
          content: Text(
            '${_matchedDriver['name']} is already on the way to pick you up. To go back or book a different ride, please cancel this ride first.',
            style: TextStyle(color: Colors.grey.shade700, fontSize: 13.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Keep Waiting'),
            ),
            ElevatedButton(
              onPressed: () {
                Navigator.pop(ctx);
                _openCancelRideScreen();
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: AppTheme.cancelRed,
                foregroundColor: Colors.white,
                minimumSize: const Size(0, 44),
              ),
              child: const Text('Cancel Ride'),
            ),
          ],
        ),
      );
      return;
    }
    if (_ridePhase == _RidePhase.headingToDestination) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              'Trip in progress to ${widget.dropoffPoint.name}.',
            ),
            backgroundColor: AppTheme.primarySlate,
          ),
        );
      return;
    }
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  void _handleFinishTrip({required bool skipped}) {
    if (_selectedMoodIndex <= 1 && !skipped) {
      final bool hasReason = _selectedLowRatingReasons.isNotEmpty;
      final bool hasText = _lowRatingFeedbackController.text.trim().isNotEmpty;
      if (!hasReason && !hasText) {
        setState(() {
          _showLowRatingError = true;
        });
        return;
      }
    }

    if (_selectedMoodIndex <= 1 && !skipped) {
          }

    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (_) => const _RideFeedbackCompletedScreen(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDelivery = widget.fareBreakdown.tripType == TripType.pabiliPadala;

    // Polyline slices for Phase 1 (Approach) and Phase 2 (Heading to Destination)
    final traveledApproachPoints = _tricycleApproachPath.isNotEmpty
        ? _tricycleApproachPath.sublist(
            0,
            (_currentApproachIndex + 1).clamp(1, _tricycleApproachPath.length),
          )
        : <LatLng>[];

    final remainingApproachPoints = _tricycleApproachPath.isNotEmpty
        ? _tricycleApproachPath.sublist(
            _currentApproachIndex.clamp(0, _tricycleApproachPath.length - 1),
          )
        : <LatLng>[];

    final traveledDestinationPoints = _destinationRoutePath.isNotEmpty
        ? _destinationRoutePath.sublist(
            0,
            (_currentDestinationIndex + 1)
                .clamp(1, _destinationRoutePath.length),
          )
        : <LatLng>[];

    final remainingDestinationPoints = _destinationRoutePath.isNotEmpty
        ? _destinationRoutePath.sublist(
            _currentDestinationIndex.clamp(
              0,
              _destinationRoutePath.length - 1,
            ),
          )
        : <LatLng>[];

    // Dynamic bottom sheet height per phase
    final double bottomSheetHeight = switch (_ridePhase) {
      _RidePhase.findingDriver => 245.0,
      _RidePhase.noDriverFound => 275.0,
      _RidePhase.driverHeadingToPickup => _isSheetExpanded ? 495.0 : 265.0,
      _RidePhase.headingToDestination => _isSheetExpanded ? 480.0 : 275.0,
      _RidePhase.arrivedAtDestination => 520.0,
    };

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _handleBackPressed();
      },
      child: Scaffold(
      body: Stack(
        children: [
          // 1. FULL-BLEED INTERACTIVE MAP
          Positioned.fill(
            bottom: _ridePhase == _RidePhase.arrivedAtDestination
                ? 0
                : (bottomSheetHeight - 28),
            child: FlutterMap(
              mapController: _mapController,
              options: MapOptions(
                initialCenter: widget.pickupPoint.latLng,
                initialZoom: 17.5,
                onPositionChanged: (camera, hasGesture) {
                  // Stop auto-fitting camera as soon as passenger manually zooms/pans
                  // (no timer forces zoom back out; only recenter button re-enables).
                  if (hasGesture && _isCameraAutoFollowEnabled) {
                    _isCameraAutoFollowEnabled = false;
                  }
                },
              ),
              children: [
                TileLayer(
                  urlTemplate:
                      'https://mt1.google.com/vt/lyrs=m&x={x}&y={y}&z={z}',
                  userAgentPackageName: 'ph.laoag.pasadanorte',
                  tileProvider: ResilientCachedTileProvider.instance,
                  reset: ResilientCachedTileProvider.resetStream,
                  panBuffer: 0,
                  evictErrorTileStrategy: EvictErrorTileStrategy.notVisible,
                ),

                // Phase 1 Polylines: Driver heading to pickup
                if (_ridePhase == _RidePhase.driverHeadingToPickup)
                  PolylineLayer(
                    polylines: [
                      if (_destinationRoutePath.length > 1)
                        Polyline(
                          points: _destinationRoutePath,
                          strokeWidth: 3.5,
                          color:
                              const Color(0xFF94A3B8).withValues(alpha: 0.35),
                        ),
                      // Traveled approach trail behind driver in dimmed grey
                      if (traveledApproachPoints.length > 1)
                        Polyline(
                          points: traveledApproachPoints,
                          strokeWidth: 4.0,
                          color:
                              const Color(0xFFCBD5E1).withValues(alpha: 0.55),
                        ),
                      // Active remaining approach route ahead of driver in bright green
                      if (remainingApproachPoints.length > 1)
                        Polyline(
                          points: remainingApproachPoints,
                          strokeWidth: 5.5,
                          color: AppTheme.accentEmerald,
                        ),
                    ],
                  ),

                // Phase 2 & 3 Polylines: Passenger in transit heading to destination
                if (_ridePhase == _RidePhase.headingToDestination ||
                    _ridePhase == _RidePhase.arrivedAtDestination)
                  PolylineLayer(
                    polylines: [
                      // Traveled trail behind tricycle (dimmed grey / soft slate)
                      if (traveledDestinationPoints.length > 1)
                        Polyline(
                          points: traveledDestinationPoints,
                          strokeWidth: 4.0,
                          color:
                              const Color(0xFFCBD5E1).withValues(alpha: 0.55),
                        ),
                      // Active remaining road route from vehicle to destination (vibrant green #00B14F)
                      if (remainingDestinationPoints.length > 1)
                        Polyline(
                          points: remainingDestinationPoints,
                          strokeWidth: 6.0,
                          color: AppTheme.accentEmerald,
                        ),
                    ],
                  ),

                MarkerLayer(
                  markers: [
                    // Animated Concentric Green Radar Rings Around Passenger Avatar
                    if (_ridePhase == _RidePhase.findingDriver)
                      Marker(
                        point: widget.pickupPoint.latLng,
                        width: 260,
                        height: 260,
                        child: AnimatedBuilder(
                          animation: _radarPulseController,
                          builder: (context, child) {
                            final scale =
                                0.88 + (_radarPulseController.value * 0.14);
                            return Transform.scale(
                              scale: scale,
                              child: Container(
                                width: 250,
                                height: 250,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: AppTheme.accentEmerald
                                      .withValues(alpha: 0.14),
                                ),
                                child: Center(
                                  child: Container(
                                    width: 175,
                                    height: 175,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: AppTheme.accentEmerald
                                          .withValues(alpha: 0.22),
                                    ),
                                    child: Center(
                                      child: Container(
                                        width: 108,
                                        height: 108,
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          color: AppTheme.accentEmerald
                                              .withValues(alpha: 0.42),
                                        ),
                                        child: Center(
                                          child: _buildPassengerPinAvatar(
                                            size: 62,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),

                    // Pickup Point Pin (Green Teardrop Pin)
                    if (_ridePhase != _RidePhase.findingDriver)
                      Marker(
                        point: widget.pickupPoint.latLng,
                        width: _ridePhase == _RidePhase.driverHeadingToPickup
                            ? 74
                            : 52,
                        height: _ridePhase == _RidePhase.driverHeadingToPickup
                            ? 82
                            : 60,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width:
                                  _ridePhase == _RidePhase.driverHeadingToPickup
                                      ? 62
                                      : 42,
                              height:
                                  _ridePhase == _RidePhase.driverHeadingToPickup
                                      ? 62
                                      : 42,
                              padding: const EdgeInsets.all(4),
                              decoration: const BoxDecoration(
                                color: AppTheme.accentEmerald,
                                shape: BoxShape.circle,
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black26,
                                    blurRadius: 8,
                                    offset: Offset(0, 3),
                                  ),
                                ],
                              ),
                              child: _buildPassengerPinAvatar(
                                size: _ridePhase ==
                                        _RidePhase.driverHeadingToPickup
                                    ? 50
                                    : 32,
                              ),
                            ),
                            const CustomPaint(
                              size: Size(14, 8),
                              painter: _PinTrianglePainter(
                                color: AppTheme.accentEmerald,
                              ),
                            ),
                          ],
                        ),
                      ),

                    // Destination Pin (Red Teardrop Pin with Live Distance Pill)
                    if (_ridePhase == _RidePhase.headingToDestination ||
                        _ridePhase == _RidePhase.arrivedAtDestination)
                      Marker(
                        point: widget.dropoffPoint.latLng,
                        width: 120,
                        height: 108,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_ridePhase == _RidePhase.headingToDestination)
                              Container(
                                margin: const EdgeInsets.only(bottom: 4),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 9,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: AppTheme.primarySlate,
                                  borderRadius: BorderRadius.circular(12),
                                  boxShadow: const [
                                    BoxShadow(
                                      color: Colors.black26,
                                      blurRadius: 6,
                                    ),
                                  ],
                                ),
                                child: Text(
                                  _formatRemainingDestinationDistance(),
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ),
                            Container(
                              width: 58,
                              height: 58,
                              padding: const EdgeInsets.all(5),
                              decoration: const BoxDecoration(
                                color: AppTheme.cancelRed,
                                shape: BoxShape.circle,
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black26,
                                    blurRadius: 8,
                                    offset: Offset(0, 3),
                                  ),
                                ],
                              ),
                              child: Container(
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: Colors.white,
                                    width: 2,
                                  ),
                                ),
                                child: const Icon(
                                  Icons.storefront_rounded,
                                  color: AppTheme.cancelRed,
                                  size: 24,
                                ),
                              ),
                            ),
                            const CustomPaint(
                              size: Size(16, 10),
                              painter: _PinTrianglePainter(
                                color: AppTheme.cancelRed,
                              ),
                            ),
                          ],
                        ),
                      ),

                    // Live Moving Top-Down Vehicle / Tricycle Marker Oriented Along the Street
                    if (_ridePhase != _RidePhase.findingDriver)
                      Marker(
                        point: _tricycleLivePos,
                        width: 130,
                        height: 98,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_ridePhase ==
                                    _RidePhase.driverHeadingToPickup ||
                                _ridePhase == _RidePhase.headingToDestination)
                              Container(
                                margin: const EdgeInsets.only(bottom: 3),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2.5,
                                ),
                                decoration: BoxDecoration(
                                  color: _ridePhase ==
                                          _RidePhase.headingToDestination
                                      ? AppTheme.accentEmerald
                                      : AppTheme.primarySlate,
                                  borderRadius: BorderRadius.circular(10),
                                  boxShadow: const [
                                    BoxShadow(
                                      color: Colors.black26,
                                      blurRadius: 5,
                                    ),
                                  ],
                                ),
                                child: Text(
                                  _ridePhase == _RidePhase.headingToDestination
                                      ? '${_formatRemainingDestinationDistance()} • ${_etaToDestinationMinutes}m'
                                      : '${_distanceToPassengerMeters.toStringAsFixed(0)}m',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ),
                            _buildDriverPhotoMarkerWithHeading(),
                          ],
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),

          // 2. FLOATING TOP PICKUP (POINT A) & DESTINATION (POINT B) CARD WITH LIVE DISTANCE
          if (_ridePhase != _RidePhase.arrivedAtDestination)
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 12, 18, 0),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(18),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.08),
                        blurRadius: 18,
                        offset: const Offset(0, 4),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          const Icon(
                            Icons.location_on_rounded,
                            color: AppTheme.accentEmerald,
                            size: 21,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              widget.pickupPoint.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w700,
                                color: AppTheme.primarySlate,
                              ),
                            ),
                          ),
                          if (_ridePhase == _RidePhase.headingToDestination)
                            Container(
                              margin: const EdgeInsets.only(left: 8),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: AppTheme.accentEmeraldLight,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: const Text(
                                'Picked Up',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w800,
                                  color: AppTheme.accentEmerald,
                                ),
                              ),
                            ),
                        ],
                      ),
                      Padding(
                        padding:
                            const EdgeInsets.only(left: 28, top: 8, bottom: 8),
                        child: Divider(
                          height: 1,
                          color: Colors.grey.shade200,
                        ),
                      ),
                      Row(
                        children: [
                          const Icon(
                            Icons.location_on_rounded,
                            color: AppTheme.cancelRed,
                            size: 21,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              widget.dropoffPoint.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w700,
                                color: AppTheme.primarySlate,
                              ),
                            ),
                          ),
                          if (_ridePhase == _RidePhase.headingToDestination)
                            Container(
                              margin: const EdgeInsets.only(left: 8),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color:
                                    AppTheme.cancelRed.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                '${_formatRemainingDestinationDistance()} • ${_etaToDestinationMinutes}m',
                                style: const TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w800,
                                  color: AppTheme.cancelRed,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),

          // 3. FLOATING CIRCULAR BACK (<) AND GPS TARGET BUTTONS ABOVE BOTTOM SHEET
          if (!_isSheetExpanded &&
              _ridePhase != _RidePhase.arrivedAtDestination) ...[
            Positioned(
              left: 18,
              bottom: bottomSheetHeight + 14,
              child: _buildFloatingMapCircleButton(
                icon: Icons.chevron_left_rounded,
                size: 26,
                tooltip: 'Go back',
                onTap: _handleBackPressed,
              ),
            ),
            Positioned(
              right: 18,
              bottom: bottomSheetHeight + 70,
              child: Tooltip(
                message: 'Emergency SOS',
                child: Semantics(
                  button: true,
                  label: 'Emergency SOS',
                  child: Material(
                    color: const Color(0xFFB91C1C),
                    shape: const CircleBorder(),
                    elevation: 4,
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: _confirmPassengerSos,
                      child: const SizedBox(
                        width: 48,
                        height: 48,
                        child: Icon(
                          Icons.sos_rounded,
                          color: Colors.white,
                          size: 24,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              right: 18,
              bottom: bottomSheetHeight + 14,
              child: _buildFloatingMapCircleButton(
                icon: Icons.my_location_rounded,
                size: 22,
                tooltip: 'Recenter map on driver and route',
                onTap: _recenterMap,
              ),
            ),
          ],

          // 4. DARKENED MAP SCRIM WHEN ARRIVED AT DESTINATION
          if (_ridePhase == _RidePhase.arrivedAtDestination)
            Positioned.fill(
              child: Container(
                color: Colors.black.withValues(alpha: 0.52),
              ),
            ),

          // 5. BOTTOM SHEET FOR ALL 4 RIDE PHASES
          Align(
            alignment: Alignment.bottomCenter,
            child: _ridePhase == _RidePhase.arrivedAtDestination
                ? _buildYouHaveArrivedSheet()
                : AnimatedContainer(
                    duration: const Duration(milliseconds: 280),
                    curve: Curves.easeOutCubic,
                    width: double.infinity,
                    decoration: const BoxDecoration(
                      color: Colors.white,
                      borderRadius:
                          BorderRadius.vertical(top: Radius.circular(28)),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black12,
                          blurRadius: 24,
                          offset: Offset(0, -4),
                        ),
                      ],
                    ),
                    child: SafeArea(
                      top: false,
                      child: switch (_ridePhase) {
                        _RidePhase.findingDriver =>
                          _buildFindingNearbyDriverSheet(),
                        _RidePhase.noDriverFound =>
                          _buildNoDriverFoundSheet(),
                        _RidePhase.driverHeadingToPickup =>
                          _buildDriverHeadingSheet(isDelivery: isDelivery),
                        _RidePhase.headingToDestination =>
                          _buildHeadingToDestinationSheet(
                            isDelivery: isDelivery,
                          ),
                        _RidePhase.arrivedAtDestination =>
                          const SizedBox.shrink(),
                      },
                    ),
                  ),
          ),

          // 6. TOPMOST MODAL OVERLAY: "A RIDER HAS ACCEPTED YOUR RIDE!"
          _buildRiderAcceptedCenterPrompt(),
        ],
      ),
    ),
    );
  }

  // Centered modal popup when driver accepts the ride offer
  Widget _buildRiderAcceptedCenterPrompt() {
    if (!_showRiderAcceptedPrompt ||
        _ridePhase != _RidePhase.driverHeadingToPickup) {
      return const SizedBox.shrink();
    }

    return Positioned.fill(
      child: Semantics(
        container: true,
        liveRegion: true,
        label:
            'A driver has accepted your ride. ${_matchedDriver['name']} is on their way to pick you up.',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _dismissRiderAcceptedPrompt,
          child: Container(
            color: Colors.black.withValues(alpha: 0.55),
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
            child: GestureDetector(
              onTap: () {}, // Prevent tap from bubbling to backdrop
              child: Material(
                elevation: 24,
                borderRadius: BorderRadius.circular(26),
                color: Colors.white,
                child: Container(
                  width: double.infinity,
                  constraints: BoxConstraints(
                    maxWidth: 380,
                    maxHeight: MediaQuery.of(context).size.height * 0.80,
                  ),
                  padding: const EdgeInsets.fromLTRB(22, 20, 22, 22),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(26),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.20),
                        blurRadius: 28,
                        offset: const Offset(0, 10),
                      ),
                    ],
                  ),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Header with Close ('X') button at top right
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const SizedBox(width: 36),
                            Container(
                              width: 60,
                              height: 60,
                              decoration: BoxDecoration(
                                color: AppTheme.accentEmeraldLight,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: AppTheme.accentEmerald,
                                  width: 2.5,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: AppTheme.accentEmerald
                                        .withValues(alpha: 0.25),
                                    blurRadius: 14,
                                    spreadRadius: 2,
                                  ),
                                ],
                              ),
                              child: const Center(
                                child: Icon(
                                  Icons.check_circle_rounded,
                                  color: AppTheme.accentEmerald,
                                  size: 36,
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: 'Close',
                              icon: const Icon(
                                Icons.close_rounded,
                                color: Color(0xFF64748B),
                                size: 24,
                              ),
                              onPressed: _dismissRiderAcceptedPrompt,
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        const Text(
                          'A driver has accepted your ride!',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: AppTheme.primarySlate,
                            fontSize: 20,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.3,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '${_matchedDriver['name']} is on their way to pick you up.',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Colors.grey.shade600,
                            fontSize: 13.5,
                            height: 1.35,
                          ),
                        ),

                        const SizedBox(height: 20),
                        // Action Button: Dismiss immediately or Track
                        SizedBox(
                          width: double.infinity,
                          height: 48,
                          child: ElevatedButton(
                            onPressed: _dismissRiderAcceptedPrompt,
                            style: ElevatedButton.styleFrom(
                              backgroundColor: AppTheme.accentEmerald,
                              foregroundColor: Colors.white,
                              elevation: 0,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14),
                              ),
                            ),
                            child: const Text(
                              'Track Driver',
                              style: TextStyle(
                                fontSize: 15.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // Driver Photo Marker with Directional Heading:
  // Driver profile photo surrounded by circular gold/green border with a subtle directional arrow
  // pointing in the tricycle's bearing direction.
  Widget _buildDriverPhotoMarkerWithHeading() {
    return SizedBox(
      width: 64,
      height: 64,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // Directional arrow rotating with bearing direction
          Transform.rotate(
            angle: _tricycleBearingRadians,
            child: Stack(
              alignment: Alignment.center,
              children: [
                // Directional pointer arrow extending forward from the top edge
                const Positioned(
                  top: 0,
                  child: CustomPaint(
                    size: Size(14, 10),
                    painter: _DirectionalHeadingArrowPainter(
                      color: Color(0xFFF59E0B),
                    ),
                  ),
                ),
                // Subtle glowing directional aura
                Container(
                  width: 52,
                  height: 52,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: const Color(0xFFF59E0B).withValues(alpha: 0.35),
                        blurRadius: 10,
                        spreadRadius: 1,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          // Circular Driver Profile Photo surrounded by Gold & Green border
          Container(
            width: 50,
            height: 50,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.white,
              border: Border.all(
                color: const Color(0xFFF59E0B), // TODA Gold outer ring
                width: 2.8,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Colors.black26,
                  blurRadius: 8,
                  offset: Offset(0, 3),
                ),
              ],
            ),
            padding: const EdgeInsets.all(2),
            child: Container(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: AppTheme.accentEmerald, // Emerald green inner ring
                  width: 1.8,
                ),
              ),
              child: ClipOval(
                child: _buildDriverAvatar(size: 40),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // "Finding you a nearby driver..." Bottom Sheet
  Widget _buildFindingNearbyDriverSheet() {
    final remaining = max(0, widget.searchTimeoutSeconds - _waitSecondsElapsed);
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.grey.shade300,
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          const SizedBox(height: 18),
          const Text(
            'Finding you a nearby driver...',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w800,
              color: AppTheme.primarySlate,
              letterSpacing: -0.3,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'Checking nearby drivers (${remaining}s)... The driver will pick you up once confirmed.',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13.5,
              color: Colors.grey.shade600,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 18),
          Divider(height: 1, color: Colors.grey.shade200),
          const SizedBox(height: 16),
          // Red Outlined Pill Button: "Cancel Ride"
          SizedBox(
            width: double.infinity,
            height: 52,
            child: OutlinedButton(
              onPressed: _openCancelRideScreen,
              style: OutlinedButton.styleFrom(
                foregroundColor: AppTheme.cancelRed,
                side: const BorderSide(color: AppTheme.cancelRed, width: 1.6),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(30),
                ),
              ),
              child: const Text(
                'Cancel Ride',
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.cancelRed,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // "No drivers available right now" Bottom Sheet (shown when search times out)
  Widget _buildNoDriverFoundSheet() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.grey.shade300,
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: const BoxDecoration(
              color: Color(0xFFFEF2F2),
              shape: BoxShape.circle,
            ),
            child: const Icon(
              Icons.directions_bike_outlined,
              color: AppTheme.cancelRed,
              size: 28,
            ),
          ),
          const SizedBox(height: 12),
          const Text(
            'No drivers available right now',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 19,
              fontWeight: FontWeight.w800,
              color: AppTheme.primarySlate,
              letterSpacing: -0.3,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Nearby drivers are currently busy or did not accept your request. Please try again.',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13.5,
              color: Colors.grey.shade600,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 50,
                  child: OutlinedButton(
                    onPressed: _openCancelRideScreen,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppTheme.primarySlate,
                      side: BorderSide(color: Colors.grey.shade300, width: 1.5),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(30),
                      ),
                    ),
                    child: const Text(
                      'Go Back',
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 2,
                child: SizedBox(
                  height: 50,
                  child: ElevatedButton(
                    onPressed: _retryDriverSearch,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppTheme.accentEmerald,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(30),
                      ),
                    ),
                    child: const Text(
                      'Try Again',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // Collapsed & Expanded Bottom Sheet: "Driver is heading to your location..."
  Widget _buildDriverHeadingSheet({required bool isDelivery}) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onVerticalDragEnd: (details) {
        if ((details.primaryVelocity ?? 0) < -150) {
          setState(() => _isSheetExpanded = true);
        } else if ((details.primaryVelocity ?? 0) > 150) {
          setState(() => _isSheetExpanded = false);
        }
      },
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(22, 10, 22, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            InkWell(
              onTap: () => setState(() => _isSheetExpanded = !_isSheetExpanded),
              borderRadius: BorderRadius.circular(12),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 24, vertical: 4),
                child: Column(
                  children: [
                    Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: Colors.grey.shade300,
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _isSheetExpanded
                          ? 'Tap or swipe down to collapse'
                          : 'Tap or swipe up for trip & vehicle details',
                      style: TextStyle(
                        fontSize: 10.5,
                        color: Colors.grey.shade400,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              _isDriverArrivedAtPickup
                  ? 'Driver has arrived at pickup!'
                  : 'Driver is heading to your location...',
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 19.5,
                fontWeight: FontWeight.w800,
                color: AppTheme.primarySlate,
                letterSpacing: -0.3,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              _isDriverArrivedAtPickup
                  ? 'Waiting for you to board • Driver will start the trip'
                  : 'Driver will arrive in $_etaToPassengerMinutes min... (${_distanceToPassengerMeters.toStringAsFixed(0)}m away)',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                color: Colors.grey.shade600,
                fontWeight: FontWeight.w500,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              _matchedDriver['vehicleHeadline']!,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.w700,
                color: AppTheme.primarySlate,
              ),
            ),
            if (widget.autoAcceptForTesting) ...[
              const SizedBox(height: 10),
              // Quick action chip for automated test fast-forward
              Align(
                alignment: Alignment.center,
                child: InkWell(
                  onTap: _beginHeadingToDestinationPhase,
                  borderRadius: BorderRadius.circular(20),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                    decoration: BoxDecoration(
                      color: AppTheme.accentEmeraldLight,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.directions_run_rounded,
                          size: 14,
                          color: AppTheme.accentEmerald,
                        ),
                        SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            'Board Tricycle Now ➔ Start Trip',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: AppTheme.accentEmerald,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 12),
            Divider(height: 1, color: Colors.grey.shade200),
            const SizedBox(height: 14),
            _buildDriverProfileRow(),
            if (_isSheetExpanded) ...[
              _buildExpandedTripAndFareSection(
                isDelivery: isDelivery,
                showCancelButton: true,
              ),
            ],
          ],
        ),
      ),
    );
  }

  // "Heading to destination..." (Passenger is on board traveling to designated location)
  Widget _buildHeadingToDestinationSheet({required bool isDelivery}) {
    final double progress = _destinationRoutePath.length > 1
        ? (_currentDestinationIndex / (_destinationRoutePath.length - 1))
            .clamp(0.05, 1.0)
        : 0.5;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onVerticalDragEnd: (details) {
        if ((details.primaryVelocity ?? 0) < -150) {
          setState(() => _isSheetExpanded = true);
        } else if ((details.primaryVelocity ?? 0) > 150) {
          setState(() => _isSheetExpanded = false);
        }
      },
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(22, 10, 22, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            InkWell(
              onTap: () => setState(() => _isSheetExpanded = !_isSheetExpanded),
              borderRadius: BorderRadius.circular(12),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 24, vertical: 4),
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),

            // Title: "Heading to destination..."
            const Text(
              'Heading to destination...',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 20.5,
                fontWeight: FontWeight.w800,
                color: AppTheme.primarySlate,
                letterSpacing: -0.3,
              ),
            ),
            const SizedBox(height: 6),

            // Subtitle + Live Remaining Distance
            Text(
              'Will arrive at the destination in $_etaToDestinationMinutes mins... (${_formatRemainingDestinationDistance()} left)',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13.5,
                color: Colors.grey.shade600,
                fontWeight: FontWeight.w500,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              _matchedDriver['vehicleHeadline']!,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.w700,
                color: AppTheme.primarySlate,
              ),
            ),

            const SizedBox(height: 12),

            // Live Distance Progress Bar so passenger sees how far or near they are while on travel
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: AppTheme.accentEmeraldLight,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Column(
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            const Icon(
                              Icons.assistant_navigation,
                              size: 16,
                              color: AppTheme.accentEmerald,
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                'Distance left: ${_formatRemainingDestinationDistance()}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w800,
                                  color: AppTheme.primarySlate,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (widget.autoAcceptForTesting) ...[
                        const SizedBox(width: 8),
                        InkWell(
                          onTap: _triggerArrivedAtDestinationPhase,
                          child: const Text(
                            'Arrive Now ➔',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                              color: AppTheme.accentEmerald,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 7),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: LinearProgressIndicator(
                      value: progress,
                      minHeight: 6,
                      backgroundColor: Colors.white,
                      valueColor: const AlwaysStoppedAnimation<Color>(
                        AppTheme.accentEmerald,
                      ),
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 14),
            Divider(height: 1, color: Colors.grey.shade200),
            const SizedBox(height: 14),

            _buildDriverProfileRow(showCallAndChat: false),

            if (_isSheetExpanded) ...[
              _buildExpandedTripAndFareSection(
                isDelivery: isDelivery,
                showCancelButton: false,
              ),
            ],
          ],
        ),
      ),
    );
  }

  // "You have arrived!" Modal Sheet with Floating Red Location Badge,
  // 3 Trip Metrics (Duration, Distance, Avg. Speed), 5 Mood Emojis, and "Finish" Button
  Widget _buildYouHaveArrivedSheet() {
    final parts = widget.dropoffPoint.name.split(', ');
    final destinationTitle = parts.first;
    final destinationSubtitle = parts.length > 1
        ? parts.sublist(1).join(', ')
        : '${widget.dropoffPoint.name}, Laoag City, Ilocos Norte';

    return Stack(
      clipBehavior: Clip.none,
      alignment: Alignment.topCenter,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(22, 52, 22, 24),
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
            boxShadow: [
              BoxShadow(
                color: Colors.black26,
                blurRadius: 28,
                offset: Offset(0, -6),
              ),
            ],
          ),
          child: SafeArea(
            top: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * 0.85,
              ),
              child: SingleChildScrollView(
                physics: const BouncingScrollPhysics(),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text(
                      'You have arrived!',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 23,
                        fontWeight: FontWeight.w800,
                        color: AppTheme.primarySlate,
                        letterSpacing: -0.3,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Divider(height: 1, color: Colors.grey.shade200),
                    const SizedBox(height: 16),
                    Text(
                      destinationTitle,
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 18.5,
                        fontWeight: FontWeight.w800,
                        color: AppTheme.primarySlate,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      destinationSubtitle,
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: Colors.grey.shade600,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: 18),

                    // 3-Column Metrics Card: Duration | Distance | Avg. Speed
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                          vertical: 18, horizontal: 12),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: const Color(0xFFEEEEEE)),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceAround,
                        children: [
                          _buildArrivalMetricColumn(
                            icon: Icons.access_time_rounded,
                            value: '$_totalTripDurationMinutes mins',
                            label: 'Duration',
                          ),
                          _buildArrivalMetricColumn(
                            icon: Icons.location_on_outlined,
                            value:
                                '${_totalTripDistanceKm.toStringAsFixed(1)} km',
                            label: 'Distance',
                          ),
                          _buildArrivalMetricColumn(
                            icon: Icons.speed_rounded,
                            value: '22 km/h',
                            label: 'Avg. Speed',
                          ),
                        ],
                      ),
                    ),

                    const SizedBox(height: 14),

                    // "How was your mood during this trip?" Card with 5 Mood Faces
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                          vertical: 18, horizontal: 16),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: const Color(0xFFEEEEEE)),
                      ),
                      child: Column(
                        children: [
                          const Text(
                            'How was your mood during this trip?',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w800,
                              color: AppTheme.primarySlate,
                            ),
                          ),
                          const SizedBox(height: 16),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                              children: List.generate(5, (index) {
                              final bool isSelected =
                                  _selectedMoodIndex == index;
                              const moodLabels = [
                                'Very Dissatisfied',
                                'Dissatisfied',
                                'Neutral',
                                'Satisfied',
                                'Very Satisfied',
                              ];
                              const moodShortTitles = [
                                'Very Bad',
                                'Bad',
                                'Neutral',
                                'Good',
                                'Great',
                              ];
                              return Semantics(
                                button: true,
                                selected: isSelected,
                                label: '${moodLabels[index]} mood rating',
                                child: Tooltip(
                                  message: moodLabels[index],
                                  child: InkWell(
                                    key: ValueKey('mood_face_$index'),
                                    borderRadius: BorderRadius.circular(24),
                                    onTap: () {
                                      setState(() {
                                        _selectedMoodIndex = index;
                                        if (index > 1) {
                                          _showLowRatingError = false;
                                        }
                                      });
                                    },
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          AnimatedContainer(
                                            duration: const Duration(milliseconds: 180),
                                            width: 48,
                                            height: 48,
                                            decoration: BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: isSelected
                                                  ? (index <= 1
                                                      ? AppTheme.cancelRed
                                                      : AppTheme.accentEmerald)
                                                  : const Color(0xFFE0E0E0),
                                            ),
                                            child: CustomPaint(
                                              painter: _MoodFacePainter(
                                                moodIndex: index,
                                                faceColor: Colors.white,
                                              ),
                                            ),
                                          ),
                                          const SizedBox(height: 4),
                                          Text(
                                            moodShortTitles[index],
                                            style: TextStyle(
                                              fontSize: 9.5,
                                              fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
                                              color: isSelected
                                                  ? AppTheme.primarySlate
                                                  : Colors.grey.shade600,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            }),
                          ),
                        ),

                          if (_selectedMoodIndex <= 1) ...[
                            const SizedBox(height: 18),
                            Divider(height: 1, color: Colors.grey.shade200),
                            const SizedBox(height: 14),
                            Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(5),
                                  decoration: BoxDecoration(
                                    color: AppTheme.cancelRed
                                        .withValues(alpha: 0.12),
                                    shape: BoxShape.circle,
                                  ),
                                  child: const Icon(
                                    Icons.feedback_outlined,
                                    size: 16,
                                    color: AppTheme.cancelRed,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'Why was your rating ${_selectedMoodIndex + 1} of 5?',
                                        style: const TextStyle(
                                          fontSize: 14,
                                          fontWeight: FontWeight.w800,
                                          color: AppTheme.primarySlate,
                                        ),
                                      ),
                                      Text(
                                        'Feedback is required for 1-2 star ratings (or tap Skip)',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: Colors.grey.shade600,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                'Overcharging (Ord. 2023-005)',
                                'Reckless Driving',
                                'Rude / Discourteous',
                                'Tricycle Condition / Noise',
                                'Refused 20% Discount',
                                'Wrong Route / Detour',
                                'Other Reason',
                              ].map((reason) {
                                final bool isChosen =
                                    _selectedLowRatingReasons.contains(reason);
                                return InkWell(
                                  onTap: () {
                                    setState(() {
                                      if (isChosen) {
                                        _selectedLowRatingReasons.remove(reason);
                                      } else {
                                        _selectedLowRatingReasons.add(reason);
                                      }
                                      _showLowRatingError = false;
                                    });
                                  },
                                  borderRadius: BorderRadius.circular(16),
                                  child: AnimatedContainer(
                                    duration:
                                        const Duration(milliseconds: 150),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 6,
                                    ),
                                    decoration: BoxDecoration(
                                      color: isChosen
                                          ? AppTheme.cancelRed
                                          : const Color(0xFFF1F5F9),
                                      borderRadius: BorderRadius.circular(16),
                                      border: Border.all(
                                        color: isChosen
                                            ? AppTheme.cancelRed
                                            : const Color(0xFFE2E8F0),
                                      ),
                                    ),
                                    child: Text(
                                      reason,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w700,
                                        color: isChosen
                                            ? Colors.white
                                            : AppTheme.primarySlate,
                                      ),
                                    ),
                                  ),
                                );
                              }).toList(),
                            ),
                            const SizedBox(height: 10),
                            TextField(
                              controller: _lowRatingFeedbackController,
                              maxLines: 2,
                              onChanged: (_) {
                                if (_showLowRatingError) {
                                  setState(
                                      () => _showLowRatingError = false);
                                }
                              },
                              style: const TextStyle(
                                fontSize: 12.5,
                                color: AppTheme.primarySlate,
                              ),
                              decoration: InputDecoration(
                                hintText:
                                    'Please share details (optional if reason selected)...',
                                hintStyle: TextStyle(
                                  fontSize: 11.5,
                                  color: Colors.grey.shade500,
                                ),
                                filled: true,
                                fillColor: const Color(0xFFF8FAFC),
                                contentPadding: const EdgeInsets.all(10),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  borderSide: BorderSide(
                                    color: _showLowRatingError
                                        ? AppTheme.cancelRed
                                        : const Color(0xFFE2E8F0),
                                  ),
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  borderSide: BorderSide(
                                    color: _showLowRatingError
                                        ? AppTheme.cancelRed
                                        : const Color(0xFFE2E8F0),
                                  ),
                                ),
                                focusedBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  borderSide: const BorderSide(
                                    color: AppTheme.cancelRed,
                                    width: 1.5,
                                  ),
                                ),
                              ),
                            ),
                            if (_showLowRatingError) ...[
                              const SizedBox(height: 8),
                              const Row(
                                children: [
                                  Icon(
                                    Icons.error_outline_rounded,
                                    color: AppTheme.cancelRed,
                                    size: 14,
                                  ),
                                  SizedBox(width: 4),
                                  Expanded(
                                    child: Text(
                                      'Feedback is required for 1-2 star ratings. Please select a reason, type details, or tap Skip.',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: AppTheme.cancelRed,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ],
                      ),
                    ),

                    const SizedBox(height: 20),

                    // Action Buttons: Skip & Submit Feedback (for 1-2 rating) or Finish (for 3-5 rating)
                    if (_selectedMoodIndex <= 1)
                      Row(
                        children: [
                          Expanded(
                            flex: 1,
                            child: SizedBox(
                              height: 52,
                              child: OutlinedButton(
                                onPressed: () =>
                                    _handleFinishTrip(skipped: true),
                                style: OutlinedButton.styleFrom(
                                  side: BorderSide(
                                    color: Colors.grey.shade300,
                                    width: 1.5,
                                  ),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(30),
                                  ),
                                ),
                                child: const Text(
                                  'Skip',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w800,
                                    color: AppTheme.primarySlate,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            flex: 2,
                            child: SizedBox(
                              height: 52,
                              child: ElevatedButton(
                                onPressed: () =>
                                    _handleFinishTrip(skipped: false),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: AppTheme.cancelRed,
                                  foregroundColor: Colors.white,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(30),
                                  ),
                                  elevation: 0,
                                ),
                                child: const Text(
                                  'Submit Feedback',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      )
                    else
                      SizedBox(
                        width: double.infinity,
                        height: 54,
                        child: ElevatedButton(
                          onPressed: () => _handleFinishTrip(skipped: false),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: AppTheme.accentEmerald,
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(30),
                            ),
                            elevation: 0,
                          ),
                          child: const Text(
                            'Finish',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),

        // Floating Red Circular Location Pin Straddling Top Edge
        Positioned(
          top: -38,
          child: Container(
            width: 76,
            height: 76,
            decoration: const BoxDecoration(
              shape: BoxShape.circle,
              color: AppTheme.cancelRed,
              boxShadow: [
                BoxShadow(
                  color: Colors.black26,
                  blurRadius: 12,
                  offset: Offset(0, 4),
                ),
              ],
            ),
            child: const Center(
              child: Icon(
                Icons.location_on_rounded,
                color: Colors.white,
                size: 38,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildArrivalMetricColumn({
    required IconData icon,
    required String value,
    required String label,
  }) {
    return Column(
      children: [
        Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: const Color(0xFFEEEEEE), width: 1.5),
          ),
          child: Icon(icon, color: AppTheme.primarySlate, size: 22),
        ),
        const SizedBox(height: 10),
        Text(
          value,
          style: const TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w800,
            color: AppTheme.primarySlate,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          label,
          style: TextStyle(
            fontSize: 12,
            color: Colors.grey.shade500,
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }

  Widget _buildDriverProfileRow({bool? showCallAndChat}) {
    final bool displayActions =
        showCallAndChat ?? (_ridePhase == _RidePhase.driverHeadingToPickup);

    return Row(
      children: [
        GestureDetector(
          onTap: _openDriverInformationScreen,
          child: _buildDriverAvatar(size: 56),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: GestureDetector(
            onTap: _openDriverInformationScreen,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _matchedDriver['name']!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w800,
                    color: AppTheme.primarySlate,
                  ),
                ),
                const SizedBox(height: 5),
                Row(
                  children: [
                    const Icon(
                      Icons.star_rounded,
                      size: 16,
                      color: Color(0xFFF59E0B),
                    ),
                    const SizedBox(width: 3),
                    Text(
                      _matchedDriver['rating']!,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: Colors.grey.shade700,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Icon(
                      Icons.phone_outlined,
                      size: 14,
                      color: Colors.grey.shade600,
                    ),
                    const SizedBox(width: 3),
                    Expanded(
                      child: Text(
                        _matchedDriver['phone']!,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          color: Colors.grey.shade700,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (displayActions) ...[
          const SizedBox(width: 8),
          _buildGreenOutlinedIconButton(
            icon: Icons.chat_bubble_outline_rounded,
            tooltip: 'Chat with Driver',
            onTap: _openDriverChatScreen,
            badgeCount: _unreadChatCount,
          ),
          const SizedBox(width: 10),
          _buildGreenOutlinedIconButton(
            icon: Icons.phone_outlined,
            tooltip: 'Call Driver',
            onTap: _openDriverVoiceCallScreen,
          ),
        ],
      ],
    );
  }

  Widget _buildExpandedTripAndFareSection({
    required bool isDelivery,
    required bool showCancelButton,
  }) {
    final fb = widget.fareBreakdown;
    final double grossFare = fb.baseFare + fb.distanceFare;

    return Column(
      children: [
        const SizedBox(height: 16),
        Divider(height: 1, color: Colors.grey.shade200),
        const SizedBox(height: 14),
        InkWell(
          onTap: _openDriverInformationScreen,
          borderRadius: BorderRadius.circular(16),
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: AppTheme.accentEmeraldLight,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: AppTheme.accentEmerald.withValues(alpha: 0.35),
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 72,
                  height: 52,
                  decoration: BoxDecoration(
                    color: AppTheme.accentEmerald,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.electric_rickshaw_rounded,
                        color: Colors.white,
                        size: 26,
                      ),
                      Text(
                        'FRONT VIEW',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 7.5,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Verified Tricycle (Front Photo & 4 Angles)',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                          color: AppTheme.primarySlate,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${_matchedDriver['toda']} • Tap for Driver Info & 4 Photos',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: Colors.grey.shade700,
                        ),
                      ),
                    ],
                  ),
                ),
                const Icon(
                  Icons.chevron_right_rounded,
                  color: AppTheme.accentEmerald,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          decoration: BoxDecoration(
            color: const Color(0xFFFAFAFA),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFFEEEEEE)),
          ),
          child: Column(
            children: [
              _buildSummaryLine(
                'Ride',
                isDelivery
                    ? 'PasadaNorte Pa-Deliver'
                    : 'PasadaNorte Tricycle (${fb.category.name.toUpperCase()})',
              ),
              const SizedBox(height: 10),
              _buildSummaryLine(
                'Payment',
                widget.paymentMethod.split(' (').first,
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          decoration: BoxDecoration(
            color: const Color(0xFFFAFAFA),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFFEEEEEE)),
          ),
          child: Column(
            children: [
              _buildSummaryLine(
                'Trip Fare (${fb.distanceKm.toStringAsFixed(2)} km)',
                '₱${grossFare.toStringAsFixed(2)}',
              ),
              if (fb.discountAmount > 0) ...[
                const SizedBox(height: 10),
                _buildSummaryLine(
                  'Discounts (${fb.category.name.toUpperCase()} Ordinance)',
                  '- ₱${fb.discountAmount.toStringAsFixed(2)}',
                  valueColor: AppTheme.accentEmerald,
                ),
              ],
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Divider(height: 1, color: Colors.grey.shade200),
              ),
              _buildSummaryLine(
                'Total Paid',
                '₱${fb.finalFare.toStringAsFixed(2)}',
                isBold: true,
              ),
            ],
          ),
        ),
        if (showCancelButton) ...[
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: OutlinedButton(
              onPressed: _openCancelRideScreen,
              style: OutlinedButton.styleFrom(
                foregroundColor: AppTheme.cancelRed,
                side: const BorderSide(color: AppTheme.cancelRed, width: 1.6),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(30),
                ),
              ),
              child: const Text(
                'Cancel Ride',
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.cancelRed,
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSummaryLine(
    String label,
    String value, {
    bool isBold = false,
    Color? valueColor,
  }) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: isBold ? FontWeight.w700 : FontWeight.w500,
              color: Colors.grey.shade600,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.end,
            style: TextStyle(
              fontSize: isBold ? 15 : 14,
              fontWeight: isBold ? FontWeight.w800 : FontWeight.w700,
              color: valueColor ?? AppTheme.primarySlate,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildPassengerPinAvatar({required double size}) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: const Color(0xFFE2E8F0),
        border: Border.all(color: Colors.white, width: 3),
        boxShadow: const [
          BoxShadow(color: Colors.black26, blurRadius: 8),
        ],
      ),
      child: ClipOval(
        child: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              colors: [Color(0xFF3B82F6), Color(0xFF1D4ED8)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          child: Center(
            child: Icon(
              Icons.person_rounded,
              color: Colors.white,
              size: size * 0.58,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDriverAvatar({required double size}) {
    final photoUrl = (_matchedDriver['photoUrl'] ?? '').trim();
    Widget fallbackIcon() => Container(
          width: size,
          height: size,
          decoration: const BoxDecoration(
            shape: BoxShape.circle,
            gradient: LinearGradient(
              colors: [Color(0xFF818CF8), Color(0xFF6366F1)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          child: Center(
            child: Icon(
              Icons.person_rounded,
              color: Colors.white,
              size: size * 0.62,
            ),
          ),
        );

    if (photoUrl.isEmpty) return fallbackIcon();
    return ClipOval(
      child: Image.network(
        photoUrl,
        width: size,
        height: size,
        fit: BoxFit.cover,
        errorBuilder: (context, error, stackTrace) => fallbackIcon(),
      ),
    );
  }

  Widget _buildGreenOutlinedIconButton({
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
    int badgeCount = 0,
  }) {
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        label: tooltip,
        child: InkWell(
          onTap: onTap,
          customBorder: const CircleBorder(),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: AppTheme.accentEmerald, width: 1.6),
                ),
                child: Icon(
                  icon,
                  color: AppTheme.accentEmerald,
                  size: 22,
                ),
              ),
              if (badgeCount > 0)
                Positioned(
                  right: -2,
                  top: -2,
                  child: Container(
                    key: const Key('passenger_chat_unread_badge'),
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                    constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
                    decoration: BoxDecoration(
                      color: AppTheme.cancelRed,
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white, width: 1.5),
                    ),
                    child: Center(
                      child: Text(
                        badgeCount > 9 ? '9+' : '$badgeCount',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFloatingMapCircleButton({
    required IconData icon,
    required double size,
    required VoidCallback onTap,
    String? tooltip,
  }) {
    final label = tooltip ?? (icon == Icons.chevron_left_rounded ? 'Go back' : 'Recenter map');
    return Tooltip(
      message: label,
      child: Semantics(
        button: true,
        label: label,
        child: Material(
          color: Colors.white,
          shape: const CircleBorder(),
          elevation: 4,
          shadowColor: Colors.black26,
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: SizedBox(
              width: 48,
              height: 48,
              child: Center(
                child: Icon(
                  icon,
                  size: size,
                  color: AppTheme.primarySlate,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PinTrianglePainter extends CustomPainter {
  final Color color;

  const _PinTrianglePainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    final path = ui.Path()
      ..moveTo(0, 0)
      ..lineTo(size.width / 2, size.height)
      ..lineTo(size.width, 0)
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _PinTrianglePainter oldDelegate) =>
      oldDelegate.color != color;
}

// Directional heading arrow painter for driver photo marker
class _DirectionalHeadingArrowPainter extends CustomPainter {
  final Color color;

  const _DirectionalHeadingArrowPainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;

    final path = ui.Path()
      ..moveTo(size.width / 2, 0)
      ..lineTo(size.width, size.height)
      ..lineTo(size.width / 2, size.height - 2.5)
      ..lineTo(0, size.height)
      ..close();

    final shadowPaint = Paint()
      ..color = Colors.black38
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2);
    canvas.drawPath(path.shift(const Offset(0, 1)), shadowPaint);
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _DirectionalHeadingArrowPainter oldDelegate) =>
      oldDelegate.color != color;
}

// Custom Painter for the 5 Expressive Mood Faces ("How was your mood during this trip?")
class _MoodFacePainter extends CustomPainter {
  final int moodIndex; // 0 = Very Sad, 1 = Sad, 2 = Neutral, 3 = Happy, 4 = Beaming
  final Color faceColor;

  const _MoodFacePainter({
    required this.moodIndex,
    required this.faceColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final eyePaint = Paint()
      ..color = faceColor
      ..style = PaintingStyle.fill;

    final mouthPaint = Paint()
      ..color = faceColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round;

    final double w = size.width;
    final double h = size.height;

    // Eyes
    canvas.drawCircle(Offset(w * 0.36, h * 0.38), 3.0, eyePaint);
    canvas.drawCircle(Offset(w * 0.64, h * 0.38), 3.0, eyePaint);

    // Mouth based on moodIndex
    final path = ui.Path();
    switch (moodIndex) {
      case 0: // Deep frown
        path.moveTo(w * 0.30, h * 0.70);
        path.quadraticBezierTo(w * 0.50, h * 0.52, w * 0.70, h * 0.70);
        canvas.drawPath(path, mouthPaint);
      case 1: // Slight frown
        path.moveTo(w * 0.32, h * 0.67);
        path.quadraticBezierTo(w * 0.50, h * 0.58, w * 0.68, h * 0.67);
        canvas.drawPath(path, mouthPaint);
      case 2: // Neutral straight line
        canvas.drawLine(
          Offset(w * 0.33, h * 0.64),
          Offset(w * 0.67, h * 0.64),
          mouthPaint,
        );
      case 3: // Happy smile (default selected)
        path.moveTo(w * 0.30, h * 0.58);
        path.quadraticBezierTo(w * 0.50, h * 0.74, w * 0.70, h * 0.58);
        canvas.drawPath(path, mouthPaint);
      default: // Very Happy / Beaming open smile
        final openSmilePaint = Paint()
          ..color = faceColor
          ..style = PaintingStyle.fill;
        path.moveTo(w * 0.28, h * 0.56);
        path.quadraticBezierTo(w * 0.50, h * 0.78, w * 0.72, h * 0.56);
        path.close();
        canvas.drawPath(path, openSmilePaint);
    }
  }

  @override
  bool shouldRepaint(covariant _MoodFacePainter oldDelegate) =>
      oldDelegate.moodIndex != moodIndex || oldDelegate.faceColor != faceColor;
}

// ============================================================================
// RIDE COMPLETED FEEDBACK SCREEN ("Thanks for your feedback!")
// ============================================================================
class _RideFeedbackCompletedScreen extends StatelessWidget {
  const _RideFeedbackCompletedScreen();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        leading: IconButton(
          onPressed: () => Navigator.of(context).popUntil((r) => r.isFirst),
          icon: const Icon(Icons.close_rounded, color: AppTheme.primarySlate),
        ),
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 28),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 84,
                        height: 84,
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: AppTheme.accentEmerald,
                        ),
                        child: const Icon(
                          Icons.check_rounded,
                          color: Colors.white,
                          size: 46,
                        ),
                      ),
                      const SizedBox(height: 26),
                      const Text(
                        'Thanks for your feedback!',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 24,
                          fontWeight: FontWeight.w800,
                          color: AppTheme.primarySlate,
                          letterSpacing: -0.3,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        'See you on your next trip!',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 15,
                          color: Colors.grey.shade600,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Container(
              padding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
              decoration: BoxDecoration(
                color: Colors.white,
                border: Border(top: BorderSide(color: Colors.grey.shade100)),
              ),
              child: SizedBox(
                width: double.infinity,
                height: 54,
                child: ElevatedButton(
                  onPressed: () =>
                      Navigator.of(context).popUntil((r) => r.isFirst),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.accentEmerald,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(30),
                    ),
                    elevation: 0,
                  ),
                  child: const Text(
                    'OK',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ============================================================================
// DRIVER INFORMATION + PASADANORTE 4-ANGLE VEHICLE PHOTOS
// ============================================================================
class _DriverInformationScreen extends StatelessWidget {
  final Map<String, String> driverData;
  final VoidCallback onOpenChat;
  final VoidCallback onOpenCall;

  const _DriverInformationScreen({
    required this.driverData,
    required this.onOpenChat,
    required this.onOpenCall,
  });

  @override
  Widget build(BuildContext context) {
    final angles = [
      {'badge': 'FRONT VIEW', 'desc': 'MTOP #0418 • Headlamp & Windshield'},
      {'badge': 'BACK VIEW', 'desc': 'Plate #IN-4829 • Rear Reflectors'},
      {'badge': 'LEFT VIEW', 'desc': 'Honda TMX 125 • TODA Sticker'},
      {'badge': 'RIGHT VIEW', 'desc': 'Sidecar Entrance & Fare Matrix'},
    ];

    return Scaffold(
      backgroundColor: const Color(0xFFF8F9FA),
      appBar: AppBar(
        title: const Text('Driver Information'),
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Column(
                  children: [
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        vertical: 24,
                        horizontal: 20,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Column(
                        children: [
                          Container(
                            width: 96,
                            height: 96,
                            decoration: const BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: LinearGradient(
                                colors: [Color(0xFF818CF8), Color(0xFF6366F1)],
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                              ),
                            ),
                            child: const Icon(
                              Icons.person_rounded,
                              color: Colors.white,
                              size: 56,
                            ),
                          ),
                          const SizedBox(height: 16),
                          Text(
                            driverData['name']!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w800,
                              color: AppTheme.primarySlate,
                            ),
                          ),
                          const SizedBox(height: 8),
                          InkWell(
                            onTap: () {
                              Clipboard.setData(
                                ClipboardData(text: driverData['phone']!),
                              );
                                                          },
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  driverData['phone']!,
                                  style: TextStyle(
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w600,
                                    color: Colors.grey.shade700,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Icon(
                                  Icons.copy_rounded,
                                  size: 16,
                                  color: Colors.grey.shade500,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        vertical: 20,
                        horizontal: 16,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceAround,
                        children: [
                          _buildStatColumn(
                            icon: Icons.star_outline_rounded,
                            value: driverData['rating']!,
                            label: 'Rating',
                          ),
                          _buildStatColumn(
                            icon: Icons.electric_rickshaw_outlined,
                            value: driverData['rideOrders']!,
                            label: 'Ride orders',
                          ),
                          _buildStatColumn(
                            icon: Icons.access_time_rounded,
                            value: driverData['yearsExp']!,
                            label: 'Years',
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(20),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Column(
                        children: [
                          _buildDetailRow(
                            'Member Since',
                            driverData['memberSince']!,
                          ),
                          const SizedBox(height: 14),
                          _buildDetailRow(
                            'Tricycle Model',
                            driverData['vehicleModel']!,
                          ),
                          const SizedBox(height: 14),
                          _buildDetailRow('Color', driverData['color']!),
                          const SizedBox(height: 14),
                          _buildDetailRow(
                            'MTOP Body Number',
                            driverData['bodyNumber']!,
                          ),
                          const SizedBox(height: 14),
                          _buildDetailRow(
                            'Plate Number',
                            driverData['plateNumber']!,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(18),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '4-Angle Verified Tricycle Documentation',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: AppTheme.primarySlate,
                            ),
                          ),
                          const SizedBox(height: 12),
                          GridView.builder(
                            shrinkWrap: true,
                            physics: const NeverScrollableScrollPhysics(),
                            itemCount: angles.length,
                            gridDelegate:
                                const SliverGridDelegateWithFixedCrossAxisCount(
                              crossAxisCount: 2,
                              mainAxisSpacing: 10,
                              crossAxisSpacing: 10,
                              childAspectRatio: 1.55,
                            ),
                            itemBuilder: (context, index) {
                              final item = angles[index];
                              return Container(
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: AppTheme.accentEmeraldLight,
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color: AppTheme.accentEmerald
                                        .withValues(alpha: 0.35),
                                  ),
                                ),
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    const Icon(
                                      Icons.electric_rickshaw_rounded,
                                      color: AppTheme.accentEmerald,
                                      size: 26,
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      item['badge']!,
                                      style: const TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w900,
                                        color: AppTheme.accentEmerald,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      item['desc']!,
                                      textAlign: TextAlign.center,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 9.5,
                                        color: Colors.grey.shade700,
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Container(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
              decoration: const BoxDecoration(
                color: Colors.white,
                boxShadow: [
                  BoxShadow(
                    color: Colors.black12,
                    blurRadius: 12,
                    offset: Offset(0, -2),
                  ),
                ],
              ),
              child: Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 52,
                      child: ElevatedButton.icon(
                        onPressed: () {
                          Navigator.pop(context);
                          onOpenCall();
                        },
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppTheme.accentEmeraldLight,
                          foregroundColor: AppTheme.accentEmerald,
                          elevation: 0,
                        ),
                        icon: const Icon(Icons.phone_rounded, size: 19),
                        label: const Text('Call'),
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: SizedBox(
                      height: 52,
                      child: ElevatedButton.icon(
                        onPressed: () {
                          Navigator.pop(context);
                          onOpenChat();
                        },
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppTheme.accentEmerald,
                          foregroundColor: Colors.white,
                          elevation: 0,
                        ),
                        icon: const Icon(Icons.chat_bubble_rounded, size: 18),
                        label: const Text('Chat'),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatColumn({
    required IconData icon,
    required String value,
    required String label,
  }) {
    return Column(
      children: [
        Container(
          width: 52,
          height: 52,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: Colors.grey.shade200, width: 1.5),
          ),
          child: Icon(icon, color: AppTheme.primarySlate, size: 24),
        ),
        const SizedBox(height: 10),
        Text(
          value,
          style: const TextStyle(
            fontSize: 17,
            fontWeight: FontWeight.w800,
            color: AppTheme.primarySlate,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          label,
          style: TextStyle(
            fontSize: 12,
            color: Colors.grey.shade500,
          ),
        ),
      ],
    );
  }

  Widget _buildDetailRow(String label, String value) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 14,
            color: Colors.grey.shade600,
            fontWeight: FontWeight.w500,
          ),
        ),
        Flexible(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: AppTheme.primarySlate,
            ),
          ),
        ),
      ],
    );
  }
}

// ============================================================================
// IN-APP CHAT WITH DRIVER
// ============================================================================
class _DriverChatScreen extends StatefulWidget {
  final Map<String, String> driverData;
  final String passengerName;
  final String pickupName;
  final String? rideId;
  final VoidCallback onOpenCall;

  const _DriverChatScreen({
    required this.driverData,
    required this.passengerName,
    required this.pickupName,
    this.rideId,
    required this.onOpenCall,
  });

  @override
  State<_DriverChatScreen> createState() => _DriverChatScreenState();
}

class _DriverChatScreenState extends State<_DriverChatScreen> {
  final TextEditingController _msgController = TextEditingController();
  late final List<Map<String, dynamic>> _messages;
  StreamSubscription<Map<String, dynamic>>? _chatSub;

  @override
  void initState() {
    super.initState();
    _messages = [];
    for (final existing in SupabaseService.tripChatNotifier.value) {
      final incomingRideId = (existing['ride_id'] ?? '').toString();
      if (incomingRideId.isNotEmpty &&
          widget.rideId != null &&
          incomingRideId != widget.rideId) {
        continue;
      }
      final text = (existing['text'] ?? '').toString();
      final isMe = existing['sender'] == 'passenger';
      if (!_messages.any((m) => m['text'] == text)) {
        _messages.add({
          'isMe': isMe,
          'text': text,
          'time': (existing['time'] ?? 'Now').toString(),
        });
      }
    }
    _chatSub = SupabaseService.onTripChatMessage.listen((msg) {
      if (!mounted) return;
      final incomingRideId = (msg['ride_id'] ?? '').toString();
      if (incomingRideId.isNotEmpty &&
          widget.rideId != null &&
          incomingRideId != widget.rideId) {
        return;
      }
      final text = (msg['text'] ?? '').toString();
      final isMe = msg['sender'] == 'passenger';
      if (!_messages.any((m) => m['text'] == text && m['isMe'] == isMe)) {
        setState(() {
          _messages.add({
            'isMe': isMe,
            'text': text,
            'time': (msg['time'] ?? 'Now').toString(),
          });
        });
      }
    });
  }

  @override
  void dispose() {
    _chatSub?.cancel();
    _msgController.dispose();
    super.dispose();
  }

  void _sendMessage() {
    final text = _msgController.text.trim();
    if (text.isEmpty) return;
    setState(() {
      _messages.add({
        'isMe': true,
        'text': text,
        'time': 'Now',
      });
      _msgController.clear();
    });
    SupabaseService.sendTripChatMessage(
      senderRole: 'passenger',
      senderName: widget.passengerName,
      text: text,
      rideId: widget.rideId,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        title: Text(widget.driverData['name']!),
        actions: [
          IconButton(
            onPressed: widget.onOpenCall,
            icon: const Icon(Icons.phone_outlined),
          ),
          const SizedBox(width: 6),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: ListView.builder(
                padding: const EdgeInsets.all(20),
                itemCount: _messages.length,
                itemBuilder: (context, idx) {
                  final m = _messages[idx];
                  final isMe = m['isMe'] as bool;
                  return Align(
                    alignment:
                        isMe ? Alignment.centerRight : Alignment.centerLeft,
                    child: Container(
                      margin: const EdgeInsets.only(bottom: 12),
                      constraints: BoxConstraints(
                        maxWidth: MediaQuery.of(context).size.width * 0.76,
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 12,
                      ),
                      decoration: BoxDecoration(
                        color: isMe
                            ? AppTheme.accentEmerald
                            : const Color(0xFFF5F5F5),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          Text(
                            m['text'] as String,
                            style: TextStyle(
                              fontSize: 14,
                              height: 1.4,
                              color: isMe
                                  ? Colors.white
                                  : AppTheme.primarySlate,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            m['time'] as String,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: isMe
                                  ? Colors.white.withValues(alpha: 0.8)
                                  : Colors.grey.shade500,
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
            Container(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
              decoration: BoxDecoration(
                color: Colors.white,
                border: Border(top: BorderSide(color: Colors.grey.shade200)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _msgController,
                      onSubmitted: (_) => _sendMessage(),
                      decoration: InputDecoration(
                        hintText: 'Send a message...',
                        prefixIcon: Icon(
                          Icons.sentiment_satisfied_alt_rounded,
                          color: Colors.grey.shade500,
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 12,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  InkWell(
                    onTap: _sendMessage,
                    customBorder: const CircleBorder(),
                    child: Container(
                      width: 48,
                      height: 48,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppTheme.accentEmerald,
                      ),
                      child: const Icon(
                        Icons.send_rounded,
                        color: Colors.white,
                        size: 20,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ============================================================================
// CANCEL RIDE REASON & CANCELED CONFIRMATION
// ============================================================================
class _CancelRideReasonScreen extends StatefulWidget {
  final ValueChanged<String>? onConfirmedCancel;

  const _CancelRideReasonScreen({this.onConfirmedCancel});

  @override
  State<_CancelRideReasonScreen> createState() =>
      _CancelRideReasonScreenState();
}

class _CancelRideReasonScreenState extends State<_CancelRideReasonScreen> {
  int _selectedReasonIndex = 0;

  static const List<String> _reasons = [
    'Change in plans',
    'Waiting for long time',
    'Unable to contact driver',
    'Driver denied to go to destination',
    'Driver denied to come to pickup',
    'Wrong address shown',
    'The price is not reasonable',
    'Emergency situation',
    'Booking mistake',
    'Poor weather conditions',
    'Other',
  ];

  void _confirmCancel() {
    widget.onConfirmedCancel?.call(_reasons[_selectedReasonIndex]);
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.white,
        insetPadding: const EdgeInsets.symmetric(horizontal: 24),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 32, 24, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 72,
                height: 72,
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  color: AppTheme.accentEmerald,
                ),
                child: const Icon(
                  Icons.check_rounded,
                  color: Colors.white,
                  size: 40,
                ),
              ),
              const SizedBox(height: 22),
              const Text(
                'Ride has been canceled!',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 21,
                  fontWeight: FontWeight.w800,
                  color: AppTheme.primarySlate,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                'Your dispatch request has been canceled without penalty. You can book a new ride anytime.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13.5,
                  color: Colors.grey.shade600,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 26),
              SizedBox(
                width: double.infinity,
                height: 52,
                child: ElevatedButton(
                  onPressed: () {
                    Navigator.of(ctx).pop();
                    Navigator.of(context).popUntil((route) => route.isFirst);
                  },
                  child: const Text('OK'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        leading: IconButton(
          onPressed: () => Navigator.pop(context),
          icon: const Icon(Icons.close_rounded),
        ),
        title: const Text('Cancel Ride'),
      ),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(22, 12, 22, 8),
              child: Text(
                'Why are you cancelling?',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w800,
                  color: AppTheme.primarySlate,
                ),
              ),
            ),
            Expanded(
              child: ListView.builder(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                itemCount: _reasons.length,
                itemBuilder: (context, index) {
                  final selected = _selectedReasonIndex == index;
                  return ListTile(
                    onTap: () => setState(() => _selectedReasonIndex = index),
                    leading: Icon(
                      selected
                          ? Icons.radio_button_checked_rounded
                          : Icons.radio_button_unchecked_rounded,
                      color: AppTheme.accentEmerald,
                      size: 22,
                    ),
                    title: Text(
                      _reasons[index],
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        color: AppTheme.primarySlate,
                      ),
                    ),
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(22, 10, 22, 20),
              child: SizedBox(
                width: double.infinity,
                height: 54,
                child: ElevatedButton(
                  onPressed: _confirmCancel,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.cancelRed,
                    foregroundColor: Colors.white,
                  ),
                  child: const Text('Confirm Cancel'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
