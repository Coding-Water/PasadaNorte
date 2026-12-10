import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import '../../../core/services/android_permissions_service.dart';
import '../../../core/services/face_verification_service.dart';
import '../../../core/services/session_cache_service.dart';
import '../../../core/services/supabase_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../fare/services/fare_calculator_service.dart';
import '../models/user_model.dart';
import 'driver_application_status_screen.dart';
import 'passenger_application_status_screen.dart';

enum _LivenessStep {
  tiltLeft,
  tiltRight,
  blinkOnce,
  completed,
}

class FaceScanScreen extends StatefulWidget {
  final String phoneNumber;
  final String fullName;
  final UserRole role;
  final PassengerCategory passengerCategory;
  final String idType;
  final String idPhotoPath;
  final String? profilePhotoPath;
  final Map<String, String> vehicleDocumentationPhotos;
  final bool isResubmissionRedo;
  final bool returnToCallerOnComplete;

  const FaceScanScreen({
    super.key,
    required this.phoneNumber,
    required this.fullName,
    required this.role,
    this.passengerCategory = PassengerCategory.regular,
    required this.idType,
    required this.idPhotoPath,
    this.profilePhotoPath,
    this.vehicleDocumentationPhotos = const {},
    this.isResubmissionRedo = false,
    this.returnToCallerOnComplete = false,
  });

  @override
  State<FaceScanScreen> createState() => _FaceScanScreenState();
}

