import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../../core/services/driver_stats_service.dart';
import '../../../core/services/location_service.dart';
import '../../../core/services/resilient_tile_provider.dart';
import '../../../core/services/supabase_service.dart';
import '../../../core/services/webrtc_voice_call_service.dart';
import '../../../core/services/system_notification_service.dart';
import '../../../core/services/toda_queue_service.dart';
import '../../../core/theme/app_theme.dart';

enum DriverTripStage {
  enRouteToPickup,
  arrivedAtPickup,
  inTransitToDropoff,
  tripCompleted,
  returningToPila,
}

class DriverActiveTripScreen extends StatefulWidget {
  final String driverName;
  final String? driverPhone;
  final String? driverPhotoUrl;
  final String passengerName;
  final String? passengerPhone;
  final String passengerCategory;
  final LocationPoint pickupPoint;
  final LocationPoint dropoffPoint;
  final double distanceKm;
  final double regularFare;
  final double discountedFare;
  final String paymentMethod;
  final bool initialSheetExpanded;
  final LatLng? initialDriverLocation;
  final String? rideId;

  const DriverActiveTripScreen({
    super.key,
    required this.driverName,
    this.rideId,
    this.driverPhone,
    this.driverPhotoUrl,
    this.passengerName = 'Maria Clara Santos',
    this.passengerPhone,
    this.passengerCategory = 'STUDENT (FLAT ₱5.00 DISCOUNT)',
    this.pickupPoint = const LocationPoint(
      latitude: 18.194096,
      longitude: 120.595856,
      name: 'Laoag Central Terminal & Public Market',
      zoneCode: 'Z01',
    ),
    this.dropoffPoint = const LocationPoint(
      latitude: 18.203595,
      longitude: 120.593643,
      name: 'MMSU Laoag Campus (CTE / CIT Gate)',
      zoneCode: 'Z02',
    ),
    this.distanceKm = 1.25,
    this.regularFare = 20.00,
    this.discountedFare = 15.00,
    this.paymentMethod = 'CASH TO COLLECT',
    this.initialSheetExpanded = false,
    this.initialDriverLocation,
  });

  @override
  State<DriverActiveTripScreen> createState() => _DriverActiveTripScreenState();
}

