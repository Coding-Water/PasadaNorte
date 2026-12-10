import 'dart:async';
import 'package:flutter/material.dart';
import '../../../core/services/supabase_service.dart';
import '../../../core/services/webrtc_voice_call_service.dart';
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
  bool _speakerOn = false;
  bool _micMuted = false;

  bool _matchesRide(Map<String, dynamic> payload) {
    final incoming = (payload['ride_id'] ?? '').toString().trim();
    final target = (widget.rideId ?? '').trim();
    if (target.isEmpty) return incoming.isEmpty;
    return incoming == target;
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
        if (!_isConnected) {
          setState(() => _isConnected = true);
          if (!widget.isIncoming && callerRole == 'driver') {
            unawaited(
              WebRtcVoiceCallService.instance.startAsCaller(
                localRole: 'passenger',
                localName: 'Passenger',
                localPhone: '',
                rideId: widget.rideId,
                speakerOn: _speakerOn,
              ),
            );
          }
        }
      } else if ((state == 'declined' || state == 'ended') &&
          callerRole == 'driver') {
        _callTimer?.cancel();
        _callSub?.cancel();
        unawaited(WebRtcVoiceCallService.instance.hangUp());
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
    unawaited(WebRtcVoiceCallService.instance.hangUp());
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
              Color(0xFF065F46),
              Color(0xFF0F2922),
              Color(0xFF0F172A),
            ],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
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
                    tooltip: 'End call and go back',
                    onPressed: () {
                      SupabaseService.sendTripCallSignal(
                        callerRole: 'passenger',
                        callerName: 'Passenger',
                        callerPhone: SupabaseService.activeSessionPhone ?? '',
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
                      color: AppTheme.accentEmerald,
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
                  ValueListenableBuilder<String?>(
                    valueListenable: WebRtcVoiceCallService.instance.errorNotifier,
                    builder: (_, err, __) {
                      if (err == null || err.isEmpty) return const SizedBox.shrink();
                      return Padding(
                        padding: const EdgeInsets.only(top: 10, left: 24, right: 24),
                        child: Text(
                          err,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Color(0xFFFDE68A),
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.only(bottom: 24, left: 24, right: 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    widget.isIncoming && !_isConnected
                    ? Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Expanded(
                            child: ElevatedButton.icon(
                              onPressed: () {
                                SupabaseService.sendTripCallSignal(
                                  callerRole: 'passenger',
                                  callerName: 'Passenger',
                                  callerPhone: SupabaseService.activeSessionPhone ?? '',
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
                              onPressed: () async {
                                setState(() => _isConnected = true);
                                // Wait for callee signaling subscription BEFORE notifying caller to send offer
                                await WebRtcVoiceCallService.instance.prepareAsCallee(
                                  localRole: 'passenger',
                                  localName: 'Passenger',
                                  localPhone: SupabaseService.activeSessionPhone ?? '',
                                  rideId: widget.rideId,
                                  speakerOn: _speakerOn,
                                );
                                if (!mounted) return;
                                await SupabaseService.sendTripCallSignal(
                                  callerRole: 'passenger',
                                  callerName: 'Passenger',
                                  callerPhone: SupabaseService.activeSessionPhone ?? '',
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
                          Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              InkWell(
                                onTap: () {
                                  SupabaseService.sendTripCallSignal(
                                    callerRole: 'passenger',
                                    callerName: 'Passenger',
                                    callerPhone: '',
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
                              const SizedBox(height: 6),
                              const Text(
                                'End',
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(width: 24),
                          Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              InkWell(
                                key: const Key('passenger_loudspeaker_button'),
                                onTap: () {
                                  setState(() => _speakerOn = !_speakerOn);
                                  unawaited(
                                    WebRtcVoiceCallService.instance
                                        .setSpeakerphone(_speakerOn),
                                  );
                                },
                                customBorder: const CircleBorder(),
                                child: Container(
                                  width: 62,
                                  height: 62,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: _speakerOn
                                        ? AppTheme.accentEmerald
                                        : Colors.white.withValues(alpha: 0.18),
                                  ),
                                  child: Icon(
                                    _speakerOn
                                        ? Icons.volume_up_rounded
                                        : Icons.volume_down_rounded,
                                    color: Colors.white,
                                    size: 26,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                _speakerOn ? 'Loudspeaker' : 'Speaker',
                                style: TextStyle(
                                  color: _speakerOn
                                      ? Colors.white
                                      : Colors.white70,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(width: 24),
                          Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              InkWell(
                                onTap: () {
                                  setState(() => _micMuted = !_micMuted);
                                  WebRtcVoiceCallService.instance
                                      .setMuted(_micMuted);
                                },
                                customBorder: const CircleBorder(),
                                child: Container(
                                  width: 62,
                                  height: 62,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: _micMuted
                                        ? Colors.white.withValues(alpha: 0.35)
                                        : Colors.white.withValues(alpha: 0.18),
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
                              const SizedBox(height: 6),
                              Text(
                                _micMuted ? 'Muted' : 'Mute',
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    const SizedBox(height: 14),
                    TextButton.icon(
                      onPressed: () async {
                        final phone = (widget.driverData['phone'] ?? '').trim();
                        await WebRtcVoiceCallService.instance.hangUp();
                        if (!context.mounted) return;
                        if (phone.isEmpty) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Driver phone number is unavailable.'),
                              backgroundColor: AppTheme.cancelRed,
                            ),
                          );
                          return;
                        }
                        Navigator.pop(context);
                        await SupabaseService.launchCellularPhoneCall(phone);
                      },
                      icon: const Icon(
                        Icons.phone_forwarded_rounded,
                        size: 16,
                        color: Colors.white70,
                      ),
                      label: const Text(
                        'Weak signal? Switch to Mobile Phone Call',
                        style: TextStyle(color: Colors.white70, fontSize: 12),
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