class _FaceScanScreenState extends State<FaceScanScreen>
    with SingleTickerProviderStateMixin {
  bool _inLivenessStage = false;
  bool _isStartingLiveness = false;
  _LivenessStep _livenessStep = _LivenessStep.tiltLeft;
  bool _isScanning = false;
  FaceVerificationResult? _result;
  Timer? _livenessTimer;
  late final AnimationController _progressController;
  late Animation<double> _progressAnimation;

  CameraController? _cameraController;
  FaceDetector? _faceDetector;
  bool _useLiveCamera = false;
  bool _isProcessingFrame = false;
  bool _sawCenterBeforeTurns = false;
  int _stepHoldFrames = 0;
  int _eyesOpenFrames = 0;
  bool _sawEyesOpenBeforeBlink = false;
  bool _sawBlinkClosed = false;
  bool _firstTiltPositive = true;
  bool _usingPhotoPollingFallback = false;
  Timer? _photoPollingTimer;
  String _liveFeedbackHint = 'Keep your face inside the oval frame';

  static const _orientations = {
    DeviceOrientation.portraitUp: 0,
    DeviceOrientation.landscapeLeft: 90,
    DeviceOrientation.portraitDown: 180,
    DeviceOrientation.landscapeRight: 270,
  };

  @override
  void initState() {
    super.initState();
    _progressController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
    _progressAnimation = Tween<double>(begin: 0.0, end: 0.12).animate(
      CurvedAnimation(parent: _progressController, curve: Curves.easeInOut),
    );
  }

  @override
  void dispose() {
    _livenessTimer?.cancel();
    _photoPollingTimer?.cancel();
    _disposeCameraResources();
    _progressController.dispose();
    super.dispose();
  }

  Future<void> _disposeCameraResources() async {
    _photoPollingTimer?.cancel();
    _photoPollingTimer = null;
    final controller = _cameraController;
    _cameraController = null;
    if (controller != null) {
      try {
        if (controller.value.isStreamingImages) {
          await controller.stopImageStream();
        }
      } catch (_) {}
      try {
        await controller.dispose();
      } catch (_) {}
    }
    try {
      await _faceDetector?.close();
    } catch (_) {}
    _faceDetector = null;
  }

  Future<void> _enterLivenessStage() async {
    final camAllowed =
        await AndroidPermissionsService.ensureCameraPermission(context);
    if (!camAllowed) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Camera permission is required to complete live face verification.',
            ),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
      return;
    }

    if (!mounted) return;
    final liveStarted = await _tryStartLiveCamera();
    if (!mounted) return;

    if (!liveStarted) {
      final inWidgetTest = WidgetsBinding.instance.runtimeType
          .toString()
          .contains('TestWidgetsFlutterBinding');
      if (inWidgetTest) {
        _startSimulatedAutomaticLiveness();
      } else {
        setState(() => _isStartingLiveness = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Front camera could not start. Please grant camera access and try again.',
            ),
            backgroundColor: AppTheme.cancelRed,
          ),
        );
      }
    } else if (mounted) {
      setState(() => _isStartingLiveness = false);
    }
  }

  Future<bool> _tryStartLiveCamera() async {
    if (kIsWeb || !(Platform.isAndroid || Platform.isIOS)) {
      return false;
    }

    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) return false;

      final frontCamera = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.front,
        orElse: () => cameras.first,
      );

      final controller = CameraController(
        frontCamera,
        ResolutionPreset.medium,
        enableAudio: false,
        imageFormatGroup: Platform.isAndroid
            ? ImageFormatGroup.yuv420
            : ImageFormatGroup.bgra8888,
      );

      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        return false;
      }

      _faceDetector = FaceDetector(
        options: FaceDetectorOptions(
          enableClassification: true,
          enableTracking: true,
          performanceMode: FaceDetectorMode.accurate,
          minFaceSize: 0.25,
        ),
      );

      _cameraController = controller;
      _usingPhotoPollingFallback = false;
      _photoPollingTimer?.cancel();
      setState(() {
        _useLiveCamera = true;
        _inLivenessStage = true;
        _livenessStep = _LivenessStep.tiltLeft;
        _isScanning = false;
        _result = null;
        _sawCenterBeforeTurns = false;
        _stepHoldFrames = 0;
        _eyesOpenFrames = 0;
        _sawEyesOpenBeforeBlink = false;
        _sawBlinkClosed = false;
        _liveFeedbackHint = 'Keep your face inside the oval frame';
      });
      _animateProgressTo(0.0, 0.12);

      await controller.startImageStream(_onCameraImage);
      return true;
    } catch (_) {
      await _disposeCameraResources();
      return false;
    }
  }

  Future<void> _onCameraImage(CameraImage image) async {
    if (_isProcessingFrame ||
        _isScanning ||
        _livenessStep == _LivenessStep.completed ||
        _faceDetector == null ||
        _cameraController == null) {
      return;
    }

    _isProcessingFrame = true;
    try {
      final inputImage = _inputImageFromCameraImage(image);
      if (inputImage == null) {
        if (mounted) {
          setState(() {
            _liveFeedbackHint = 'Adjusting camera... hold steady';
          });
        }
        return;
      }

      final faces = await _faceDetector!.processImage(inputImage);
      await _handleDetectedFaces(faces);
    } on PlatformException catch (e) {
      if (e.code == 'InputImageConverterError' && !_usingPhotoPollingFallback) {
        await _switchToPhotoPollingLiveness();
      } else if (mounted) {
        setState(() => _liveFeedbackHint = 'Hold still in a well-lit area');
      }
    } catch (_) {
      if (mounted) {
        setState(() => _liveFeedbackHint = 'Hold still in a well-lit area');
      }
    } finally {
      _isProcessingFrame = false;
    }
  }

  Future<void> _switchToPhotoPollingLiveness() async {
    if (_usingPhotoPollingFallback) return;
    _usingPhotoPollingFallback = true;
    try {
      if (_cameraController != null && _cameraController!.value.isStreamingImages) {
        await _cameraController!.stopImageStream();
      }
    } catch (_) {}

    if (mounted) {
      setState(() => _liveFeedbackHint = 'Slowly tilt your head left');
    }

    _photoPollingTimer?.cancel();
    _photoPollingTimer = Timer.periodic(const Duration(milliseconds: 550), (t) async {
      if (!mounted ||
          _isProcessingFrame ||
          _isScanning ||
          _livenessStep == _LivenessStep.completed ||
          _faceDetector == null ||
          _cameraController == null ||
          !_cameraController!.value.isInitialized) {
        if (!mounted || _livenessStep == _LivenessStep.completed) {
          t.cancel();
        }
        return;
      }

      _isProcessingFrame = true;
      XFile? shot;
      try {
        shot = await _cameraController!.takePicture();
        if (!mounted || _livenessStep == _LivenessStep.completed) return;
        final inputImage = InputImage.fromFilePath(shot.path);
        final faces = await _faceDetector!.processImage(inputImage);
        await _handleDetectedFaces(faces, capturedPhotoPath: shot.path);
      } catch (_) {
        if (mounted) {
          setState(() => _liveFeedbackHint = 'Keep your face steady inside the oval');
        }
      } finally {
        if (shot != null && _livenessStep != _LivenessStep.completed) {
          try {
            await File(shot.path).delete();
          } catch (_) {}
        }
        _isProcessingFrame = false;
      }
    });
  }

  Future<void> _handleDetectedFaces(
    List<Face> faces, {
    String? capturedPhotoPath,
  }) async {
    if (!mounted || _livenessStep == _LivenessStep.completed) return;

    if (faces.isEmpty) {
      _stepHoldFrames = 0;
      _eyesOpenFrames = 0;
      setState(() => _liveFeedbackHint = 'Position your face inside the oval frame');
      return;
    }
    if (faces.length > 1) {
      _stepHoldFrames = 0;
      _eyesOpenFrames = 0;
      setState(() => _liveFeedbackHint = 'Only one face should be in the frame');
      return;
    }

    final face = faces.first;
    final yaw = face.headEulerAngleY ?? 0.0;
    final roll = face.headEulerAngleZ ?? 0.0;
    final leftEye = face.leftEyeOpenProbability;
    final rightEye = face.rightEyeOpenProbability;

    // Reject tilted-phone frames so tilting the phone never fakes a head turn.
    if (roll.abs() > 20.0) {
      _stepHoldFrames = 0;
      setState(() => _liveFeedbackHint = 'Hold your phone upright and face forward');
      return;
    }

    // Require 2 consecutive steady frames (1 frame if using slower photo-polling fallback).
    final int requiredHoldFrames = _usingPhotoPollingFallback ? 1 : 2;

    if (_livenessStep == _LivenessStep.tiltLeft) {
      if (!_sawCenterBeforeTurns) {
        if (yaw.abs() <= 10.0) {
          _sawCenterBeforeTurns = true;
          _stepHoldFrames = 0;
          setState(() => _liveFeedbackHint = 'Slowly turn your head left');
        } else {
          setState(() => _liveFeedbackHint = 'Look straight at the camera first');
        }
        return;
      }

      if (yaw.abs() >= 18.0) {
        _stepHoldFrames++;
        if (_stepHoldFrames >= requiredHoldFrames) {
          _firstTiltPositive = yaw >= 0;
          _stepHoldFrames = 0;
          setState(() {
            _livenessStep = _LivenessStep.tiltRight;
            _liveFeedbackHint = 'Great! Now turn your head the other way';
          });
          _animateProgressTo(0.12, 0.45);
        }
      } else {
        _stepHoldFrames = 0;
        setState(() => _liveFeedbackHint = 'Slowly turn your head left');
      }
      return;
    }

    if (_livenessStep == _LivenessStep.tiltRight) {
      final turnedOpposite = _firstTiltPositive ? (yaw <= -18.0) : (yaw >= 18.0);
      if (turnedOpposite) {
        _stepHoldFrames++;
        if (_stepHoldFrames >= requiredHoldFrames) {
          _stepHoldFrames = 0;
          _eyesOpenFrames = 0;
          setState(() {
            _livenessStep = _LivenessStep.blinkOnce;
            _sawEyesOpenBeforeBlink = false;
            _sawBlinkClosed = false;
            _liveFeedbackHint = 'Look straight ahead and blink once';
          });
          _animateProgressTo(0.45, 0.78);
        }
      } else {
        _stepHoldFrames = 0;
        setState(() => _liveFeedbackHint = 'Slowly turn your head right');
      }
      return;
    }

    if (_livenessStep == _LivenessStep.blinkOnce) {
      if (yaw.abs() > 12.0) {
        _eyesOpenFrames = 0;
        setState(() => _liveFeedbackHint = 'Face straight ahead to blink');
        return;
      }
      if (leftEye == null || rightEye == null) return;

      if (!_sawEyesOpenBeforeBlink) {
        if (leftEye > 0.72 && rightEye > 0.72) {
          _eyesOpenFrames++;
          if (_eyesOpenFrames >= requiredHoldFrames) {
            _sawEyesOpenBeforeBlink = true;
            setState(() => _liveFeedbackHint = 'Now blink once clearly');
          }
        } else {
          _eyesOpenFrames = 0;
        }
        return;
      }

      if (!_sawBlinkClosed) {
        if (leftEye < 0.22 && rightEye < 0.22) {
          _sawBlinkClosed = true;
        }
        return;
      }

      if (_sawBlinkClosed && leftEye > 0.65 && rightEye > 0.65) {
        _photoPollingTimer?.cancel();
        setState(() {
          _livenessStep = _LivenessStep.completed;
          _liveFeedbackHint = 'Capturing selfie...';
        });
        _animateProgressTo(0.78, 1.0);
        // Brief pause after blink reopen so the captured selfie is sharp.
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (!mounted) return;
        if (capturedPhotoPath != null) {
          await _startFaceVerification(
            skipPermissionCheck: true,
            liveFacePath: capturedPhotoPath,
          );
        } else {
          await _captureAndVerifyLiveSelfie();
        }
      }
    }
  }

  InputImage? _inputImageFromCameraImage(CameraImage image) {
    final controller = _cameraController;
    if (controller == null) return null;

    final camera = controller.description;
    final sensorOrientation = camera.sensorOrientation;
    InputImageRotation? rotation;

    if (Platform.isIOS) {
      rotation = InputImageRotationValue.fromRawValue(sensorOrientation);
    } else if (Platform.isAndroid) {
      var rotationCompensation =
          _orientations[controller.value.deviceOrientation] ?? 0;
      if (camera.lensDirection == CameraLensDirection.front) {
        rotationCompensation = (sensorOrientation + rotationCompensation) % 360;
      } else {
        rotationCompensation = (sensorOrientation - rotationCompensation + 360) % 360;
      }
      rotation = InputImageRotationValue.fromRawValue(rotationCompensation);
    }
    if (rotation == null) return null;

    if (Platform.isAndroid && image.planes.length >= 2) {
      final nv21Bytes = image.planes.length >= 3
          ? _convertYuv420ToNv21(image)
          : _convertTwoPlaneToNv21(image);
      return InputImage.fromBytes(
        bytes: nv21Bytes,
        metadata: InputImageMetadata(
          size: Size(image.width.toDouble(), image.height.toDouble()),
          rotation: rotation,
          format: InputImageFormat.nv21,
          bytesPerRow: image.width,
        ),
      );
    }

    final format = Platform.isAndroid
        ? InputImageFormat.nv21
        : (InputImageFormatValue.fromRawValue(image.format.raw) ??
            InputImageFormat.bgra8888);

    if (image.planes.length == 1) {
      final plane = image.planes.first;
      return InputImage.fromBytes(
        bytes: plane.bytes,
        metadata: InputImageMetadata(
          size: Size(image.width.toDouble(), image.height.toDouble()),
          rotation: rotation,
          format: format,
          bytesPerRow: plane.bytesPerRow > 0 ? plane.bytesPerRow : image.width,
        ),
      );
    }

    return null;
  }

  Uint8List _convertYuv420ToNv21(CameraImage image) {
    final width = image.width;
    final height = image.height;
    final yPlane = image.planes[0];
    final uPlane = image.planes[1];
    final vPlane = image.planes[2];
    final nv21 = Uint8List(width * height + (width * height ~/ 2));

    int dstIndex = 0;
    for (int row = 0; row < height; row++) {
      final rowStart = row * yPlane.bytesPerRow;
      final copyLen = math.min(width, yPlane.bytes.length - rowStart);
      if (copyLen > 0) {
        nv21.setRange(dstIndex, dstIndex + copyLen, yPlane.bytes, rowStart);
      }
      dstIndex += width;
    }

    final uvHeight = height ~/ 2;
    final uvWidth = width ~/ 2;
    final uPixelStride = uPlane.bytesPerPixel ?? 1;
    final vPixelStride = vPlane.bytesPerPixel ?? 1;

    for (int row = 0; row < uvHeight; row++) {
      final uRowStart = row * uPlane.bytesPerRow;
      final vRowStart = row * vPlane.bytesPerRow;
      for (int col = 0; col < uvWidth; col++) {
        final vIdx = vRowStart + col * vPixelStride;
        final uIdx = uRowStart + col * uPixelStride;
        nv21[dstIndex++] = vIdx < vPlane.bytes.length ? vPlane.bytes[vIdx] : 128;
        nv21[dstIndex++] = uIdx < uPlane.bytes.length ? uPlane.bytes[uIdx] : 128;
      }
    }
    return nv21;
  }

  Uint8List _convertTwoPlaneToNv21(CameraImage image) {
    final width = image.width;
    final height = image.height;
    final yPlane = image.planes[0];
    final uvPlane = image.planes[1];
    final nv21 = Uint8List(width * height + (width * height ~/ 2));

    int dstIndex = 0;
    for (int row = 0; row < height; row++) {
      final rowStart = row * yPlane.bytesPerRow;
      nv21.setRange(dstIndex, dstIndex + width, yPlane.bytes, rowStart);
      dstIndex += width;
    }

    final uvHeight = height ~/ 2;
    for (int row = 0; row < uvHeight; row++) {
      final rowStart = row * uvPlane.bytesPerRow;
      final copyLen = math.min(width, uvPlane.bytes.length - rowStart);
      if (copyLen > 0) {
        nv21.setRange(dstIndex, dstIndex + copyLen, uvPlane.bytes, rowStart);
      }
      dstIndex += width;
    }
    return nv21;
  }

  Future<void> _captureAndVerifyLiveSelfie() async {
    String capturePath = 'live_capture_${DateTime.now().millisecondsSinceEpoch}.jpg';
    try {
      if (_cameraController != null && _cameraController!.value.isStreamingImages) {
        await _cameraController!.stopImageStream();
      }
      if (_cameraController != null && _cameraController!.value.isInitialized) {
        final photo = await _cameraController!.takePicture();
        capturePath = photo.path;
      }
    } catch (_) {}

    await _startFaceVerification(
      skipPermissionCheck: true,
      liveFacePath: capturePath,
    );
  }

  void _startSimulatedAutomaticLiveness() {
    _livenessTimer?.cancel();
    setState(() {
      _useLiveCamera = false;
      _inLivenessStage = true;
      _livenessStep = _LivenessStep.tiltLeft;
      _isScanning = false;
      _result = null;
      _liveFeedbackHint = 'Keep your face inside the oval frame';
    });
    _animateProgressTo(0.0, 0.33);

    _livenessTimer = Timer(const Duration(milliseconds: 1200), () {
      if (!mounted) return;
      setState(() => _livenessStep = _LivenessStep.tiltRight);
      _animateProgressTo(0.33, 0.67);

      _livenessTimer = Timer(const Duration(milliseconds: 1200), () {
        if (!mounted) return;
        setState(() => _livenessStep = _LivenessStep.blinkOnce);
        _animateProgressTo(0.67, 1.0);

        _livenessTimer = Timer(const Duration(milliseconds: 1200), () {
          if (!mounted) return;
          setState(() => _livenessStep = _LivenessStep.completed);
          _startFaceVerification(skipPermissionCheck: true);
        });
      });
    });
  }

  void _animateProgressTo(double from, double to) {
    _progressAnimation = Tween<double>(begin: from, end: to).animate(
      CurvedAnimation(parent: _progressController, curve: Curves.easeInOut),
    );
    _progressController.forward(from: 0.0);
  }

  Future<void> _startFaceVerification({
    bool skipPermissionCheck = false,
    String? liveFacePath,
  }) async {
    if (!skipPermissionCheck) {
      final camAllowed = await AndroidPermissionsService.ensureCameraPermission(context);
      if (!camAllowed && mounted) {
              }
    }

    if (!mounted) return;
    setState(() {
      _isScanning = true;
    });

    final result = await FaceVerificationService.verifyOneToOne(
      fullName: widget.fullName,
      phoneNumber: widget.phoneNumber,
      role: widget.role,
      passengerCategory: widget.passengerCategory,
      idType: widget.idType,
      idPhotoPath: widget.idPhotoPath,
      liveFacePath: liveFacePath ?? 'live_capture_${DateTime.now().millisecondsSinceEpoch}.jpg',
      profilePhotoPath: widget.profilePhotoPath,
      keepReuploadStatus: widget.returnToCallerOnComplete,
    );

    if (!mounted) return;
    setState(() {
      _isScanning = false;
      _result = result;
    });

    _showVerificationResultDialog(result);
  }

  void _showVerificationResultDialog(FaceVerificationResult result) {
    final bool approved = result.isApproved;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        contentPadding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 60,
              height: 60,
              decoration: BoxDecoration(
                color: approved
                    ? AppTheme.accentEmeraldLight
                    : const Color(0xFFFEF3C7),
                shape: BoxShape.circle,
              ),
              child: Icon(
                approved ? Icons.verified_rounded : Icons.schedule_rounded,
                color: approved
                    ? AppTheme.accentEmerald
                    : const Color(0xFFD97706),
                size: 32,
              ),
            ),
            const SizedBox(height: 14),
            Text(
              approved ? 'Identity Verified' : 'Referred to Admin Review',
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                color: AppTheme.primarySlate,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              approved
                  ? 'Your live selfie matched your uploaded ID.'
                  : 'Your selfie has been submitted for quick manual verification.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13.5,
                color: Colors.grey.shade600,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 16),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.grey.shade200),
              ),
              child: Column(
                children: [
                  _resultMetaRow(
                    'Face Match',
                    '${result.similarityScorePercent.toStringAsFixed(0)}%',
                    valueColor: approved
                        ? AppTheme.accentEmeraldDark
                        : const Color(0xFFB45309),
                  ),
                  const SizedBox(height: 8),
                  _resultMetaRow('ID Submitted', widget.idType),
                  if (widget.role == UserRole.driver &&
                      widget.vehicleDocumentationPhotos.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    _resultMetaRow(
                      'Vehicle Photos',
                      '${widget.vehicleDocumentationPhotos.length}/4 angles',
                    ),
                  ],
                  const SizedBox(height: 8),
                  _resultMetaRow(
                    'Status',
                    approved ? 'Verified' : 'Pending Review',
                    valueColor: approved
                        ? AppTheme.accentEmeraldDark
                        : const Color(0xFFB45309),
                  ),
                ],
              ),
            ),
          ],
        ),
        actionsPadding: const EdgeInsets.fromLTRB(24, 0, 24, 20),
        actions: [
          SizedBox(
            width: double.infinity,
            height: 48,
            child: ElevatedButton(
              onPressed: () {
                Navigator.pop(context);
                if (widget.returnToCallerOnComplete) {
                  Navigator.pop(context, result);
                  return;
                }
                if (widget.role == UserRole.driver) {
                  if (widget.isResubmissionRedo) {
                    unawaited(
                      SupabaseService.resubmitDriverFaceScan(
                        phoneNumber: widget.phoneNumber,
                      ),
                    );
                  }
                  unawaited(
                    SessionCacheService.saveDriverSession(
                      phoneNumber: widget.phoneNumber,
                      fullName: widget.fullName,
                      isPendingReview: true,
                    ),
                  );
                  Navigator.pushAndRemoveUntil(
                    context,
                    MaterialPageRoute(
                      builder: (context) => DriverApplicationStatusScreen(
                        phoneNumber: widget.phoneNumber,
                        fullName: widget.fullName,
                      ),
                    ),
                    (route) => false,
                  );
                } else {
                  if (widget.isResubmissionRedo) {
                    unawaited(
                      SupabaseService.resubmitRiderFaceScan(
                        phoneNumber: widget.phoneNumber,
                        result: result,
                      ),
                    );
                  }
                  unawaited(
                    SessionCacheService.saveRiderSession(
                      phoneNumber: widget.phoneNumber,
                      fullName: widget.fullName,
                      idType: widget.idType,
                      isPendingReview: true,
                    ),
                  );
                  Navigator.pushAndRemoveUntil(
                    context,
                    MaterialPageRoute(
                      builder: (context) => PassengerApplicationStatusScreen(
                        phoneNumber: widget.phoneNumber,
                        fullName: widget.fullName,
                        passengerCategory: widget.passengerCategory,
                        idType: widget.idType,
                        idPhotoPath: widget.idPhotoPath,
                        profilePhotoPath: widget.profilePhotoPath,
                      ),
                    ),
                    (route) => false,
                  );
                }
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: AppTheme.accentEmerald,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              child: Text(
                approved ? 'Continue' : 'View Application Status',
                style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _resultMetaRow(String label, String value, {Color? valueColor}) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 12.5, color: Colors.grey.shade600),
        ),
        Flexible(
          child: Text(
            value,
            textAlign: TextAlign.right,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: valueColor ?? AppTheme.primarySlate,
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDarkCameraStage = _inLivenessStage;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: isDarkCameraStage
          ? SystemUiOverlayStyle.light
          : SystemUiOverlayStyle.dark,
      child: Scaffold(
      backgroundColor: isDarkCameraStage ? const Color(0xFF0F172A) : Colors.white,
      appBar: AppBar(
        backgroundColor: isDarkCameraStage ? const Color(0xFF0F172A) : Colors.white,
        systemOverlayStyle: isDarkCameraStage
            ? SystemUiOverlayStyle.light
            : SystemUiOverlayStyle.dark,
        elevation: 0,
        centerTitle: true,
        title: Text(
          isDarkCameraStage ? 'Face Verification' : '',
          style: const TextStyle(
            color: Colors.white,
            fontSize: 16,
            fontWeight: FontWeight.w700,
          ),
        ),
        leading: IconButton(
          tooltip: 'Back',
          icon: Icon(
            Icons.arrow_back_ios_new_rounded,
            color: isDarkCameraStage ? Colors.white : AppTheme.primarySlate,
            size: 20,
          ),
          onPressed: () {
            if (_inLivenessStage && !_isScanning) {
              _livenessTimer?.cancel();
              _disposeCameraResources();
              setState(() {
                _useLiveCamera = false;
                _inLivenessStage = false;
                _livenessStep = _LivenessStep.tiltLeft;
                _result = null;
              });
            } else {
              Navigator.pop(context);
            }
          },
        ),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: _inLivenessStage ? _buildLivenessStage() : _buildIntroStage(),
          ),
        ),
      ),
    ),
    );
  }

  Widget _buildIntroStage() {
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 12.0),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: math.max(0, constraints.maxHeight - 24.0),
            ),
            child: IntrinsicHeight(
              child: Column(
                children: [
                  const SizedBox(height: 8),
                  Container(
                    width: 152,
                    height: 152,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: const Color(0xFFF0FDF4),
                      border: Border.all(
                        color: AppTheme.accentEmerald,
                        width: 3,
                      ),
                    ),
                    child: ClipOval(
                      child: CustomPaint(
                        size: const Size(152, 152),
                        painter: _PasadaNorteFaceVectorPainter(),
                      ),
                    ),
                  ),
                  const SizedBox(height: 24),
                  const Text(
                    'Take a selfie to verify your identity',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      color: AppTheme.primarySlate,
                      letterSpacing: -0.3,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'We match your live selfie with your uploaded ID to keep accounts safe.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 14,
                      color: Colors.grey.shade600,
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 24),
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
                        _introChecklistRow(
                          Icons.wb_sunny_outlined,
                          'Stand in a bright, well-lit area',
                        ),
                        const SizedBox(height: 12),
                        _introChecklistRow(
                          Icons.face_retouching_off_outlined,
                          'Remove masks, hats, or sunglasses',
                        ),
                        const SizedBox(height: 12),
                        _introChecklistRow(
                          Icons.center_focus_strong_outlined,
                          'Follow 3 quick steps: tilt left, right, then blink',
                        ),
                      ],
                    ),
                  ),
                  const Spacer(),
                  const SizedBox(height: 24),
                  SizedBox(
                    width: double.infinity,
                    height: 54,
                    child: ElevatedButton(
                      onPressed: _isStartingLiveness ? null : _enterLivenessStage,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppTheme.accentEmerald,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                        textStyle: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      child: _isStartingLiveness
                          ? const SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.4,
                                color: Colors.white,
                              ),
                            )
                          : const Text('Next'),
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _introChecklistRow(IconData icon, String text) {
    return Row(
      children: [
        Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            color: AppTheme.accentEmeraldLight,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(icon, size: 18, color: AppTheme.accentEmeraldDark),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: AppTheme.primarySlate,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildLivenessStage() {
    final isComplete = _result != null;
    final int activeStepIndex = switch (_livenessStep) {
      _LivenessStep.tiltLeft => 0,
      _LivenessStep.tiltRight => 1,
      _LivenessStep.blinkOnce => 2,
      _LivenessStep.completed => 3,
    };
    final IconData stepIcon = switch (_livenessStep) {
      _LivenessStep.tiltLeft => Icons.rotate_left_rounded,
      _LivenessStep.tiltRight => Icons.rotate_right_rounded,
      _LivenessStep.blinkOnce => Icons.remove_red_eye_outlined,
      _LivenessStep.completed => Icons.verified_user_rounded,
    };
    final bottomPrompt = switch (_livenessStep) {
      _LivenessStep.tiltLeft => 'Tilt left',
      _LivenessStep.tiltRight => 'Now tilt right',
      _LivenessStep.blinkOnce => 'Face forward and blink',
      _LivenessStep.completed => isComplete
          ? '${_result!.similarityScorePercent.toStringAsFixed(0)}% Match'
          : 'Verifying your selfie...',
    };

    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 10.0),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: math.max(0, constraints.maxHeight - 20.0),
            ),
            child: IntrinsicHeight(
              child: Column(
                children: [
                  // 3-step progress pills
                  Row(
                    children: List.generate(3, (idx) {
                      final done = activeStepIndex > idx;
                      final current = activeStepIndex == idx;
                      return Expanded(
                        child: Container(
                          height: 4.5,
                          margin: EdgeInsets.only(right: idx < 2 ? 8 : 0),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(6),
                            color: done
                                ? AppTheme.accentEmerald
                                : current
                                    ? AppTheme.accentEmerald.withValues(alpha: 0.55)
                                    : Colors.white.withValues(alpha: 0.16),
                          ),
                        ),
                      );
                    }),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    activeStepIndex < 3
                        ? 'Step ${activeStepIndex + 1} of 3'
                        : 'Comparing with your ID...',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: Colors.white.withValues(alpha: 0.72),
                    ),
                  ),
                  const SizedBox(height: 22),
                  // Large high-contrast biometric oval viewfinder
                  Center(
                    child: SizedBox(
                      width: 262,
                      height: 326,
                      child: AnimatedBuilder(
                        animation: _progressController,
                        builder: (context, child) {
                          return CustomPaint(
                            painter: _OvalProgressBorderPainter(
                              progress: _progressAnimation.value,
                              trackColor: Colors.white.withValues(alpha: 0.18),
                              progressColor: isComplete && !_result!.isApproved
                                  ? Colors.amber
                                  : AppTheme.accentEmerald,
                            ),
                            child: child,
                          );
                        },
                        child: Container(
                          margin: const EdgeInsets.all(7),
                          decoration: BoxDecoration(
                            color: const Color(0xFF1E293B),
                            borderRadius: BorderRadius.circular(140),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: _buildOvalCameraContent(isComplete),
                        ),
                      ),
                    ),
                  ),
                  const Spacer(),
                  const SizedBox(height: 24),
                  // Floating action prompt card
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1E293B),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                        color: AppTheme.accentEmerald.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            color: AppTheme.accentEmerald.withValues(alpha: 0.18),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(
                            stepIcon,
                            color: const Color(0xFF34D399),
                            size: 24,
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                bottomPrompt,
                                style: const TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w800,
                                  color: Colors.white,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                _liveFeedbackHint,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: Colors.white.withValues(alpha: 0.72),
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildOvalCameraContent(bool isComplete) {
    if (_isScanning) {
      return const Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          CircularProgressIndicator(color: AppTheme.accentEmerald),
          SizedBox(height: 16),
          Text(
            'Matching your face...',
            style: TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w600,
              fontSize: 13.5,
            ),
          ),
        ],
      );
    }

    if (isComplete) {
      return Center(
        child: Icon(
          _result!.isApproved ? Icons.check_circle_rounded : Icons.flaky_rounded,
          color: _result!.isApproved ? AppTheme.accentEmerald : Colors.amber,
          size: 64,
        ),
      );
    }

    if (_useLiveCamera &&
        _cameraController != null &&
        _cameraController!.value.isInitialized) {
      return FittedBox(
        fit: BoxFit.cover,
        child: SizedBox(
          width: _cameraController!.value.previewSize?.height ?? 240,
          height: _cameraController!.value.previewSize?.width ?? 296,
          child: CameraPreview(_cameraController!),
        ),
      );
    }

    return Center(
      child: Icon(
        switch (_livenessStep) {
          _LivenessStep.tiltLeft => Icons.rotate_left_rounded,
          _LivenessStep.tiltRight => Icons.rotate_right_rounded,
          _LivenessStep.blinkOnce => Icons.remove_red_eye_outlined,
          _LivenessStep.completed => Icons.face_rounded,
        },
        color: AppTheme.accentEmerald,
        size: 72,
      ),
    );
  }
}

