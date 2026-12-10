import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'supabase_service.dart';

/// Shared audio-only WebRTC voice call engine using Supabase Realtime
/// (`trip_call_signal`) for SDP / ICE signaling. Lets drivers and passengers
/// talk over Wi-Fi or mobile data without cellular call load.
class WebRtcVoiceCallService {
  WebRtcVoiceCallService._();
  static final WebRtcVoiceCallService instance = WebRtcVoiceCallService._();

  static const String _turnUrl = String.fromEnvironment('TURN_URL');
  static const String _turnUsername = String.fromEnvironment('TURN_USERNAME');
  static const String _turnCredential = String.fromEnvironment('TURN_CREDENTIAL');

  static Map<String, dynamic> get _iceConfig => {
        'iceServers': [
          {'urls': 'stun:stun.l.google.com:19302'},
          {'urls': 'stun:stun1.l.google.com:19302'},
          {'urls': 'stun:stun2.l.google.com:19302'},
          if (_turnUrl.isNotEmpty)
            {
              'urls': _turnUrl,
              if (_turnUsername.isNotEmpty) 'username': _turnUsername,
              if (_turnCredential.isNotEmpty) 'credential': _turnCredential,
            },
        ],
        'sdpSemantics': 'unified-plan',
      };

  RTCPeerConnection? _pc;
  MediaStream? _localStream;
  StreamSubscription<Map<String, dynamic>>? _signalSub;

  String? _localRole;
  String? _localName;
  String? _localPhone;
  String? _rideId;

  bool _remoteDescriptionSet = false;
  bool _speakerOn = false;
  final List<RTCIceCandidate> _pendingRemoteIce = [];
  Map<String, dynamic>? _pendingOffer;

  final ValueNotifier<bool> mediaConnectedNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<String?> errorNotifier = ValueNotifier<String?>(null);

  @visibleForTesting
  bool matchesRideSignal(Map<String, dynamic> signal, {String? expectedRideId}) {
    final targetRide = (expectedRideId ?? _rideId ?? '').trim();
    final incoming = (signal['ride_id'] ?? '').toString().trim();
    if (targetRide.isEmpty || incoming.isEmpty) return false;
    return incoming == targetRide;
  }

  bool _matchesRide(Map<String, dynamic> signal) => matchesRideSignal(signal);

  /// Starts WebRTC audio as the caller (invoked once callee accepts).
  Future<void> startAsCaller({
    required String localRole,
    required String localName,
    required String localPhone,
    String? rideId,
    bool speakerOn = true,
  }) async {
    if (SupabaseService.debugForceOnlineForCall != null || kIsWeb) return;
    await _initSession(
      localRole: localRole,
      localName: localName,
      localPhone: localPhone,
      rideId: rideId,
      speakerOn: speakerOn,
    );
    if (_pc == null) return;
    try {
      final offer = await _pc!.createOffer({'offerToReceiveAudio': true});
      await _pc!.setLocalDescription(offer);
      await _sendWebRtcSignal('webrtc_offer', {
        'sdp': offer.sdp,
        'type': offer.type,
      });
    } catch (e) {
      errorNotifier.value = 'Could not start Wi-Fi/Data audio ($e)';
      debugPrint('WebRTC createOffer error: $e');
    }
  }

  /// Prepares WebRTC audio as the callee (invoked when tapping Answer).
  Future<void> prepareAsCallee({
    required String localRole,
    required String localName,
    required String localPhone,
    String? rideId,
    bool speakerOn = true,
  }) async {
    if (SupabaseService.debugForceOnlineForCall != null || kIsWeb) return;
    await _initSession(
      localRole: localRole,
      localName: localName,
      localPhone: localPhone,
      rideId: rideId,
      speakerOn: speakerOn,
    );
    if (_pendingOffer != null) {
      final offer = _pendingOffer!;
      _pendingOffer = null;
      await _handleRemoteOffer(offer);
    }
  }