class _DriverActiveTripScreenState extends State<DriverActiveTripScreen>
    with SingleTickerProviderStateMixin {
  final MapController _mapController = MapController();
  static const double _navigationZoom = 17.5;
  DriverTripStage _currentStage = DriverTripStage.enRouteToPickup;
  TodaTerminal? _returnTerminal;
  bool _cashReceived = true;
  bool _isTurnByTurnVoiceMuted = false;
  late bool _isSheetExpanded;

  // Dynamic route segments: Traversed route trail left behind vs active ahead route
  List<LatLng> get _traversedPolyline {
    if (_currentRoutePolyline.isEmpty) return [];
    final endIndex = min(_currentPolylineIndex + 1, _currentRoutePolyline.length);
    final points = List<LatLng>.from(_currentRoutePolyline.sublist(0, endIndex));
    if (points.isNotEmpty && points.last != _currentDriverLocation) {
      points.add(_currentDriverLocation);
    }
    return points;
  }

  List<LatLng> get _remainingPolyline {
    if (_currentRoutePolyline.isEmpty) return [];
    final points = <LatLng>[_currentDriverLocation];
    final nextIndex = min(_currentPolylineIndex + 1, _currentRoutePolyline.length);
    if (nextIndex < _currentRoutePolyline.length) {
      points.addAll(_currentRoutePolyline.sublist(nextIndex));
    }
    return points;
  }

  // Periodic telemetry timer & live hardware GPS subscription
  Timer? _telemetryTimer;
  Timer? _connectivityTimer;
  bool _isNetworkOffline = false;
  StreamSubscription<Position>? _gpsSub;
  double _currentHeading = 0.0;

  // Auto-follow and reroute state (RA 10913 Anti-Distracted Driving Hands-Free HUD)
  int _currentPolylineIndex = 0;
  bool _isAutoFollowLocked = true;
  Timer? _autoFollowResumeTimer;
  bool _isOffRoute = false;
  bool _isRerouting = false;
  // Driver live GPS position
  late LatLng _currentDriverLocation;
  List<LatLng> _currentRoutePolyline = [];

  // Chat conversation
  StreamSubscription<Map<String, dynamic>>? _chatSub;
  StreamSubscription<Map<String, dynamic>>? _callSignalSub;
  StreamSubscription<Map<String, dynamic>>? _stageUpdateSub;
  Timer? _activeCallTimer;
  StreamSubscription<Map<String, dynamic>>? _activeModalCallSub;
  bool _isCallDialogOpen = false;
  bool _isChatSheetOpen = false;
  int _unreadChatCount = 0;
  final List<Map<String, String>> _chatMessages = [];

  String get _passengerInitials {
    final parts = widget.passengerName
        .trim()
        .split(RegExp(r'\s+'))
        .where((p) => p.isNotEmpty)
        .toList();
    if (parts.isEmpty) return 'P';
    if (parts.length == 1) return parts.first[0].toUpperCase();
    return '${parts.first[0]}${parts.last[0]}'.toUpperCase();
  }

  String get _resolvedPassengerPhone {
    final p = (widget.passengerPhone ?? '').trim();
    if (p.isNotEmpty) return p;
    return SupabaseService.debugForceOnlineForCall != null ? '+639178492038' : '';
  }

  String get _resolvedDriverPhone {
    final p = (widget.driverPhone ?? '').trim();
    if (p.isNotEmpty) return p;
    return SupabaseService.debugForceOnlineForCall != null ? '+63 917 840 2291' : '';
  }

  @override
  void initState() {
    super.initState();
    _isSheetExpanded = widget.initialSheetExpanded;
    SupabaseService.getDispatchChannel();
    bool matchesActiveRide(Map<String, dynamic> payload) {
      final incoming = (payload['ride_id'] ?? '').toString();
      return incoming.isEmpty ||
          widget.rideId == null ||
          incoming == widget.rideId;
    }

    _chatSub = SupabaseService.onTripChatMessage.listen((msg) {
      if (!mounted || !matchesActiveRide(msg)) return;
      final sender = (msg['sender'] ?? '').toString();
      final text = (msg['text'] ?? '').toString();
      final time = (msg['time'] ?? 'Now').toString();
      final isNew =
          !_chatMessages.any((m) => m['text'] == text && m['sender'] == sender);
      setState(() {
        if (isNew) {
          _chatMessages.add({'sender': sender, 'text': text, 'time': time});
        }
        if (sender == 'passenger' && !_isChatSheetOpen) {
          _unreadChatCount++;
        }
      });
      if (sender == 'passenger' && !_isChatSheetOpen && mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text('💬 ${widget.passengerName}: $text'),
              backgroundColor: AppTheme.primarySlate,
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 3),
            ),
          );
      }
    });
    _callSignalSub = SupabaseService.onTripCallSignal.listen((signal) {
      if (!mounted || !matchesActiveRide(signal)) return;
      final callerRole = (signal['caller_role'] ?? '').toString();
      final state = (signal['state'] ?? '').toString();
      if (callerRole == 'passenger' && state == 'ringing' && !_isCallDialogOpen) {
        _openActiveWifiCallSheet(isIncoming: true);
      }
    });
    _stageUpdateSub = SupabaseService.onTripStageUpdate.listen((payload) {
      if (!mounted || !matchesActiveRide(payload)) return;
      final stage = (payload['stage'] ?? '').toString();
      if (stage == 'canceled_by_passenger') {
        _gpsSub?.cancel();
        _telemetryTimer?.cancel();
        _activeCallTimer?.cancel();
        final reason = (payload['reason'] ?? 'Change in plans').toString();
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text('Passenger canceled the ride ($reason).'),
              backgroundColor: AppTheme.cancelRed,
            ),
          );
        Navigator.of(context, rootNavigator: true)
            .popUntil((route) => route.isFirst);
      }
    });
    _currentDriverLocation =
        widget.initialDriverLocation ?? LocationService.cachedUserHomeLocation.latLng;
    _buildStageRoute();
    _startRealGpsTracking();

    // Broadcast real GPS telemetry immediately & every 4 seconds to Supabase
    void pushTelemetry() {
      SupabaseService.broadcastDriverTelemetry(
        rideId: widget.rideId ?? 'ACTIVE_RIDE_${widget.driverName.hashCode.abs()}',
        latitude: _currentDriverLocation.latitude,
        longitude: _currentDriverLocation.longitude,
        heading: _currentHeading,
        stage: _currentStage.name,
        driverName: widget.driverName,
        passengerName: widget.passengerName,
        pickupName: widget.pickupPoint.name,
        dropoffName: widget.dropoffPoint.name,
      );
    }

    pushTelemetry();
    _telemetryTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      pushTelemetry();
    });

    // Real connectivity check every 6s so data drops in transit show a non-blocking banner
    _connectivityTimer = Timer.periodic(const Duration(seconds: 6), (_) async {
      if (!mounted) return;
      final hasNet = await SupabaseService.hasWifiOrDataForCall();
      if (!mounted) return;
      if (_isNetworkOffline != !hasNet) {
        setState(() => _isNetworkOffline = !hasNet);
      }
    });
  }

  @override
  void dispose() {
    _chatSub?.cancel();
    _callSignalSub?.cancel();
    _stageUpdateSub?.cancel();
    _activeCallTimer?.cancel();
    _activeModalCallSub?.cancel();
    _telemetryTimer?.cancel();
    _connectivityTimer?.cancel();
    _gpsSub?.cancel();
    _autoFollowResumeTimer?.cancel();
    super.dispose();
  }

  Future<void> _launchExternalNavigation() async {
    final target = _currentStage == DriverTripStage.enRouteToPickup
        ? widget.pickupPoint
        : widget.dropoffPoint;
    final uri = Uri.parse('google.navigation:q=${target.latitude},${target.longitude}&mode=d');
    final webUri = Uri.parse('https://www.google.com/maps/dir/?api=1&destination=${target.latitude},${target.longitude}');
    try {
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri);
      } else {
        await launchUrl(webUri, mode: LaunchMode.externalApplication);
      }
    } catch (_) {
      if (mounted) {
              }
    }
  }

  void _triggerSosEmergency() {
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
          'Broadcast distress beacon immediately to Laoag PNP Headquarters & TODA Central Dispatch with your live GPS coordinates?',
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
                driverName: widget.driverName,
                latitude: _currentDriverLocation.latitude,
                longitude: _currentDriverLocation.longitude,
                reason: 'DRIVER_PANIC_BUTTON_ACTIVE_TRIP',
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

  Future<void> _buildStageRoute() async {
    final LocationPoint origin;
    final LocationPoint destination;

    if (_currentStage == DriverTripStage.enRouteToPickup) {
      origin = LocationPoint(
        latitude: _currentDriverLocation.latitude,
        longitude: _currentDriverLocation.longitude,
        name: 'Driver Live GPS',
      );
      destination = widget.pickupPoint;
    } else {
      origin = widget.pickupPoint;
      destination = widget.dropoffPoint;
    }

    try {
      final routeResult = await LocationService.fetchRoadRoute(origin, destination);
      if (mounted && routeResult.polylinePoints.length >= 2) {
        setState(() {
          _currentRoutePolyline = routeResult.polylinePoints;
          _currentPolylineIndex = 0;
        });
        _startNavigationDrive();
        return;
      }
    } catch (_) {}

    // Fallback: Smart Laoag street grid path (never cuts through buildings)
    if (mounted) {
      setState(() {
        _currentRoutePolyline = [
          origin.latLng,
          LatLng(origin.latitude, destination.longitude),
          destination.latLng,
        ];
        _currentPolylineIndex = 0;
      });
      _startNavigationDrive();
    }
  }

  void _startRealGpsTracking() {
    unawaited(_refreshInitialDriverGps());
    try {
      _gpsSub?.cancel();
      _gpsSub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.bestForNavigation,
          distanceFilter: 2,
        ),
      ).listen(_onDriverGpsPosition, onError: (_) {});
    } catch (_) {}
  }

  Future<void> _refreshInitialDriverGps() async {
    if (widget.initialDriverLocation != null) return;
    final pos = await LocationService.getCurrentValidGpsPosition();
    if (mounted &&
        pos != null &&
        LocationService.isWithinServiceArea(pos.latitude, pos.longitude)) {
      _onDriverGpsPosition(pos);
    }
  }

  int _findNearestRouteIndex(List<LatLng> path, LatLng pos) {
    if (path.isEmpty) return 0;
    int best = 0;
    double bestDistSq = double.infinity;
    for (int i = 0; i < path.length; i++) {
      final dLat = path[i].latitude - pos.latitude;
      final dLng = path[i].longitude - pos.longitude;
      final dSq = dLat * dLat + dLng * dLng;
      if (dSq < bestDistSq) {
        bestDistSq = dSq;
        best = i;
      }
    }
    return best;
  }

  void _onDriverGpsPosition(Position pos) {
    if (!mounted ||
        !LocationService.isWithinServiceArea(pos.latitude, pos.longitude)) {
      return;
    }
    // Reject coarse indoor/cell-tower GPS fixes so the driver pin never jumps
    // off the road right after accepting a ride.
    if (pos.accuracy.isFinite && pos.accuracy > 35.0) {
      return;
    }
    final nextPos = LatLng(pos.latitude, pos.longitude);
    final jumpMeters = LocationService.calculateDistanceInKm(
          _currentDriverLocation.latitude,
          _currentDriverLocation.longitude,
          nextPos.latitude,
          nextPos.longitude,
        ) *
        1000.0;
    final speedMps = (pos.speed.isFinite && pos.speed >= 0) ? pos.speed : 0.0;
    if (pos.accuracy.isFinite &&
        pos.accuracy > 22.0 &&
        speedMps < 1.5 &&
        jumpMeters > 20.0) {
      return;
    }
    setState(() {
      _currentDriverLocation = nextPos;
      if (pos.heading.isFinite && pos.heading >= 0) {
        _currentHeading = pos.heading;
      }
      if (_currentRoutePolyline.isNotEmpty) {
        _currentPolylineIndex =
            _findNearestRouteIndex(_currentRoutePolyline, nextPos);
      }
    });

    if (_isAutoFollowLocked) {
      try {
        _mapController.move(_currentDriverLocation, _navigationZoom);
      } catch (_) {}
    }

    if (_currentStage == DriverTripStage.enRouteToPickup ||
        _currentStage == DriverTripStage.inTransitToDropoff) {
      final targetLatLng = _currentStage == DriverTripStage.enRouteToPickup
          ? widget.pickupPoint.latLng
          : widget.dropoffPoint.latLng;
      final remainingMeters = (LocationService.calculateDistanceInKm(
                _currentDriverLocation.latitude,
                _currentDriverLocation.longitude,
                targetLatLng.latitude,
                targetLatLng.longitude,
              ) *
              1000)
          .round()
          .clamp(0, 50000);
      SupabaseService.broadcastTripStageUpdate(
        stage: _currentStage == DriverTripStage.enRouteToPickup
            ? 'driver_en_route_telemetry'
            : 'driver_in_transit_telemetry',
        rideId: widget.rideId,
        driverName: widget.driverName,
        lat: _currentDriverLocation.latitude,
        lng: _currentDriverLocation.longitude,
        reason: remainingMeters.toString(),
      );

      if (_currentRoutePolyline.length >= 2 && !_isRerouting) {
        final offRouteDist = LocationService.distanceToPolylineMeters(
          _currentDriverLocation,
          _currentRoutePolyline,
        );
        if (offRouteDist > 38.0) {
          _triggerDynamicReroute(reason: 'Detour detected');
        }
      }
    } else if (_currentStage == DriverTripStage.returningToPila) {
      final targetTerminal = _returnTerminal ?? _getReturnTerminal();
      final distToTerminal = LocationService.calculateDistanceInKm(
            _currentDriverLocation.latitude,
            _currentDriverLocation.longitude,
            targetTerminal.centerPoint.latitude,
            targetTerminal.centerPoint.longitude,
          ) *
          1000.0;
      if (distToTerminal <= targetTerminal.radiusMeters && !_hasArrivedAtPila) {
        _hasArrivedAtPila = true;
        _gpsSub?.cancel();
        _onArrivedAtPila(targetTerminal, distToTerminal);
      }
    }
  }

  void _startNavigationDrive() {
    // Live hardware GPS stream (_gpsSub) drives position updates; no simulation timer.
  }

  Future<void> _triggerDynamicReroute({String reason = 'Traffic or road obstruction'}) async {
    if (_isRerouting) return;
    setState(() {
      _isRerouting = true;
      _isOffRoute = true;
    });

    final destination = _currentStage == DriverTripStage.enRouteToPickup
        ? widget.pickupPoint
        : widget.dropoffPoint;

    final origin = LocationPoint(
      latitude: _currentDriverLocation.latitude,
      longitude: _currentDriverLocation.longitude,
      name: 'Driver Current GPS',
    );

    try {
      final newRoute = await LocationService.fetchRoadRoute(origin, destination);
      if (mounted && newRoute.polylinePoints.length >= 2) {
        setState(() {
          _currentRoutePolyline = newRoute.polylinePoints;
          _currentPolylineIndex = 0;
          _isRerouting = false;
          _isOffRoute = false;
        });
        // Sync recalculated route to the passenger's live map immediately.
        unawaited(
          SupabaseService.broadcastTripStageUpdate(
            stage: 'driver_route_updated',
            rideId: widget.rideId,
            driverName: widget.driverName,
            extra: {
              'for_stage': _currentStage.name,
              'polyline': newRoute.polylinePoints
                  .map((p) => [p.latitude, p.longitude])
                  .toList(),
            },
          ),
        );
        _startNavigationDrive();
        return;
      }
    } catch (_) {}

    if (mounted) {
      setState(() {
        _isRerouting = false;
        _isOffRoute = false;
      });
      _startNavigationDrive();
    }
  }


  void _onSlideActionTriggered() {
    setState(() {
      if (_currentStage == DriverTripStage.enRouteToPickup) {
        _currentStage = DriverTripStage.arrivedAtPickup;
        _isSheetExpanded = true; // Slides up when arrived at pickup waiting for passenger
        _buildStageRoute();
      } else if (_currentStage == DriverTripStage.arrivedAtPickup) {
        _currentStage = DriverTripStage.inTransitToDropoff;
        _isSheetExpanded = false; // Auto-collapse to Image 2 & 3 for clear road map view during transit
        _buildStageRoute();
        _mapController.move(_currentDriverLocation, _navigationZoom);
      } else if (_currentStage == DriverTripStage.inTransitToDropoff) {
        _currentStage = DriverTripStage.tripCompleted;
        _isSheetExpanded = true;
        _showFareSettlementModal();
      }
    });
    SupabaseService.broadcastTripStageUpdate(
      stage: _currentStage.name,
      rideId: widget.rideId,
      driverName: widget.driverName,
      lat: _currentDriverLocation.latitude,
      lng: _currentDriverLocation.longitude,
      extra: _currentStage == DriverTripStage.tripCompleted
          ? {
              'rider_name': widget.passengerName,
              'body_no': DriverStatsService.bodyNumber,
              'origin': widget.pickupPoint.name,
              'destination': widget.dropoffPoint.name,
              'distance_km': widget.distanceKm,
              'collected_fare': widget.discountedFare,
              'expected_fare': widget.discountedFare,
            }
          : null,
    );
  }

  Future<void> _startPassengerCall() async {
    final passengerPhone = _resolvedPassengerPhone;
    final hasOnline = await SupabaseService.hasWifiOrDataForCall();
    if (!mounted) return;
    if (!hasOnline) {
      if (passengerPhone.isEmpty) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(
              content: Text('No Wi-Fi/Data and passenger phone number is unavailable.'),
              backgroundColor: AppTheme.cancelRed,
            ),
          );
        return;
      }
      await SupabaseService.launchCellularPhoneCall(passengerPhone);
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
    _openActiveWifiCallSheet(isIncoming: false);
    unawaited(
      SupabaseService.sendTripCallSignal(
        callerRole: 'driver',
        callerName: widget.driverName,
        callerPhone: _resolvedDriverPhone,
        state: 'ringing',
        rideId: widget.rideId,
      ),
    );
  }

  void _openActiveWifiCallSheet({required bool isIncoming}) {
    if (_isCallDialogOpen) return;
    _isCallDialogOpen = true;
    int callSeconds = 0;
    bool isConnected = false;
    bool isMuted = false;
    bool isSpeaker = false;
    _activeCallTimer?.cancel();
    _activeCallTimer = null;
    _activeModalCallSub?.cancel();
    _activeModalCallSub = null;

    showModalBottomSheet(
      context: context,
      useRootNavigator: true,
      isDismissible: false,
      backgroundColor: const Color(0xFF0F172A),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setCallState) {
          _activeCallTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
            if (!ctx.mounted) return;
            if (isConnected) {
              setCallState(() => callSeconds++);
            }
          });
          _activeModalCallSub ??=
              SupabaseService.onTripCallSignal.listen((signal) {
            if (!ctx.mounted) return;
            final incomingRideId = (signal['ride_id'] ?? '').toString();
            if (incomingRideId.isNotEmpty &&
                widget.rideId != null &&
                incomingRideId != widget.rideId) {
              return;
            }
            final state = (signal['state'] ?? '').toString();
            final callerRole = (signal['caller_role'] ?? '').toString();
            if (state == 'accepted') {
              if (!isConnected) {
                setCallState(() => isConnected = true);
                if (!isIncoming && callerRole == 'passenger') {
                  unawaited(
                    WebRtcVoiceCallService.instance.startAsCaller(
                      localRole: 'driver',
                      localName: widget.driverName,
                      localPhone: _resolvedDriverPhone,
                      rideId: widget.rideId,
                      speakerOn: isSpeaker,
                    ),
                  );
                }
              }
            } else if ((state == 'declined' || state == 'ended') &&
                callerRole == 'passenger') {
              _activeCallTimer?.cancel();
              _activeModalCallSub?.cancel();
              unawaited(WebRtcVoiceCallService.instance.hangUp());
              if (Navigator.of(ctx, rootNavigator: true).canPop()) {
                Navigator.of(ctx, rootNavigator: true).pop();
              }
            }
          });
          final mins = (callSeconds ~/ 60).toString().padLeft(2, '0');
          final secs = (callSeconds % 60).toString().padLeft(2, '0');
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                    decoration: BoxDecoration(
                      color: AppTheme.accentEmerald.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: const Text(
                      'Wi-Fi / Data Call',
                      style: TextStyle(
                        color: Color(0xFF34D399),
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    widget.passengerName,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 21,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    isConnected
                        ? '$mins:$secs • Connected via Wi-Fi / Data'
                        : isIncoming
                            ? 'Incoming Wi-Fi / Data Call...'
                            : 'Calling ${widget.passengerName}... • Ringing via Wi-Fi / Data',
                    style: const TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                  const SizedBox(height: 24),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (isIncoming && !isConnected) ...[
                        Expanded(
                          child: ElevatedButton.icon(
                            onPressed: () {
                              _activeCallTimer?.cancel();
                              _activeModalCallSub?.cancel();
                              SupabaseService.sendTripCallSignal(
                                callerRole: 'driver',
                                callerName: widget.driverName,
                                callerPhone: '+63 917 840 2291',
                                state: 'declined',
                                rideId: widget.rideId,
                              );
                              Navigator.of(ctx, rootNavigator: true).pop();
                            },
                            style: ElevatedButton.styleFrom(
                              backgroundColor: AppTheme.cancelRed,
                              foregroundColor: Colors.white,
                              minimumSize: const Size(0, 48),
                            ),
                            icon: const Icon(Icons.call_end_rounded),
                            label: const Text('Decline'),
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: ElevatedButton.icon(
                            onPressed: () async {
                              setCallState(() => isConnected = true);
                              await WebRtcVoiceCallService.instance.prepareAsCallee(
                                localRole: 'driver',
                                localName: widget.driverName,
                                localPhone: _resolvedDriverPhone,
                                rideId: widget.rideId,
                                speakerOn: isSpeaker,
                              );
                              await SupabaseService.sendTripCallSignal(
                                callerRole: 'driver',
                                callerName: widget.driverName,
                                callerPhone: _resolvedDriverPhone,
                                state: 'accepted',
                                rideId: widget.rideId,
                              );
                            },
                            style: ElevatedButton.styleFrom(
                              backgroundColor: AppTheme.accentEmerald,
                              foregroundColor: Colors.white,
                              minimumSize: const Size(0, 48),
                            ),
                            icon: const Icon(Icons.call_rounded),
                            label: const Text('Answer'),
                          ),
                        ),
                      ] else ...[
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              onPressed: () {
                                setCallState(() => isMuted = !isMuted);
                                WebRtcVoiceCallService.instance.setMuted(isMuted);
                              },
                              style: IconButton.styleFrom(
                                backgroundColor: isMuted
                                    ? Colors.white24
                                    : Colors.white10,
                              ),
                              icon: Icon(
                                isMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                                color: Colors.white,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              isMuted ? 'Muted' : 'Mute',
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 11,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(width: 12),
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              key: const Key('driver_loudspeaker_button'),
                              onPressed: () {
                                setCallState(() => isSpeaker = !isSpeaker);
                                unawaited(
                                  WebRtcVoiceCallService.instance
                                      .setSpeakerphone(isSpeaker),
                                );
                              },
                              style: IconButton.styleFrom(
                                backgroundColor: isSpeaker
                                    ? AppTheme.accentEmerald
                                    : Colors.white10,
                              ),
                              icon: Icon(
                                isSpeaker
                                    ? Icons.volume_up_rounded
                                    : Icons.volume_down_rounded,
                                color: Colors.white,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              isSpeaker ? 'Loudspeaker' : 'Speaker',
                              style: TextStyle(
                                color: isSpeaker
                                    ? const Color(0xFF34D399)
                                    : Colors.white70,
                                fontSize: 11,
                                fontWeight: isSpeaker
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(width: 14),
                        Flexible(
                          child: ElevatedButton.icon(
                            onPressed: () {
                              _activeCallTimer?.cancel();
                              _activeModalCallSub?.cancel();
                              unawaited(WebRtcVoiceCallService.instance.hangUp());
                              SupabaseService.sendTripCallSignal(
                                callerRole: 'driver',
                                callerName: widget.driverName,
                                callerPhone: _resolvedDriverPhone,
                                state: 'ended',
                                rideId: widget.rideId,
                              );
                              Navigator.of(ctx, rootNavigator: true).pop();
                            },
                            style: ElevatedButton.styleFrom(
                              backgroundColor: AppTheme.cancelRed,
                              foregroundColor: Colors.white,
                              minimumSize: const Size(0, 48),
                            ),
                            icon: const Icon(Icons.call_end_rounded),
                            label: const Text('End Call'),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextButton.icon(
                    onPressed: () async {
                      _activeCallTimer?.cancel();
                      _activeModalCallSub?.cancel();
                      await WebRtcVoiceCallService.instance.hangUp();
                      if (!ctx.mounted) return;
                      Navigator.of(ctx, rootNavigator: true).pop();
                      if (_resolvedPassengerPhone.isEmpty) {
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Passenger phone number is unavailable.'),
                              backgroundColor: AppTheme.cancelRed,
                            ),
                          );
                        }
                        return;
                      }
                      await SupabaseService.launchCellularPhoneCall(_resolvedPassengerPhone);
                    },
                    icon: const Icon(Icons.phone_forwarded_rounded, size: 16, color: Colors.white70),
                    label: const Text(
                      'No Wi-Fi/Data? Switch to Mobile Phone Call',
                      style: TextStyle(color: Colors.white70, fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    ).whenComplete(() {
      _activeCallTimer?.cancel();
      _activeModalCallSub?.cancel();
      unawaited(WebRtcVoiceCallService.instance.hangUp());
      _isCallDialogOpen = false;
    });
  }

  void _openPassengerCallModal() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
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
              const SizedBox(height: 20),
              Container(
                width: 76,
                height: 76,
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  color: Color(0xFF4F46E5),
                ),
                child: Center(
                  child: Text(
                    _passengerInitials,
                    style: const TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                widget.passengerName,
                style: const TextStyle(
                  color: AppTheme.primarySlate,
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _resolvedPassengerPhone.isNotEmpty
                    ? '$_resolvedPassengerPhone • Direct Phone Call'
                    : 'Phone number unavailable',
                style: TextStyle(color: Colors.grey.shade600, fontSize: 13),
              ),
              const SizedBox(height: 24),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.pop(ctx),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppTheme.primarySlate,
                        side: BorderSide(color: Colors.grey.shade300),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(30),
                        ),
                        minimumSize: const Size.fromHeight(50),
                      ),
                      child: const Text('Cancel'),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: () {
                        Navigator.pop(ctx);
                        _startPassengerCall();
                      },
                      icon: const Icon(Icons.call_rounded, size: 20),
                      label: const Text('Voice Call'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppTheme.accentEmerald,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(30),
                        ),
                        minimumSize: const Size.fromHeight(50),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openPassengerChatModal() {
    setState(() {
      _unreadChatCount = 0;
      _isChatSheetOpen = true;
    });
    final TextEditingController textCtrl = TextEditingController();

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (context, setModalState) {
          return Padding(
            padding: EdgeInsets.only(
              bottom: MediaQuery.of(ctx).viewInsets.bottom,
            ),
            child: Container(
              height: 480,
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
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
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            Container(
                              width: 40,
                              height: 40,
                              decoration: const BoxDecoration(
                                shape: BoxShape.circle,
                                color: Color(0xFF4F46E5),
                              ),
                              child: Center(
                                child: Text(
                                  _passengerInitials,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    widget.passengerName,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: AppTheme.primarySlate,
                                      fontWeight: FontWeight.w800,
                                      fontSize: 15,
                                    ),
                                  ),
                                  Text(
                                    'In-Trip Passenger Chat',
                                    style: TextStyle(color: Colors.grey.shade600, fontSize: 11),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        onPressed: () => Navigator.pop(ctx),
                        icon: Icon(Icons.close_rounded, color: Colors.grey.shade700),
                      ),
                    ],
                  ),
                  Divider(color: Colors.grey.shade200, height: 18),
                  // Chat Messages List (Reactive via SupabaseService.tripChatNotifier)
                  Expanded(
                    child: ValueListenableBuilder<List<Map<String, dynamic>>>(
                      valueListenable: SupabaseService.tripChatNotifier,
                      builder: (context, liveMessages, _) {
                        final list = liveMessages.isNotEmpty ? liveMessages : _chatMessages;
                        return ListView.builder(
                          itemCount: list.length,
                          itemBuilder: (context, index) {
                            final msg = list[index];
                            final isDriver = msg['sender'] == 'driver';
                            return Align(
                              alignment: isDriver
                                  ? Alignment.centerRight
                                  : Alignment.centerLeft,
                              child: Container(
                                margin: const EdgeInsets.symmetric(vertical: 4),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: isDriver
                                      ? AppTheme.accentEmerald
                                      : const Color(0xFFF1F5F9),
                                  borderRadius: BorderRadius.circular(18),
                                ),
                                child: Column(
                                  crossAxisAlignment: isDriver
                                      ? CrossAxisAlignment.end
                                      : CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      (msg['text'] ?? '').toString(),
                                      style: TextStyle(
                                        color: isDriver ? Colors.white : AppTheme.primarySlate,
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      (msg['time'] ?? '').toString(),
                                      style: TextStyle(
                                        color: isDriver ? Colors.white70 : Colors.grey.shade500,
                                        fontSize: 10,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        );
                      },
                    ),
                  ),
                  // Ilokano Quick Canned Replies
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _buildQuickReplyChip(
                          'Dadditoyakon!',
                          onTap: () {
                            SupabaseService.sendTripChatMessage(
                              senderRole: 'driver',
                              senderName: widget.driverName,
                              text: 'Dadditoyakon dita pickup terminal! (I am here!)',
                              rideId: widget.rideId,
                            );
                            setModalState(() {});
                          },
                        ),
                        _buildQuickReplyChip(
                          'On the way 🛺',
                          onTap: () {
                            SupabaseService.sendTripChatMessage(
                              senderRole: 'driver',
                              senderName: widget.driverName,
                              text: 'On the way na po ako dita location niyo.',
                              rideId: widget.rideId,
                            );
                            setModalState(() {});
                          },
                        ),
                        _buildQuickReplyChip(
                          'Waiting at gate',
                          onTap: () {
                            SupabaseService.sendTripChatMessage(
                              senderRole: 'driver',
                              senderName: widget.driverName,
                              text: 'Naka-park po ako near main gate.',
                              rideId: widget.rideId,
                            );
                            setModalState(() {});
                          },
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                  // Input Bar
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: textCtrl,
                          style: const TextStyle(color: AppTheme.primarySlate, fontSize: 14),
                          decoration: InputDecoration(
                            hintText: 'Reply to passenger...',
                            hintStyle: TextStyle(color: Colors.grey.shade400),
                            filled: true,
                            fillColor: const Color(0xFFF8FAFC),
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 12,
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(30),
                              borderSide: BorderSide(color: Colors.grey.shade300),
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(30),
                              borderSide: BorderSide(color: Colors.grey.shade300),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton(
                        onPressed: () {
                          final txt = textCtrl.text.trim();
                          if (txt.isNotEmpty) {
                            SupabaseService.sendTripChatMessage(
                              senderRole: 'driver',
                              senderName: widget.driverName,
                              text: txt,
                              rideId: widget.rideId,
                            );
                            setModalState(() {});
                            textCtrl.clear();
                          }
                        },
                        icon: const Icon(
                          Icons.send_rounded,
                          color: AppTheme.accentEmerald,
                          size: 26,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    ).whenComplete(() {
      if (mounted) {
        setState(() {
          _isChatSheetOpen = false;
          _unreadChatCount = 0;
        });
      } else {
        _isChatSheetOpen = false;
      }
    });
  }

  Widget _buildQuickReplyChip(String text, {required VoidCallback onTap}) {
    return Padding(
      padding: const EdgeInsets.only(right: 8, bottom: 6),
      child: ActionChip(
        label: Text(text, style: const TextStyle(fontSize: 11.5, color: AppTheme.primarySlate, fontWeight: FontWeight.w600)),
        backgroundColor: const Color(0xFFF1F5F9),
        side: BorderSide(color: Colors.grey.shade300),
        onPressed: onTap,
        padding: const EdgeInsets.symmetric(horizontal: 4),
      ),
    );
  }

  void _showFareSettlementModal() {
    showModalBottomSheet(
      context: context,
      isDismissible: false,
      enableDrag: false,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(32)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (context, setModalState) {
          return SafeArea(
            child: SingleChildScrollView(
              physics: const BouncingScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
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
                  const SizedBox(height: 12),
                  // Green Circle Success Checkmark
                  Container(
                    width: 56,
                    height: 56,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: AppTheme.accentEmeraldLight,
                      border: Border.all(color: AppTheme.accentEmerald, width: 2.2),
                    ),
                    child: const Icon(
                      Icons.check_rounded,
                      color: AppTheme.accentEmerald,
                      size: 34,
                    ),
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    'Trip Completed!',
                    style: TextStyle(
                      color: AppTheme.primarySlate,
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'Arrived at ${widget.dropoffPoint.name}',
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: Colors.grey.shade600, fontSize: 12.5),
                  ),
                  const SizedBox(height: 12),

                  // Amount to Collect Card (Clean Light High-Contrast Card)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: Colors.grey.shade200),
                    ),
                    child: Column(
                      children: [
                        Text(
                          'TOTAL FARE TO COLLECT',
                          style: TextStyle(
                            color: Colors.grey.shade600,
                            fontWeight: FontWeight.w700,
                            fontSize: 11,
                            letterSpacing: 0.8,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '₱${widget.discountedFare.toStringAsFixed(2)}',
                          style: const TextStyle(
                            color: AppTheme.primarySlate,
                            fontSize: 30,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Divider(color: Colors.grey.shade200, height: 1),
                        const SizedBox(height: 8),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              'Base Fare (First 1 km)',
                              style: TextStyle(color: Colors.grey.shade600, fontSize: 12),
                            ),
                            Text(
                              '₱${widget.regularFare.toStringAsFixed(2)}',
                              style: const TextStyle(color: AppTheme.primarySlate, fontSize: 12.5, fontWeight: FontWeight.w600),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Text(
                              'Municipal Ordinance Discount (Flat ₱5.00)',
                              style: TextStyle(color: AppTheme.accentEmerald, fontSize: 12),
                            ),
                            Text(
                              '- ₱${(widget.regularFare - widget.discountedFare).toStringAsFixed(2)}',
                              style: const TextStyle(
                                color: AppTheme.accentEmerald,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),

                  // TODA Terminal Re-entry Information Card
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(top: 10),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEF3C7),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: const Color(0xFFFDE68A)),
                    ),
                    child: Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(7),
                          decoration: BoxDecoration(
                            color: Colors.amber.withValues(alpha: 0.25),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const Icon(Icons.pin_drop_rounded, color: Color(0xFFB45309), size: 18),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'RETURN TODA PILA STATION',
                                style: TextStyle(
                                  color: Color(0xFF92400E),
                                  fontSize: 10,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Builder(
                                builder: (_) {
                                  final term = _getReturnTerminal();
                                  final distKm = LocationService.calculateDistanceInKm(
                                    widget.dropoffPoint.latitude,
                                    widget.dropoffPoint.longitude,
                                    term.centerPoint.latitude,
                                    term.centerPoint.longitude,
                                  );
                                  return Text(
                                    '${term.name} (${distKm.toStringAsFixed(2)} km)',
                                    style: const TextStyle(
                                      color: Color(0xFF78350F),
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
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

                  const SizedBox(height: 10),
                  // Cash Received Checkbox
                  InkWell(
                    onTap: () {
                      setModalState(() {
                        _cashReceived = !_cashReceived;
                      });
                    },
                    borderRadius: BorderRadius.circular(12),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(
                        children: [
                          Icon(
                            _cashReceived
                                ? Icons.check_box_rounded
                                : Icons.check_box_outline_blank_rounded,
                            color: AppTheme.accentEmerald,
                            size: 22,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'I have collected ₱${widget.discountedFare.toStringAsFixed(2)} cash payment from passenger',
                              style: const TextStyle(color: AppTheme.primarySlate, fontSize: 12, fontWeight: FontWeight.w600),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                  const SizedBox(height: 14),
                  // Action 1: Confirm & Route to TODA Pila
                  SizedBox(
                    width: double.infinity,
                    height: 50,
                    child: ElevatedButton.icon(
                      onPressed: () {
                        // Immediately close sheet so UI transitions with zero latency
                        Navigator.pop(ctx);
                        _recordCompletedTrip();
                        _startReturnToPilaRoute();
                      },
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppTheme.accentEmerald,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(30),
                        ),
                      ),
                      icon: const Icon(Icons.turn_right_rounded, size: 20),
                      label: const Text(
                        'CONFIRM & ROUTE TO TODA PILA',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.3,
                        ),
                      ),
                    ),
                  ),

                  const SizedBox(height: 10),

                  // Action 2: Finish Trip Only (Take a Break / Go Offline)
                  SizedBox(
                    width: double.infinity,
                    height: 46,
                    child: OutlinedButton(
                      onPressed: () async {
                        await _recordCompletedTrip();
                        if (context.mounted) {
                          Navigator.pop(ctx);
                          Navigator.pop(context, false);
                                                  }
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppTheme.primarySlate,
                        side: BorderSide(color: Colors.grey.shade300, width: 1.5),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(30),
                        ),
                      ),
                      child: const Text(
                        'FINISH TRIP ONLY (TAKE A BREAK / OFFLINE)',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  bool _hasArrivedAtPila = false;
  bool _tripRecorded = false;

  Future<void> _recordCompletedTrip() async {
    if (_tripRecorded) return;
    _tripRecorded = true;
    try {
      await DriverStatsService.recordTrip(
        fare: widget.discountedFare,
        passengerName: widget.passengerName,
        route: '${widget.pickupPoint.name} ➔ ${widget.dropoffPoint.name}',
        isCash: true,
      );
    } catch (_) {}

    try {
      final saved = await SupabaseService.recordCompletedTrip(
        driverName: widget.driverName,
        fare: widget.discountedFare,
        distanceKm: widget.distanceKm,
        passengerName: widget.passengerName,
        paymentMethod: 'Cash (Pay Driver Directly)',
        destination: widget.dropoffPoint.name,
        dropoffLat: widget.dropoffPoint.latitude,
        dropoffLng: widget.dropoffPoint.longitude,
        expectedFare: widget.discountedFare,
      );
      if (!saved && mounted && SupabaseService.lastWriteError != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Trip saved locally; cloud sync will retry when online.'),
            backgroundColor: Color(0xFFB45309),
          ),
        );
      }
    } catch (_) {}

    try {
      await SystemNotificationService.showTripCompletedNotification(
        fareAmount: widget.discountedFare,
        paymentMethod: 'Cash',
      );
    } catch (_) {}
  }

  TodaTerminal _getReturnTerminal() {
    if (_returnTerminal != null) return _returnTerminal!;

    // Find nearest terminal from dropoff
    final nearest = TodaQueueService.findNearestTerminal(
      widget.dropoffPoint.latitude,
      widget.dropoffPoint.longitude,
    );

    // If nearest is more than 150m away, route to it
    if (nearest.distanceMeters > 150.0) {
      _returnTerminal = nearest.terminal;
      return nearest.terminal;
    }

    if (TodaQueueService.laoagTerminals.isEmpty) {
      _returnTerminal = nearest.terminal;
      return nearest.terminal;
    }
    // Otherwise, dropoff is at/near that terminal (e.g., MMSU Campus).
    // In Laoag paratransit, the tricycle returns to its mother station (Central Terminal / Pickup Origin):
    final homeTerminal = TodaQueueService.laoagTerminals.firstWhere(
      (t) => t.id == 'term_01',
      orElse: () => TodaQueueService.laoagTerminals.first,
    );
    _returnTerminal = homeTerminal;
    return homeTerminal;
  }

  void _startReturnToPilaRoute() async {
    final targetTerminal = _getReturnTerminal();

    setState(() {
      _currentStage = DriverTripStage.returningToPila;
      _returnTerminal = targetTerminal;
      _isAutoFollowLocked = true;
    });

    final origin = LocationPoint(
      latitude: _currentDriverLocation.latitude,
      longitude: _currentDriverLocation.longitude,
      name: 'Current Driver Location',
    );
    final destination = LocationPoint(
      latitude: targetTerminal.centerPoint.latitude,
      longitude: targetTerminal.centerPoint.longitude,
      name: targetTerminal.name,
    );

    final midLng = (origin.longitude + destination.longitude) / 2;
    final fallbackPoints = [
      origin.latLng,
      LatLng(origin.latitude, midLng),
      LatLng(destination.latitude, midLng),
      destination.latLng,
    ];

    setState(() {
      _currentRoutePolyline = fallbackPoints;
      _currentPolylineIndex = 0;
    });

    _mapController.move(_currentDriverLocation, _navigationZoom);

    try {
      final routeRes = await LocationService.fetchRoadRoute(origin, destination);
      if (mounted && routeRes.polylinePoints.length >= 2) {
        setState(() {
          _currentRoutePolyline = routeRes.polylinePoints;
          _currentPolylineIndex = 0;
        });
      }
    } catch (_) {}
  }

  void _onArrivedAtPila(TodaTerminal terminal, double distMeters) async {
    final int assignedRank = TodaQueueService.enqueueDriverAtTail(
      terminal.id,
      widget.driverName,
      DriverStatsService.bodyNumber,
    );
    setState(() {
      _currentDriverLocation = terminal.centerPoint.latLng;
      _currentPolylineIndex = max(0, _currentRoutePolyline.length - 1);
    });

    if (assignedRank == 1) {
      SystemNotificationService.showRankOneNotification(
        terminalName: terminal.name,
      );
    } else {
      SystemNotificationService.showQueuedInPilaNotification(
        rank: assignedRank,
        terminalName: terminal.name,
      );
    }

    if (!mounted) return;
    bool viewedQueue = false;

    await showModalBottomSheet(
      context: context,
      isDismissible: true,
      enableDrag: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Container(
        padding: const EdgeInsets.fromLTRB(24, 20, 24, 28),
        decoration: const BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
          boxShadow: [
            BoxShadow(color: Colors.black26, blurRadius: 20, offset: Offset(0, -6)),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 44,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.grey.shade300,
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            const SizedBox(height: 18),
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: const Color(0xFFF0FDF4),
                border: Border.all(color: AppTheme.accentEmerald, width: 2.5),
              ),
              child: const Icon(Icons.verified_rounded, color: AppTheme.accentEmerald, size: 36),
            ),
            const SizedBox(height: 14),
            const Text(
              'Queued in Digital Pila!',
              style: TextStyle(
                color: AppTheme.primarySlate,
                fontSize: 18.5,
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'You successfully entered the 25m geofence of ${terminal.name}. You have joined at Rank #$assignedRank in the FIFO queue.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.grey.shade600, fontSize: 13, height: 1.4),
            ),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              height: 48,
              child: ElevatedButton.icon(
                onPressed: () {
                  viewedQueue = true;
                  Navigator.pop(ctx);
                },
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppTheme.accentEmerald,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                  elevation: 0,
                ),
                icon: const Icon(Icons.format_list_numbered_rounded, size: 20),
                label: const Text(
                  'VIEW TODA PILA QUEUE',
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14),
                ),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              height: 44,
              child: TextButton(
                onPressed: () {
                  viewedQueue = false;
                  Navigator.pop(ctx);
                },
                child: Text(
                  'RETURN TO DUTY MAP (STANDBY FOR DISPATCH)',
                  style: TextStyle(
                    color: Colors.grey.shade700,
                    fontWeight: FontWeight.w700,
                    fontSize: 12.5,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );

    if (!mounted) return;

    if (viewedQueue) {
      await _showTodaPilaQueueModal(terminal, assignedRank);
    }

    if (mounted) {
      Navigator.pop(context, true);
    }
  }

  Future<void> _showTodaPilaQueueModal(TodaTerminal terminal, int myRank) async {
    final queue = TodaQueueService.getTerminalQueue(terminal.id, driverName: widget.driverName);
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (modalCtx) => SafeArea(
        child: Container(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.75,
          ),
          padding: const EdgeInsets.fromLTRB(22, 16, 22, 24),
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
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          terminal.name,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                            color: AppTheme.primarySlate,
                          ),
                        ),
                        const SizedBox(height: 2),
                        const Text(
                          'Live FIFO Dispatch Order & Queued Units',
                          style: TextStyle(color: Colors.grey, fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEF3C7),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: const Color(0xFFFDE68A)),
                    ),
                    child: Text(
                      'YOU: RANK #$myRank',
                      style: const TextStyle(
                        color: Color(0xFFB45309),
                        fontWeight: FontWeight.w900,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: queue.map((unit) {
                    return _buildPilaQueueItem(
                      rank: unit.rank,
                      body: unit.bodyNumber,
                      name: unit.isCurrentDriver ? '${widget.driverName} (YOU)' : unit.driverName,
                      status: unit.status,
                      isMe: unit.isCurrentDriver,
                    );
                  }).toList(),
                ),
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                height: 48,
                child: ElevatedButton(
                  onPressed: () {
                    Navigator.pop(modalCtx);
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.accentEmerald,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  ),
                  child: const Text('BACK TO DUTY MAP (STANDBY FOR DISPATCH)', style: TextStyle(fontWeight: FontWeight.w800)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPilaQueueItem({
    required int rank,
    required String body,
    required String name,
    required String status,
    required bool isMe,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: isMe ? const Color(0xFFF0FDF4) : Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isMe ? AppTheme.accentEmerald : Colors.grey.shade200,
          width: isMe ? 1.5 : 1.0,
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: isMe ? AppTheme.accentEmerald : (rank == 1 ? const Color(0xFFF59E0B) : Colors.grey.shade200),
            ),
            child: Center(
              child: Text(
                '#$rank',
                style: TextStyle(
                  fontWeight: FontWeight.w900,
                  fontSize: 12,
                  color: (isMe || rank == 1) ? Colors.white : Colors.black87,
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      name,
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 13.5,
                        color: isMe ? AppTheme.accentEmerald : AppTheme.primarySlate,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.grey.shade100,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        body,
                        style: TextStyle(color: Colors.grey.shade700, fontSize: 10.5, fontWeight: FontWeight.w700),
                      ),
                    ),
                  ],
                ),
                Text(
                  status,
                  style: TextStyle(
                    color: isMe ? const Color(0xFF059669) : Colors.grey.shade600,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _confirmEmergencyExit() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Colors.amber, size: 26),
            SizedBox(width: 10),
            Text(
              'Cancel Active Dispatch?',
              style: TextStyle(color: AppTheme.primarySlate, fontSize: 17, fontWeight: FontWeight.w800),
            ),
          ],
        ),
        content: Text(
          'Canceling an accepted ride will re-route the passenger to TODA Rank #2 driver and may affect your completion rate.',
          style: TextStyle(color: Colors.grey.shade700, fontSize: 13.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text('Keep Driving', style: TextStyle(color: Colors.grey.shade700)),
          ),
          ElevatedButton(
            onPressed: () {
              _gpsSub?.cancel();
              _telemetryTimer?.cancel();
              SupabaseService.broadcastTripStageUpdate(
                stage: 'canceled_by_driver',
                rideId: widget.rideId,
                driverName: widget.driverName,
                reason: 'Driver canceled active dispatch',
              );
              Navigator.pop(ctx);
              Navigator.pop(context);
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red.shade700,
              foregroundColor: Colors.white,
            ),
            child: const Text('Cancel Dispatch'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      body: Stack(
        children: [
          // 1. Full-Bleed Map Canvas with Street Route
          Positioned.fill(
            bottom: 0,
            child: FlutterMap(
              mapController: _mapController,
              options: MapOptions(
                initialCenter: _currentDriverLocation,
                initialZoom: _navigationZoom,
                onPositionChanged: (pos, hasGesture) {
                  if (hasGesture && _isAutoFollowLocked) {
                    setState(() {
                      _isAutoFollowLocked = false;
                    });
                    _autoFollowResumeTimer?.cancel();
                    _autoFollowResumeTimer = Timer(const Duration(seconds: 4), () {
                      if (mounted) {
                        setState(() {
                          _isAutoFollowLocked = true;
                        });
                        _mapController.move(_currentDriverLocation, _navigationZoom);
                      }
                    });
                  }
                },
              ),
              children: [
                TileLayer(
                  urlTemplate: 'https://mt1.google.com/vt/lyrs=m&x={x}&y={y}&z={z}',
                  userAgentPackageName: 'ph.laoag.pasadanorte',
                  tileProvider: ResilientCachedTileProvider.instance,
                  reset: ResilientCachedTileProvider.resetStream,
                  panBuffer: 0,
                  evictErrorTileStrategy: EvictErrorTileStrategy.notVisible,
                ),
                // Route Polylines: Traversed Trail Left Behind + Active Ahead Green Route
                PolylineLayer(
                  polylines: [
                    // 1. Traversed segment left behind (subtle blue-grey route trail)
                    if (_traversedPolyline.length >= 2) ...[
                      Polyline(
                        points: _traversedPolyline,
                        strokeWidth: 6.0,
                        color: Colors.blueGrey.shade200.withValues(alpha: 0.45),
                      ),
                      Polyline(
                        points: _traversedPolyline,
                        strokeWidth: 4.0,
                        color: Colors.blueGrey.shade400.withValues(alpha: 0.75),
                      ),
                    ],
                    // 2. Active remaining road route ahead of vehicle (vibrant emerald green)
                    if (_remainingPolyline.length >= 2) ...[
                      Polyline(
                        points: _remainingPolyline,
                        strokeWidth: 9.0,
                        color: (_isOffRoute ? Colors.amber.shade700 : AppTheme.accentEmerald).withValues(alpha: 0.35),
                      ),
                      Polyline(
                        points: _remainingPolyline,
                        strokeWidth: 5.5,
                        color: _isOffRoute ? Colors.amber.shade700 : AppTheme.accentEmerald,
                      ),
                    ],
                  ],
                ),
                MarkerLayer(
                  markers: [
                    // Pickup Marker: only visible while driver is en route or waiting at pickup.
                    // Removed once passenger has boarded the tricycle.
                    if (_currentStage == DriverTripStage.enRouteToPickup ||
                        _currentStage == DriverTripStage.arrivedAtPickup) ...[
                      Marker(
                        point: widget.pickupPoint.latLng,
                        width: 52,
                        height: 52,
                        child: Container(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: const Color(0xFF064E3B),
                            border: Border.all(color: AppTheme.accentEmerald, width: 3),
                          ),
                          child: const Icon(
                            Icons.person_pin_circle_rounded,
                            color: Colors.white,
                            size: 30,
                          ),
                        ),
                      ),
                    ],
                    if (_currentStage != DriverTripStage.returningToPila) ...[
                      // Dropoff Marker
                      Marker(
                        point: widget.dropoffPoint.latLng,
                        width: 52,
                        height: 52,
                        child: Container(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: Colors.red.shade900,
                            border: Border.all(color: Colors.redAccent, width: 3),
                          ),
                          child: const Icon(
                            Icons.location_on_rounded,
                            color: Colors.white,
                            size: 30,
                          ),
                        ),
                      ),
                    ] else if (_returnTerminal != null) ...[
                      // Return TODA Terminal Marker
                      Marker(
                        point: _returnTerminal!.centerPoint.latLng,
                        width: 58,
                        height: 58,
                        child: Container(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: const Color(0xFF064E3B),
                            border: Border.all(color: Colors.amber, width: 3),
                            boxShadow: const [
                              BoxShadow(color: Colors.black38, blurRadius: 8, offset: Offset(0, 3)),
                            ],
                          ),
                          child: const Center(
                            child: Icon(Icons.storefront_rounded, color: Colors.white, size: 28),
                          ),
                        ),
                      ),
                    ],
                    // Driver Photo Marker with Verified TODA Badge & Amber Ring
                    Marker(
                      point: _currentDriverLocation,
                      width: 64,
                      height: 64,
                      child: _buildDriverPhotoMarker(),
                    ),
                  ],
                ),
              ],
            ),
          ),

          // 2. Top Floating Route Card (Passenger Clean White Architecture)
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: Colors.grey.shade200),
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
                        // Point A Row (Pickup or Current Dropoff)
                        Row(
                          children: [
                            Container(
                              width: 14,
                              height: 14,
                              decoration: const BoxDecoration(
                                shape: BoxShape.circle,
                                color: AppTheme.accentEmerald,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    _currentStage == DriverTripStage.returningToPila
                                        ? widget.dropoffPoint.name
                                        : widget.pickupPoint.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: AppTheme.primarySlate,
                                      fontSize: 14,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  Text(
                                    _currentStage == DriverTripStage.returningToPila
                                        ? 'Trip Completed • Originating Return'
                                        : 'Pickup Location',
                                    style: TextStyle(color: Colors.grey.shade600, fontSize: 11),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        // Dotted Line
                        Padding(
                          padding: const EdgeInsets.only(left: 6.0),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Container(
                              width: 2,
                              height: 14,
                              color: Colors.grey.shade300,
                            ),
                          ),
                        ),
                        // Point B Row (Dropoff or Return TODA Terminal)
                        Row(
                          children: [
                            Container(
                              width: 14,
                              height: 14,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: _currentStage == DriverTripStage.returningToPila
                                    ? const Color(0xFFF59E0B)
                                    : const Color(0xFFEF4444),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    _currentStage == DriverTripStage.returningToPila
                                        ? (_returnTerminal?.name ?? 'Laoag Central TODA Terminal')
                                        : widget.dropoffPoint.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: AppTheme.primarySlate,
                                      fontSize: 14,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  Text(
                                    _currentStage == DriverTripStage.returningToPila
                                        ? 'Official TODA Terminal • Auto-queuing Geofence (25m)'
                                        : 'Dropoff • ${widget.distanceKm.toStringAsFixed(2)} km',
                                    style: TextStyle(color: Colors.grey.shade600, fontSize: 11),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 8),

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

                  // Floating Quick Controls (Top Bar)
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          // Exit / Cancel Button
                          _buildFloatingCircleBtn(
                            icon: Icons.close_rounded,
                            color: AppTheme.primarySlate,
                            onTap: _confirmEmergencyExit,
                          ),
                          const SizedBox(width: 8),
                          // SOS Emergency Panic Button
                          _buildFloatingCircleBtn(
                            icon: Icons.emergency_rounded,
                            color: Colors.red.shade600,
                            onTap: _triggerSosEmergency,
                          ),
                        ],
                      ),
                      Row(
                        children: [
                          // External Navigation (Google Maps Turn-by-Turn)
                          _buildFloatingCircleBtn(
                            icon: Icons.navigation_rounded,
                            color: const Color(0xFF2563EB),
                            onTap: _launchExternalNavigation,
                          ),
                          const SizedBox(width: 8),
                          // Turn-by-Turn Voice Toggle
                          _buildFloatingCircleBtn(
                            icon: _isTurnByTurnVoiceMuted
                                ? Icons.volume_off_rounded
                                : Icons.volume_up_rounded,
                            color: _isTurnByTurnVoiceMuted ? Colors.grey.shade400 : const Color(0xFFD97706),
                            onTap: () {
                              setState(() {
                                _isTurnByTurnVoiceMuted = !_isTurnByTurnVoiceMuted;
                              });
                            },
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),

          // 3. Bottom Driver Active Trip Sheet & Floating Bottom-Right GPS FAB (Image 6)
          Align(
            alignment: Alignment.bottomCenter,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                // Floating Bottom-Right GPS Recenter Button (Image 6)
                Padding(
                  padding: const EdgeInsets.only(right: 16.0, bottom: 12.0),
                  child: _buildGpsRecenterFab(),
                ),

                // Bottom Driver Active Trip Sheet (Swipeable: Image 1 <-> Image 2 & 3)
                _buildBottomActiveTripSheet(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _getStageTitle() {
    switch (_currentStage) {
      case DriverTripStage.enRouteToPickup:
        return 'En Route to Pickup';
      case DriverTripStage.arrivedAtPickup:
        return 'Arrived at Pickup';
      case DriverTripStage.inTransitToDropoff:
        return 'En Route to Destination';
      case DriverTripStage.tripCompleted:
        return 'Arrived at Destination';
      case DriverTripStage.returningToPila:
        return 'Returning to TODA Pila';
    }
  }

  String _getStageSubtitle() {
    switch (_currentStage) {
      case DriverTripStage.enRouteToPickup:
        return 'Arriving in ~2 mins • 450m from rider';
      case DriverTripStage.arrivedAtPickup:
        return 'Waiting for ${widget.passengerName} to board';
      case DriverTripStage.inTransitToDropoff:
        return 'Heading to ${widget.dropoffPoint.name} • ${widget.distanceKm.toStringAsFixed(2)} km';
      case DriverTripStage.tripCompleted:
        return 'Prepare to collect cash payment';
      case DriverTripStage.returningToPila:
        return 'Navigating to ${_returnTerminal?.name ?? "Central TODA"} • Auto-queuing in 25m';
    }
  }

  String _getSliderLabel() {
    switch (_currentStage) {
      case DriverTripStage.enRouteToPickup:
        return 'SLIDE WHEN ARRIVED AT PICKUP';
      case DriverTripStage.arrivedAtPickup:
        return 'SLIDE TO START TRIP';
      case DriverTripStage.inTransitToDropoff:
        return 'SLIDE TO COMPLETE TRIP';
      case DriverTripStage.tripCompleted:
        return 'TRIP COMPLETED';
      case DriverTripStage.returningToPila:
        return 'EN ROUTE TO TODA PILA';
    }
  }

  Widget _buildDriverPhotoMarker() {
    final photoUrl = (widget.driverPhotoUrl ?? '').trim();
    Widget buildFallbackInitials() => Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              colors: [Color(0xFF0F766E), Color(0xFF065F46)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          child: Center(
            child: Text(
              widget.driverName.isNotEmpty
                  ? widget.driverName[0].toUpperCase()
                  : 'D',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 22,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
        );

    return SizedBox(
      width: 64,
      height: 64,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          // Driver Avatar Container with Amber Border and Elevation Shadow
          Container(
            width: 58,
            height: 58,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.white,
              border: Border.all(color: const Color(0xFFF59E0B), width: 3.2),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.28),
                  blurRadius: 8,
                  offset: const Offset(0, 3),
                ),
                BoxShadow(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.35),
                  blurRadius: 10,
                  spreadRadius: 1.5,
                ),
              ],
            ),
            child: ClipOval(
              child: photoUrl.isEmpty
                  ? buildFallbackInitials()
                  : Image.network(
                      photoUrl,
                      fit: BoxFit.cover,
                      width: 52,
                      height: 52,
                      errorBuilder: (context, error, stackTrace) =>
                          buildFallbackInitials(),
                      loadingBuilder: (context, child, loadingProgress) {
                  if (loadingProgress == null) return child;
                  return Container(
                    color: AppTheme.primarySlate,
                    child: const Center(
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.amber,
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          // Verified TODA Driver Badge (Bottom Right)
          Positioned(
            right: 0,
            bottom: 0,
            child: Container(
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: const Color(0xFF064E3B),
                border: Border.all(color: Colors.white, width: 2),
                boxShadow: const [
                  BoxShadow(color: Colors.black26, blurRadius: 4),
                ],
              ),
              child: const Icon(
                Icons.verified_rounded,
                color: AppTheme.accentEmerald,
                size: 13,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGpsRecenterFab() {
    return Material(
      color: Colors.white,
      shape: const CircleBorder(),
      elevation: 5,
      shadowColor: Colors.black26,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: () {
          _autoFollowResumeTimer?.cancel();
          setState(() => _isAutoFollowLocked = true);
          _mapController.move(_currentDriverLocation, _navigationZoom);
                  },
        child: const Padding(
          padding: EdgeInsets.all(12.0),
          child: Icon(
            Icons.my_location_rounded,
            color: AppTheme.accentEmerald,
            size: 24,
          ),
        ),
      ),
    );
  }

  Widget _buildBottomActiveTripSheet() {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onVerticalDragUpdate: (details) {
        if (details.primaryDelta != null) {
          if (details.primaryDelta! > 7 && _isSheetExpanded) {
            setState(() => _isSheetExpanded = false);
          } else if (details.primaryDelta! < -7 && !_isSheetExpanded) {
            setState(() => _isSheetExpanded = true);
          }
        }
      },
      onVerticalDragEnd: (details) {
        if (details.primaryVelocity != null) {
          if (details.primaryVelocity! > 80 && _isSheetExpanded) {
            setState(() => _isSheetExpanded = false);
          } else if (details.primaryVelocity! < -80 && !_isSheetExpanded) {
            setState(() => _isSheetExpanded = true);
          }
        }
      },
      child: AnimatedSize(
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeInOutCubic,
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(30)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.10),
                blurRadius: 20,
                offset: const Offset(0, -6),
              ),
            ],
          ),
          child: SafeArea(
            top: false,
            child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Drag Handle with tap toggle
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  setState(() => _isSheetExpanded = !_isSheetExpanded);
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Center(
                    child: Container(
                      width: 40,
                      height: 4.5,
                      decoration: BoxDecoration(
                        color: Colors.grey.shade300,
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                  ),
                ),
              ),

              if (_currentStage == DriverTripStage.returningToPila) ...[
                if (_isSheetExpanded) ...[
                  const SizedBox(height: 10),
                  _buildStageHeaderRow(),
                  Divider(color: Colors.grey.shade200, height: 20),
                  _buildReturnToPilaCard(),
                ] else ...[
                  const SizedBox(height: 8),
                  _buildCompactReturnToPila(),
                ],
              ] else ...[
                // When expanded: Shows Image 1 (Full card with header, divider, passenger profile, upfront fare, slider)
                if (_isSheetExpanded) ...[
                  const SizedBox(height: 10),
                  _buildStageHeaderRow(),
                  Divider(color: Colors.grey.shade200, height: 20),
                ],

                // Image 2: Passenger Profile Row (Avatar, Name, Rating/Tag, and Chat/Call if not yet picked up)
                const SizedBox(height: 8),
                _buildPassengerProfileRow(),

                // When expanded: Shows upfront fare & discount card
                if (_isSheetExpanded) ...[
                  const SizedBox(height: 14),
                  _buildUpfrontFareCard(),
                ],

                // Image 3: Slide to Confirm Widget
                const SizedBox(height: 14),
                _SlideToConfirmWidget(
                  text: _getSliderLabel(),
                  onConfirmed: _onSlideActionTriggered,
                ),
              ],
            ],
          ),
          ),
        ),
      ),
    );
  }

  Widget _buildStageHeaderRow() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          header: true,
          child: Text(
            _getStageTitle(),
            style: const TextStyle(
              color: AppTheme.primarySlate,
              fontSize: 18,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.2,
            ),
          ),
        ),
        const SizedBox(height: 2),
        Text(
          _getStageSubtitle(),
          style: TextStyle(color: Colors.grey.shade700, fontSize: 12.5),
        ),
      ],
    );
  }

  Widget _buildPassengerProfileRow() {
    final bool showCallAndChat = _currentStage == DriverTripStage.enRouteToPickup ||
        _currentStage == DriverTripStage.arrivedAtPickup;

    return Row(
      children: [
        // Avatar
        Container(
          width: 48,
          height: 48,
          decoration: const BoxDecoration(
            shape: BoxShape.circle,
            color: Color(0xFFE0E7FF),
          ),
          child: Center(
            child: Text(
              _passengerInitials,
              style: const TextStyle(
                color: Color(0xFF4338CA),
                fontWeight: FontWeight.w800,
                fontSize: 17,
              ),
            ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.passengerName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: AppTheme.primarySlate,
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 2),
              Row(
                children: [
                  const Icon(Icons.star_rounded, color: Color(0xFFFBBF24), size: 16),
                  const SizedBox(width: 3),
                  Flexible(
                    child: Text(
                      '4.9 • 38 rides in Laoag',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: Colors.grey.shade600, fontSize: 11.5),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: AppTheme.accentEmeraldLight,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  widget.passengerCategory,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: AppTheme.accentEmeraldDark,
                    fontSize: 9.5,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          ),
        ),
        if (showCallAndChat) ...[
          // Outlined Chat Button
          _buildOutlinedCircleBtn(
            icon: Icons.chat_bubble_outline_rounded,
            onTap: _openPassengerChatModal,
            tooltip: 'Chat with passenger',
            semanticLabel: 'Chat with passenger',
            badgeCount: _unreadChatCount,
          ),
          const SizedBox(width: 10),
          // Outlined Call Button
          _buildOutlinedCircleBtn(
            icon: Icons.phone_outlined,
            onTap: _openPassengerCallModal,
            tooltip: 'Call passenger',
            semanticLabel: 'Call passenger',
          ),
        ],
      ],
    );
  }

  Widget _buildUpfrontFareCard() {
    return MergeSemantics(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: const Color(0xFFF8FAFC),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.grey.shade200),
        ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  'Calculated Upfront Fare (${widget.distanceKm.toStringAsFixed(2)} km)',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: Colors.grey.shade700, fontSize: 12),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '₱${widget.discountedFare.toStringAsFixed(2)}',
                style: const TextStyle(
                  color: AppTheme.primarySlate,
                  fontWeight: FontWeight.w800,
                  fontSize: 15,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  'Statutory Student Discount (20%)',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: Colors.grey.shade500, fontSize: 11),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '- ₱${(widget.regularFare - widget.discountedFare).toStringAsFixed(2)}',
                style: const TextStyle(
                  color: AppTheme.accentEmerald,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          Divider(color: Colors.grey.shade200, height: 14),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  'Payment Method',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: Colors.grey.shade700, fontSize: 12),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                widget.paymentMethod,
                style: const TextStyle(
                  color: AppTheme.primarySlate,
                  fontWeight: FontWeight.w800,
                  fontSize: 12.5,
                ),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

  Widget _buildReturnToPilaCard() {
    final term = _returnTerminal ?? _getReturnTerminal();
    final distMeters = LocationService.calculateDistanceInKm(
      _currentDriverLocation.latitude,
      _currentDriverLocation.longitude,
      term.centerPoint.latitude,
      term.centerPoint.longitude,
    ) * 1000.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: const Color(0xFFF0FDF4),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: AppTheme.accentEmerald.withValues(alpha: 0.35)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      color: AppTheme.accentEmerald,
                    ),
                    child: const Icon(Icons.turn_right_rounded, color: Colors.white, size: 22),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          term.name,
                          style: const TextStyle(
                            color: AppTheme.primarySlate,
                            fontSize: 14.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Auto-queues into FIFO line upon entering 25m geofence',
                          style: TextStyle(
                            color: Colors.green.shade800,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.near_me_rounded, color: AppTheme.accentEmerald, size: 16),
                      const SizedBox(width: 6),
                      Text(
                        '${distMeters.toStringAsFixed(0)}m to Geofence',
                        style: const TextStyle(
                          color: AppTheme.primarySlate,
                          fontWeight: FontWeight.w800,
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEF3C7),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0xFFFDE68A)),
                    ),
                    child: const Text(
                      'NOT QUEUED • EN ROUTE',
                      style: TextStyle(
                        color: Color(0xFFB45309),
                        fontSize: 10.5,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        SizedBox(
          width: double.infinity,
          height: 48,
          child: OutlinedButton.icon(
            onPressed: () => Navigator.pop(context, true),
            style: OutlinedButton.styleFrom(
              foregroundColor: AppTheme.primarySlate,
              side: BorderSide(color: Colors.grey.shade300),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
            ),
            icon: const Icon(Icons.map_rounded, size: 18),
            label: const Text(
              'BACK TO DUTY MAP',
              style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildCompactReturnToPila() {
    final term = _returnTerminal ?? _getReturnTerminal();
    return Column(
      children: [
        Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                color: AppTheme.accentEmerald,
              ),
              child: const Icon(Icons.turn_right_rounded, color: Colors.white, size: 18),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Returning to ${term.name}',
                style: const TextStyle(
                  color: AppTheme.primarySlate,
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        SizedBox(
          width: double.infinity,
          height: 44,
          child: OutlinedButton.icon(
            onPressed: () => Navigator.pop(context, true),
            style: OutlinedButton.styleFrom(
              foregroundColor: AppTheme.primarySlate,
              side: BorderSide(color: Colors.grey.shade300),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
            ),
            icon: const Icon(Icons.map_rounded, size: 16),
            label: const Text(
              'BACK TO DUTY MAP',
              style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildFloatingCircleBtn({
    required IconData icon,
    required Color color,
    required VoidCallback onTap,
  }) {
    return Material(
      color: Colors.white,
      shape: const CircleBorder(),
      elevation: 4,
      shadowColor: Colors.black26,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12.0),
          child: Icon(icon, color: color, size: 22),
        ),
      ),
    );
  }

  Widget _buildOutlinedCircleBtn({
    required IconData icon,
    required VoidCallback onTap,
    String? tooltip,
    String? semanticLabel,
    int badgeCount = 0,
  }) {
    return Tooltip(
      message: tooltip ?? semanticLabel ?? '',
      child: Semantics(
        button: true,
        label: semanticLabel ?? tooltip,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(30),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: const Color(0xFFF1F5F9),
                  border: Border.all(
                    color: AppTheme.accentEmerald.withValues(alpha: 0.4),
                    width: 1.5,
                  ),
                ),
                child: Icon(icon, color: AppTheme.accentEmerald, size: 22),
              ),
              if (badgeCount > 0)
                Positioned(
                  right: -2,
                  top: -2,
                  child: Container(
                    key: const Key('driver_chat_unread_badge'),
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
}

// ============================================================================
// PASADANORTE SLIDE-TO-CONFIRM WIDGET
// ============================================================================
class _SlideToConfirmWidget extends StatefulWidget {
  final String text;
  final VoidCallback onConfirmed;

  const _SlideToConfirmWidget({
    required this.text,
    required this.onConfirmed,
  });

  @override
  State<_SlideToConfirmWidget> createState() => _SlideToConfirmWidgetState();
}

class _SlideToConfirmWidgetState extends State<_SlideToConfirmWidget> {
  double _dragPosition = 0.0;
  static const double _thumbWidth = 52.0;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final double maxDrag = constraints.maxWidth - _thumbWidth - 8.0;

        return Semantics(
          button: true,
          label: widget.text,
          hint: 'Slide right or double tap to confirm',
          onTap: widget.onConfirmed,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onDoubleTap: widget.onConfirmed,
            child: Container(
              constraints: const BoxConstraints(minHeight: 56),
              height: 60,
              decoration: BoxDecoration(
                color: AppTheme.accentEmeraldDark,
                borderRadius: BorderRadius.circular(30),
                border: Border.all(
                  color: AppTheme.accentEmerald,
                  width: 1.5,
                ),
                boxShadow: [
                  BoxShadow(
                    color: AppTheme.accentEmeraldDark.withValues(alpha: 0.32),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Stack(
                children: [
                  // Prompt Text
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 50),
                      child: Text(
                        widget.text,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 14.5,
                          fontWeight: FontWeight.w900,
                          letterSpacing: 0.5,
                        ),
                      ),
                    ),
                  ),
                  // Draggable Circle Thumb
                  Positioned(
                    left: 4.0 + _dragPosition,
                    top: 4.0,
                    bottom: 4.0,
                    child: GestureDetector(
                      onHorizontalDragUpdate: (details) {
                        setState(() {
                          _dragPosition = (_dragPosition + details.delta.dx)
                              .clamp(0.0, maxDrag);
                        });
                      },
                      onHorizontalDragEnd: (details) {
                        if (_dragPosition >= maxDrag * 0.75) {
                          // Confirmed!
                          widget.onConfirmed();
                        }
                        // Reset slider
                        setState(() {
                          _dragPosition = 0.0;
                        });
                      },
                      child: Container(
                        width: _thumbWidth,
                        height: _thumbWidth,
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: Colors.white,
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black26,
                              blurRadius: 8,
                              offset: Offset(0, 2),
                            ),
                          ],
                        ),
                        child: const Icon(
                          Icons.arrow_forward_rounded,
                          color: AppTheme.accentEmerald,
                          size: 26,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