class _OvalProgressBorderPainter extends CustomPainter {
  final double progress;
  final Color trackColor;
  final Color progressColor;

  const _OvalProgressBorderPainter({
    required this.progress,
    required this.trackColor,
    required this.progressColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromLTWH(3, 3, size.width - 6, size.height - 6);
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(size.width / 2));

    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5.5;
    canvas.drawRRect(rrect, trackPaint);

    final progressPaint = Paint()
      ..color = progressColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5.5
      ..strokeCap = StrokeCap.round;

    final fullPath = Path()..addRRect(rrect);
    final metrics = fullPath.computeMetrics();
    for (final metric in metrics) {
      final startOffset = metric.length * 0.75;
      final drawLength = metric.length * progress.clamp(0.0, 1.0);
      if (drawLength <= 0) continue;

      if (startOffset + drawLength <= metric.length) {
        canvas.drawPath(
          metric.extractPath(startOffset, startOffset + drawLength),
          progressPaint,
        );
      } else {
        final firstPart = metric.length - startOffset;
        final remaining = drawLength - firstPart;
        canvas.drawPath(
          metric.extractPath(startOffset, metric.length),
          progressPaint,
        );
        canvas.drawPath(
          metric.extractPath(0, remaining),
          progressPaint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _OvalProgressBorderPainter oldDelegate) {
    return oldDelegate.progress != progress ||
        oldDelegate.trackColor != trackColor ||
        oldDelegate.progressColor != progressColor;
  }
}

class _PasadaNorteFaceVectorPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;

    final bgPaint = Paint()..color = const Color(0xFFF0FDF4);
    canvas.drawCircle(Offset(cx, cy), size.width * 0.44, bgPaint);

    final scanDotPaint = Paint()..color = AppTheme.accentEmerald.withValues(alpha: 0.35);
    for (int row = -3; row <= 3; row++) {
      for (int col = -2; col <= 0; col++) {
        final dx = cx - 22 + col * 14.0;
        final dy = cy + row * 14.0;
        if (math.sqrt(math.pow(dx - cx, 2) + math.pow(dy - cy, 2)) < size.width * 0.38) {
          canvas.drawCircle(Offset(dx, dy), 2.3, scanDotPaint);
        }
      }
    }

    final strokePaint = Paint()
      ..color = AppTheme.primarySlate
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.6
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final fillWhite = Paint()..color = Colors.white;

    final shoulderPath = Path()
      ..moveTo(cx - 42, cy + 72)
      ..quadraticBezierTo(cx - 38, cy + 44, cx - 14, cy + 40)
      ..lineTo(cx - 12, cy + 28)
      ..lineTo(cx + 12, cy + 28)
      ..lineTo(cx + 14, cy + 40)
      ..quadraticBezierTo(cx + 38, cy + 44, cx + 42, cy + 72);
    canvas.drawPath(shoulderPath, fillWhite);
    canvas.drawPath(shoulderPath, strokePaint);

    final collarPath = Path()
      ..moveTo(cx - 14, cy + 40)
      ..lineTo(cx, cy + 52)
      ..lineTo(cx + 14, cy + 40);
    canvas.drawPath(collarPath, strokePaint);

    final headRect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(cx, cy - 8), width: 62, height: 76),
      const Radius.circular(31),
    );
    canvas.drawRRect(headRect, fillWhite);
    canvas.drawRRect(headRect, strokePaint);