  Future<void> _initSession({
    required String localRole,
    required String localName,
    required String localPhone,
    String? rideId,
    required bool speakerOn,
  }) async {
    await hangUp();
    _localRole = localRole;
    _localName = localName;
    _localPhone = localPhone;
    _rideId = rideId;
    _speakerOn = speakerOn;
    errorNotifier.value = null;
    mediaConnectedNotifier.value = false;

    // Subscribe to signaling BEFORE opening mic so an early offer is buffered.
    _signalSub = SupabaseService.onTripCallSignal.listen(_onSignal);

    try {
      _localStream = await navigator.mediaDevices.getUserMedia({
        'audio': {
          'echoCancellation': true,
          'noiseSuppression': true,
          'autoGainControl': true,
        },
        'video': false,
      });
    } catch (e) {
      await _signalSub?.cancel();
      _signalSub = null;
      errorNotifier.value = 'Microphone permission required for Wi-Fi/Data call.';
      debugPrint('WebRTC getUserMedia error: $e');
      return;
    }

    try {
      _pc = await createPeerConnection(_iceConfig);
      for (final track in _localStream!.getAudioTracks()) {
        await _pc!.addTrack(track, _localStream!);
      }

      _pc!.onIceCandidate = (RTCIceCandidate candidate) {
        if (candidate.candidate == null || candidate.candidate!.isEmpty) return;
        unawaited(
          _sendWebRtcSignal('webrtc_ice', {
            'candidate': candidate.candidate,
            'sdpMid': candidate.sdpMid,
            'sdpMLineIndex': candidate.sdpMLineIndex,
          }),
        );
      };

      _pc!.onConnectionState = (RTCPeerConnectionState state) {
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          mediaConnectedNotifier.value = true;
          // Re-apply loudspeaker/earpiece routing once WebRTC media connects on Android
          // and again after 400ms in case AudioManager resets routing during setup.
          unawaited(setSpeakerphone(_speakerOn));
          Future.delayed(const Duration(milliseconds: 400), () {
            if (_pc != null) {
              unawaited(setSpeakerphone(_speakerOn));
            }
          });
        } else if (state ==
                RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
            state ==
                RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
          mediaConnectedNotifier.value = false;
        }
      };

      await setSpeakerphone(_speakerOn);
    } catch (e) {
      errorNotifier.value = 'Audio connection failed ($e)';
      debugPrint('WebRTC peerConnection init error: $e');
    }
  }

  void _onSignal(Map<String, dynamic> signal) {
    if (!_matchesRide(signal)) return;
    final senderRole = (signal['caller_role'] ?? '').toString();
    if (senderRole == _localRole) return; // Ignore our own echoed signals

    final state = (signal['state'] ?? '').toString();
    final webrtc = signal['webrtc'];
    if (webrtc is! Map) return;
    final data = Map<String, dynamic>.from(webrtc);

    if (state == 'webrtc_offer') {
      if (_pc == null) {
        _pendingOffer = data;
      } else {
        unawaited(_handleRemoteOffer(data));
      }
    } else if (state == 'webrtc_answer') {
      unawaited(_handleRemoteAnswer(data));
    } else if (state == 'webrtc_ice') {
      unawaited(_handleRemoteIce(data));
    }
  }

  Future<void> _handleRemoteOffer(Map<String, dynamic> data) async {
    if (_pc == null) return;
    try {
      final sdp = (data['sdp'] ?? '').toString();
      final type = (data['type'] ?? 'offer').toString();
      if (sdp.isEmpty) return;
      await _pc!.setRemoteDescription(RTCSessionDescription(sdp, type));
      _remoteDescriptionSet = true;
      await _flushPendingIce();
      final answer = await _pc!.createAnswer({'offerToReceiveAudio': true});
      await _pc!.setLocalDescription(answer);
      await _sendWebRtcSignal('webrtc_answer', {
        'sdp': answer.sdp,
        'type': answer.type,
      });
    } catch (e) {
      errorNotifier.value = 'Could not answer Wi-Fi/Data audio ($e)';
      debugPrint('WebRTC handleRemoteOffer error: $e');
    }
  }

  Future<void> _handleRemoteAnswer(Map<String, dynamic> data) async {
    if (_pc == null) return;
    try {
      final sdp = (data['sdp'] ?? '').toString();
      final type = (data['type'] ?? 'answer').toString();
      if (sdp.isEmpty) return;
      await _pc!.setRemoteDescription(RTCSessionDescription(sdp, type));
      _remoteDescriptionSet = true;
      await _flushPendingIce();
    } catch (e) {
      debugPrint('WebRTC handleRemoteAnswer error: $e');
    }
  }

  Future<void> _handleRemoteIce(Map<String, dynamic> data) async {
    final candStr = (data['candidate'] ?? '').toString();
    if (candStr.isEmpty) return;
    final candidate = RTCIceCandidate(
      candStr,
      data['sdpMid']?.toString(),
      (data['sdpMLineIndex'] as num?)?.toInt(),
    );
    if (_pc == null || !_remoteDescriptionSet) {
      _pendingRemoteIce.add(candidate);
      return;
    }
    try {
      await _pc!.addCandidate(candidate);
    } catch (e) {
      debugPrint('WebRTC addCandidate error: $e');
    }
  }

  Future<void> _flushPendingIce() async {
    if (_pc == null || _pendingRemoteIce.isEmpty) return;
    final queued = List<RTCIceCandidate>.from(_pendingRemoteIce);
    _pendingRemoteIce.clear();
    for (final c in queued) {
      try {
        await _pc!.addCandidate(c);
      } catch (_) {}
    }
  }

  Future<void> _sendWebRtcSignal(
    String state,
    Map<String, dynamic> webrtcData,
  ) async {
    await SupabaseService.sendTripCallSignal(
      callerRole: _localRole ?? 'passenger',
      callerName: _localName ?? '',
      callerPhone: _localPhone ?? '',
      state: state,
      rideId: _rideId,
      webrtcData: webrtcData,
    );
  }

  void setMuted(bool muted) {
    final tracks = _localStream?.getAudioTracks();
    if (tracks == null) return;
    for (final t in tracks) {
      t.enabled = !muted;
    }
  }

  Future<void> setSpeakerphone(bool on) async {
    _speakerOn = on;
    if (SupabaseService.debugForceOnlineForCall != null || kIsWeb) return;
    try {
      await Helper.setAndroidAudioConfiguration(
        AndroidAudioConfiguration(
          manageAudioFocus: true,
          androidAudioMode: AndroidAudioMode.inCommunication,
          androidAudioFocusMode: AndroidAudioFocusMode.gain,
          androidAudioStreamType: AndroidAudioStreamType.voiceCall,
          androidAudioAttributesUsageType:
              AndroidAudioAttributesUsageType.voiceCommunication,
          androidAudioAttributesContentType:
              AndroidAudioAttributesContentType.speech,
        ),
      );
      // On Android 12+ (API 31+), selectAudioOutput is required to switch
      // away from loudspeaker back to earpiece reliably.
      final outputs = await Helper.enumerateDevices('audiooutput');
      MediaDeviceInfo? target;
      for (final d in outputs) {
        final id = d.deviceId.toLowerCase();
        final label = d.label.toLowerCase();
        final isSpeaker = id.contains('speaker') || label.contains('speaker');
        final isEarpiece = id.contains('earpiece') ||
            label.contains('earpiece') ||
            id.contains('receiver') ||
            label.contains('receiver');
        if (on && isSpeaker) {
          target = d;
          break;
        }
        if (!on && isEarpiece) {
          target = d;
          break;
        }
      }
      if (target != null) {
        await Helper.selectAudioOutput(target.deviceId);
      }
      await Helper.setSpeakerphoneOn(on);
    } catch (_) {}
  }

  Future<void> hangUp() async {
    await _signalSub?.cancel();
    _signalSub = null;
    _remoteDescriptionSet = false;
    _pendingRemoteIce.clear();
    _pendingOffer = null;
    mediaConnectedNotifier.value = false;

    try {
      if (_localStream != null) {
        for (final t in _localStream!.getTracks()) {
          await t.stop();
        }
        await _localStream!.dispose();
      }
    } catch (_) {}
    _localStream = null;

    try {
      await _pc?.close();
    } catch (_) {}
    _pc = null;

    // Restore normal Android audio routing & release communication focus
    if (SupabaseService.debugForceOnlineForCall == null && !kIsWeb) {
      try {
        await Helper.setSpeakerphoneOn(false);
        await Helper.setAndroidAudioConfiguration(
          AndroidAudioConfiguration(
            manageAudioFocus: false,
            androidAudioMode: AndroidAudioMode.normal,
            androidAudioStreamType: AndroidAudioStreamType.music,
          ),
        );
      } catch (_) {}
    }
  }
}
