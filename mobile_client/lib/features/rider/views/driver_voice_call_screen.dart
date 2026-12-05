import 'dart:async';
import 'package:flutter/material.dart';
import '../../../core/services/supabase_service.dart';
import '../../../core/theme/app_theme.dart';

class DriverVoiceCallScreen extends StatefulWidget {
  final Map<String, String> driverData;
  final bool isIncoming;
  final String? rideId;

  const DriverVoiceCallScreen({
    super.key,
    required this.driverData,
    this.isIncoming = false,
    this.rideId,
  });

  @override
  State<DriverVoiceCallScreen> createState() => _DriverVoiceCallScreenState();
}

class _DriverVoiceCallScreenState extends State<DriverVoiceCallScreen> {
  Timer? _callTimer;
  StreamSubscription<Map<String, dynamic>>? _callSub;
  int _seconds = 0;
  bool _isConnected = false;
  bool _speakerOn = true;
  bool _micMuted = false;

  bool _matchesRide(Map<String, dynamic> payload) {
    final incoming = (payload['ride_id'] ?? '').toString();
    return incoming.isEmpty ||
        widget.rideId == null ||
        incoming == widget.rideId;
  }

  @override
  void initState() {
    super.initState();
    _callTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_isConnected) {
        setState(() => _seconds++);
      }
    });
    _callSub = SupabaseService.onTripCallSignal.listen((signal) {
      if (!mounted || !_matchesRide(signal)) return;
      final state = (signal['state'] ?? '').toString();
      final callerRole = (signal['caller_role'] ?? '').toString();
      if (state == 'accepted') {
        setState(() => _isConnected = true);
      } else if ((state == 'declined' || state == 'ended') &&
          callerRole == 'driver') {
        _callTimer?.cancel();
        _callSub?.cancel();
        if (Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
      }
    });
  }

  @override
  void dispose() {
    _callTimer?.cancel();
    _callSub?.cancel();
    super.dispose();
  }

  String _formatDuration(int totalSec) {
    final mins = (totalSec ~/ 60).toString().padLeft(2, '0');
    final secs = (totalSec % 60).toString().padLeft(2, '0');
    return '$mins:$secs mins';
  }

  @override
  Widget build(BuildContext context) {
    final String statusText = _isConnected
        ? '${_formatDuration(_seconds)} • Connected via Wi-Fi / Data'
        : widget.isIncoming
            ? 'Incoming Wi-Fi / Data Call...'
            : 'Calling ${widget.driverData['name']}... • Ringing via Wi-Fi / Data';

    return Scaffold(
      body: Container(
        width: double.infinity,
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            colors: [
              Color(0xFF38EF7D),
              Color(0xFF11998E),
              Color(0xFF1E3C72),
            ],
            begin: Alignment.topRight,
            end: Alignment.bottomLeft,
          ),
        ),
        child: SafeArea(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Align(
                alignment: Alignment.topLeft,
                child: Padding(
                  padding: const EdgeInsets.all(12.0),
                  child: IconButton(
                    onPressed: () {
                      SupabaseService.sendTripCallSignal(
                        callerRole: 'passenger',
                        callerName: 'Passenger',
                        callerPhone: '+63 917 849 2038',
                        state: widget.isIncoming && !_isConnected
                            ? 'declined'
                            : 'ended',
                        rideId: widget.rideId,
                      );
                      Navigator.pop(context);
                    },
                    icon: const Icon(
                      Icons.arrow_back_rounded,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
              Column(
                children: [
                  Container(
                    width: 146,
                    height: 146,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: const Color(0xFF818CF8),
                      border: Border.all(color: Colors.white, width: 3),
                    ),
                    child: const Icon(
                      Icons.person_rounded,
                      color: Colors.white,
                      size: 86,
                    ),
                  ),
                  const SizedBox(height: 24),
                  Text(
                    widget.driverData['name']!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 24,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    statusText,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.9),
                      fontSize: 15,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.only(bottom: 42, left: 24, right: 24),
                child: widget.isIncoming && !_isConnected
                    ? Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Expanded(
                            child: ElevatedButton.icon(
                              onPressed: () {
                                SupabaseService.sendTripCallSignal(
                                  callerRole: 'passenger',
                                  callerName: 'Passenger',
                                  callerPhone: '+63 917 849 2038',
                                  state: 'declined',
                                  rideId: widget.rideId,
                                );
                                Navigator.pop(context);
                              },
                              style: ElevatedButton.styleFrom(
                                backgroundColor: AppTheme.cancelRed,
                                foregroundColor: Colors.white,
                                minimumSize: const Size(0, 52),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 14,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(30),
                                ),
                              ),
                              icon: const Icon(Icons.call_end_rounded),
                              label: const Text(
                                'Decline',
                                style: TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 16),
                          Expanded(
                            child: ElevatedButton.icon(
                              onPressed: () {
                                setState(() => _isConnected = true);
                                SupabaseService.sendTripCallSignal(
                                  callerRole: 'passenger',
                                  callerName: 'Passenger',
                                  callerPhone: '+63 917 849 2038',
                                  state: 'accepted',
                                  rideId: widget.rideId,
                                );
                              },
                              style: ElevatedButton.styleFrom(
                                backgroundColor: AppTheme.accentEmerald,
                                foregroundColor: Colors.white,
                                minimumSize: const Size(0, 52),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 14,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(30),
                                ),
                              ),
                              icon: const Icon(Icons.call_rounded),
                              label: const Text(
                                'Answer',
                                style: TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                        ],
                      )
                    : Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          InkWell(
                            onTap: () {
                              SupabaseService.sendTripCallSignal(
                                callerRole: 'passenger',
                                callerName: 'Passenger',
                                callerPhone: '+63 917 849 2038',
                                state: 'ended',
                                rideId: widget.rideId,
                              );
                              Navigator.pop(context);
                            },
                            customBorder: const CircleBorder(),
                            child: Container(
                              width: 62,
                              height: 62,
                              decoration: const BoxDecoration(
                                shape: BoxShape.circle,
                                color: AppTheme.cancelRed,
                              ),
                              child: const Icon(
                                Icons.call_end_rounded,
                                color: Colors.white,
                                size: 28,
                              ),
                            ),
                          ),
                          const SizedBox(width: 24),
                          InkWell(
                            onTap: () =>
                                setState(() => _speakerOn = !_speakerOn),
                            customBorder: const CircleBorder(),
                            child: Container(
                              width: 62,
                              height: 62,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: Colors.white.withValues(
                                    alpha: _speakerOn ? 0.35 : 0.18),
                              ),
                              child: Icon(
                                _speakerOn
                                    ? Icons.volume_up_rounded
                                    : Icons.volume_off_rounded,
                                color: Colors.white,
                                size: 26,
                              ),
                            ),
                          ),
                          const SizedBox(width: 24),
                          InkWell(
                            onTap: () => setState(() => _micMuted = !_micMuted),
                            customBorder: const CircleBorder(),
                            child: Container(
                              width: 62,
                              height: 62,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: Colors.white.withValues(
                                    alpha: _micMuted ? 0.35 : 0.18),
                              ),
                              child: Icon(
                                _micMuted
                                    ? Icons.mic_off_rounded
                                    : Icons.mic_rounded,
                                color: Colors.white,
                                size: 26,
                              ),
                            ),
                          ),
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