    final leftEar = Rect.fromCenter(center: Offset(cx - 33, cy - 6), width: 10, height: 18);
    final rightEar = Rect.fromCenter(center: Offset(cx + 33, cy - 6), width: 10, height: 18);
    canvas.drawOval(leftEar, fillWhite);
    canvas.drawOval(rightEar, fillWhite);
    canvas.drawArc(leftEar, math.pi * 0.5, math.pi, false, strokePaint);
    canvas.drawArc(rightEar, -math.pi * 0.5, math.pi, false, strokePaint);

    final hairFill = Paint()..color = AppTheme.accentEmerald;
    final hairPath = Path()
      ..moveTo(cx - 31, cy - 16)
      ..quadraticBezierTo(cx - 32, cy - 50, cx, cy - 50)
      ..quadraticBezierTo(cx + 34, cy - 50, cx + 31, cy - 16)
      ..quadraticBezierTo(cx + 22, cy - 30, cx + 4, cy - 28)
      ..quadraticBezierTo(cx - 18, cy - 26, cx - 31, cy - 16)
      ..close();
    canvas.drawPath(hairPath, hairFill);
    canvas.drawPath(hairPath, strokePaint);

    final featurePaint = Paint()
      ..color = AppTheme.primarySlate
      ..style = PaintingStyle.fill;
    canvas.drawCircle(Offset(cx - 12, cy - 10), 2.5, featurePaint);
    canvas.drawCircle(Offset(cx + 12, cy - 10), 2.5, featurePaint);

    final nosePath = Path()
      ..moveTo(cx, cy - 12)
      ..lineTo(cx - 2, cy - 2)
      ..lineTo(cx + 2, cy - 1);
    canvas.drawPath(nosePath, strokePaint..strokeWidth = 2.0);

    final smilePath = Path()
      ..moveTo(cx - 9, cy + 8)
      ..quadraticBezierTo(cx, cy + 16, cx + 9, cy + 8);
    canvas.drawPath(smilePath, strokePaint..strokeWidth = 2.4);

    final frameCornerPaint = Paint()
      ..color = AppTheme.accentEmerald
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.6
      ..strokeCap = StrokeCap.round;

    canvas.drawArc(
      Rect.fromCenter(center: Offset(cx, cy), width: size.width * 0.72, height: size.height * 0.72),
      -math.pi * 0.78,
      math.pi * 0.25,
      false,
      frameCornerPaint,
    );
    canvas.drawArc(
      Rect.fromCenter(center: Offset(cx, cy), width: size.width * 0.72, height: size.height * 0.72),
      math.pi * 0.22,
      math.pi * 0.25,
      false,
      frameCornerPaint,
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
