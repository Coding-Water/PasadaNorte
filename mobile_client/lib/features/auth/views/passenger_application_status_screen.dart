import 'dart:async';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import '../../../core/services/session_cache_service.dart';
import '../../../core/services/supabase_service.dart';
import '../../../core/services/system_notification_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../fare/services/fare_calculator_service.dart';
import '../../rider/views/passenger_service_hub_screen.dart';
import '../models/user_model.dart';
import 'face_scan_screen.dart';
import 'welcome_onboarding_screen.dart';

class PassengerApplicationStatusScreen extends StatefulWidget {
  final String phoneNumber;
  final String fullName;
  final PassengerCategory passengerCategory;
  final String idType;
  final String? idPhotoPath;
  final String? profilePhotoPath;

  const PassengerApplicationStatusScreen({
    super.key,
    required this.phoneNumber,
    required this.fullName,
    this.passengerCategory = PassengerCategory.regular,
    this.idType = 'National ID (PhilID)',
    this.idPhotoPath,
    this.profilePhotoPath,
  });

  @override
  State<PassengerApplicationStatusScreen> createState() =>
      _PassengerApplicationStatusScreenState();
}

class _PassengerApplicationStatusScreenState
    extends State<PassengerApplicationStatusScreen> {
  String _status = 'pending';
  String? _adminNote;
  bool _isRefreshing = false;
  bool _isUploadingId = false;
  Timer? _pollTimer;
  StreamSubscription<List<Map<String, dynamic>>>? _realtimeSub;
  final ImagePicker _picker = ImagePicker();
  String? _reuploadedIdPath;
  bool _idReuploaded = false;
  bool _faceRedone = false;

  bool get _mentionsId {
    final noteLower = (_adminNote ?? '').toLowerCase();
    return noteLower.contains('submitted id') ||
        noteLower.contains('valid id') ||
        noteLower.contains('government id');
  }

  bool get _mentionsFace {
    final noteLower = (_adminNote ?? '').toLowerCase();
    return noteLower.contains('face') ||
        noteLower.contains('bio scan') ||
        noteLower.contains('selfie');
  }

  bool get _showBothResubmit => !_mentionsId && !_mentionsFace;
  bool get _needsIdResubmit => _mentionsId || _showBothResubmit;
  bool get _needsFaceResubmit => _mentionsFace || _showBothResubmit;

  @override
  void initState() {
    super.initState();
    _fetchStatus();
    _pollTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => _fetchStatus(silent: true),
    );
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _realtimeSub?.cancel();
    super.dispose();
  }

  Future<void> _confirmSignOut() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: const Text('Sign Out?'),
        content: const Text(
          'You can sign back in anytime with your phone number to check your verification status.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Stay'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: AppTheme.cancelRed,
              foregroundColor: Colors.white,
            ),
            child: const Text('Sign Out'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await SessionCacheService.clearSession();
    if (!mounted) return;
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (_) => const WelcomeOnboardingScreen()),
      (route) => false,
    );
  }

  void _applyRowUpdate(Map<String, dynamic> row) {
    final newStatus =
        (row['verification_status'] as String?) ?? 'pending';
    final newNote = row['admin_review_note'] as String?;

    final statusChanged = newStatus != _status;
    if (statusChanged) {
      if (newStatus == 'approved') {
        SessionCacheService.saveRiderSession(
          phoneNumber: widget.phoneNumber,
          fullName: widget.fullName,
          idType: widget.idType,
          isPendingReview: false,
        );
        SystemNotificationService.showDriverApplicationNotification(
          title: 'PasadaNorte Application Approved!',
          body:
              'Welcome, ${widget.fullName}! Your passenger verification passed. You can now book rides.',
          payload: 'passenger_approved',
        );
      } else if (newStatus == 're_upload_requested' ||
          newStatus == 'resubmission_requested') {
        SystemNotificationService.showDriverApplicationNotification(
          title: 'PasadaNorte Action Required',
          body: newNote ??
              'Admin requested resubmission of your ID or 1:1 Face Bio Scan.',
          payload: 'passenger_resubmit',
        );
      } else if (newStatus == 'rejected') {
        SystemNotificationService.showDriverApplicationNotification(
          title: 'PasadaNorte Application Rejected',
          body: newNote ?? 'Your passenger application was rejected.',
          payload: 'passenger_rejected',
        );
      }
    }

    if (mounted) {
      setState(() {
        _status = newStatus;
        _adminNote = newNote;
        _isRefreshing = false;
      });
    }
  }

  Future<void> _fetchStatus({bool silent = false}) async {
    if (!silent && mounted) {
      setState(() => _isRefreshing = true);
    }
    final row =
        await SupabaseService.fetchRiderApplicationByPhone(widget.phoneNumber);
    if (!mounted) return;
    if (row != null) {
      _applyRowUpdate(row);
    } else {
      setState(() => _isRefreshing = false);
    }
  }

  Future<void> _reuploadId(ImageSource? source, {bool pickFile = false}) async {
    String? path;
    try {
      if (pickFile) {
        final result = await FilePicker.pickFiles(
          type: FileType.custom,
          allowedExtensions: ['jpg', 'jpeg', 'png', 'pdf'],
        );
        if (result.isNotEmpty && result.first.path != null) {
          path = result.first.path;
        }
      } else if (source != null) {
        final file = await _picker.pickImage(
          source: source,
          maxWidth: 1200,
          imageQuality: 85,
        );
        path = file?.path;
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not open file picker. Please check storage permissions.'),
            backgroundColor: AppTheme.cancelRed,
          ),
        );
      }
      return;
    }

    if (path == null) return;
    setState(() => _isUploadingId = true);

    final allDone = !_needsFaceResubmit || _faceRedone;
    final ok = await SupabaseService.resubmitRiderIdDocument(
      phoneNumber: widget.phoneNumber,
      localPath: path,
      markPending: allDone,
    );

    if (!mounted) return;
    if (!ok) {
      setState(() => _isUploadingId = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('ID upload failed. Check your connection and try again.'),
          backgroundColor: AppTheme.cancelRed,
        ),
      );
      return;
    }

    setState(() {
      _reuploadedIdPath = path;
      _idReuploaded = true;
      _isUploadingId = false;
    });

    if (allDone) {
      _fetchStatus();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'ID uploaded! Now complete Selfie Verification to submit for review.',
          ),
          backgroundColor: AppTheme.accentEmerald,
        ),
      );
    }
  }

  Future<void> _redoFaceScan() async {
    final stillNeedsId = _needsIdResubmit && !_idReuploaded;
    final res = await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => FaceScanScreen(
          phoneNumber: widget.phoneNumber,
          fullName: widget.fullName,
          role: UserRole.rider,
          passengerCategory: widget.passengerCategory,
          idType: widget.idType,
          idPhotoPath: _reuploadedIdPath ?? widget.idPhotoPath ?? '',
          profilePhotoPath: widget.profilePhotoPath,
          isResubmissionRedo: true,
          returnToCallerOnComplete: stillNeedsId,
        ),
      ),
    );
    if (!mounted) return;
    if (stillNeedsId) {
      if (res != null) {
        setState(() => _faceRedone = true);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Selfie completed! Now re-upload your ID above to submit for review.',
            ),
            backgroundColor: AppTheme.accentEmerald,
          ),
        );
      }
      return;
    }
    _fetchStatus();
  }

  void _proceedToPasadaNorte() {
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(
        builder: (context) => PassengerServiceHubScreen(
          fullName: widget.fullName,
          lockedCategory: widget.passengerCategory,
          verifiedIdType: widget.idType,
        ),
      ),
      (route) => false,
    );
  }

  String _friendlyAdminNote(String raw) {
    final trimmed = raw.trim();
    final lower = trimmed.toLowerCase();
    if (lower.contains('1:1 face bio scan') && lower.contains('blurry')) {
      return 'Selfie photo was blurry — please retake in good lighting.';
    }
    return trimmed
        .replaceAll(RegExp(r'1:1 Face Bio Scan', caseSensitive: false), 'Selfie verification')
        .replaceAll(RegExp(r'Blurry or unreadable photo/scan', caseSensitive: false), 'Photo was blurry — please retake in good lighting');
  }

  @override
  Widget build(BuildContext context) {
    final isApproved = _status == 'approved';
    final isResubmit =
        _status == 're_upload_requested' || _status == 'resubmission_requested';
    final isRejected = _status == 'rejected';

    final mentionsId = _mentionsId;
    final mentionsFace = _mentionsFace;
    final showBothResubmit = _showBothResubmit;

    return PopScope(
      canPop: false,
      child: Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        automaticallyImplyLeading: false,
        title: const Text(
          'Passenger Verification Status',
          style: TextStyle(
            color: AppTheme.primarySlate,
            fontWeight: FontWeight.w800,
            fontSize: 18,
          ),
        ),
        actions: [
          IconButton(
            onPressed: _isRefreshing ? null : () => _fetchStatus(),
            tooltip: 'Refresh Status',
            icon: _isRefreshing
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(
                    Icons.refresh_rounded,
                    color: AppTheme.primarySlate,
                  ),
          ),
          IconButton(
            onPressed: _confirmSignOut,
            tooltip: 'Sign Out',
            icon: const Icon(Icons.logout_rounded, color: AppTheme.cancelRed),
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
              child: Column(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              const SizedBox(height: 8),
              if (!isApproved && !isResubmit && !isRejected)
                ClipRRect(
                  borderRadius: BorderRadius.circular(20),
                  child: Image.asset(
                    'assets/images/review_hourglass.jpg',
                    width: 160,
                    height: 160,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => Container(
                      width: 120,
                      height: 120,
                      decoration: BoxDecoration(
                        color: AppTheme.accentEmerald.withValues(alpha: 0.12),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.hourglass_top_rounded,
                        size: 56,
                        color: AppTheme.accentEmerald,
                      ),
                    ),
                  ),
                )
              else
                Container(
                  width: 96,
                  height: 96,
                  decoration: BoxDecoration(
                    color: (isApproved
                            ? AppTheme.accentEmerald
                            : (isResubmit ? Colors.orange : Colors.red))
                        .withValues(alpha: 0.12),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    isApproved
                        ? Icons.verified_user_rounded
                        : (isResubmit
                            ? Icons.assignment_late_rounded
                            : Icons.cancel_rounded),
                    size: 52,
                    color: isApproved
                        ? AppTheme.accentEmerald
                        : (isResubmit ? Colors.orange : Colors.red),
                  ),
                ),
              const SizedBox(height: 20),
              Text(
                isApproved
                    ? 'You Are Verified!'
                    : (isResubmit
                        ? 'Resubmission Required'
                        : (isRejected
                            ? 'Application Rejected'
                            : 'Under Review')),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w800,
                  color: AppTheme.primarySlate,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                isApproved
                    ? 'Your ID and selfie verification passed review. Welcome to PasadaNorte, ${widget.fullName}!'
                    : (isResubmit
                        ? 'Please update the item below so we can finish verifying your account.'
                        : (isRejected
                            ? 'Your registration did not pass verification.'
                            : 'Your ID and selfie are currently being reviewed.')),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 14.5,
                  height: 1.45,
                  color: Colors.grey.shade700,
                ),
              ),
              if (!isApproved && !isResubmit && !isRejected) ...[
                const SizedBox(height: 16),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 14,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFECFDF5),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: AppTheme.accentEmerald.withValues(alpha: 0.35),
                    ),
                  ),
                  child: const Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.schedule_rounded,
                        size: 20,
                        color: AppTheme.accentEmeraldDark,
                      ),
                      SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          'Estimated review time: 1 hour or less.',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: AppTheme.accentEmeraldDark,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  'We\'ll notify you on this device as soon as your account is approved.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: Colors.grey.shade600,
                    height: 1.4,
                  ),
                ),
              ],
              if (_adminNote != null &&
                  _adminNote!.trim().isNotEmpty &&
                  (isResubmit || isRejected)) ...[
                const SizedBox(height: 20),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: isRejected
                        ? const Color(0xFFFEF2F2)
                        : const Color(0xFFFFFBEB),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: isRejected
                          ? Colors.red.shade200
                          : Colors.amber.shade300,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        isRejected
                            ? 'Reason:'
                            : 'What needs updating:',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                          color: isRejected
                              ? Colors.red.shade800
                              : Colors.amber.shade900,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _friendlyAdminNote(_adminNote!),
                        style: const TextStyle(
                          fontSize: 13,
                          height: 1.45,
                          color: AppTheme.primarySlate,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (isResubmit) ...[
                const SizedBox(height: 20),
                if (mentionsId || showBothResubmit) ...[
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              _idReuploaded
                                  ? Icons.check_circle_rounded
                                  : Icons.badge_rounded,
                              size: 20,
                              color: _idReuploaded
                                  ? AppTheme.accentEmerald
                                  : AppTheme.primarySlate,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _idReuploaded
                                    ? '${widget.idType} Re-uploaded'
                                    : 'Re-upload ${widget.idType}',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w700,
                                  color: _idReuploaded
                                      ? AppTheme.accentEmerald
                                      : AppTheme.primarySlate,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        if (_isUploadingId)
                          const Center(child: CircularProgressIndicator())
                        else
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              OutlinedButton.icon(
                                onPressed: () =>
                                    _reuploadId(ImageSource.camera),
                                style: OutlinedButton.styleFrom(
                                  minimumSize: const Size(0, 44),
                                  padding: const EdgeInsets.symmetric(horizontal: 12),
                                ),
                                icon: const Icon(Icons.camera_alt_rounded,
                                    size: 16),
                                label: const Text('Camera'),
                              ),
                              OutlinedButton.icon(
                                onPressed: () =>
                                    _reuploadId(ImageSource.gallery),
                                style: OutlinedButton.styleFrom(
                                  minimumSize: const Size(0, 44),
                                  padding: const EdgeInsets.symmetric(horizontal: 12),
                                ),
                                icon: const Icon(Icons.photo_library_rounded,
                                    size: 16),
                                label: const Text('Gallery'),
                              ),
                              OutlinedButton.icon(
                                onPressed: () =>
                                    _reuploadId(null, pickFile: true),
                                style: OutlinedButton.styleFrom(
                                  minimumSize: const Size(0, 44),
                                  padding: const EdgeInsets.symmetric(horizontal: 12),
                                ),
                                icon: const Icon(Icons.upload_file_rounded,
                                    size: 16),
                                label: const Text('Files'),
                              ),
                            ],
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (mentionsFace || showBothResubmit)
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      onPressed: _redoFaceScan,
                      icon: Icon(
                        _faceRedone
                            ? Icons.check_circle_rounded
                            : Icons.face_retouching_natural_rounded,
                      ),
                      label: Text(
                        _faceRedone
                            ? 'Selfie Completed (Tap to Retake)'
                            : 'Retake Selfie Verification',
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: _faceRedone
                            ? AppTheme.accentEmerald
                            : const Color(0xFFB45309),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: const StadiumBorder(),
                      ),
                    ),
                  ),
              ],
              if (isApproved) ...[
                const SizedBox(height: 24),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    onPressed: _proceedToPasadaNorte,
                    icon: const Icon(Icons.arrow_forward_rounded),
                    label: const Text('Proceed to PasadaNorte'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppTheme.accentEmerald,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      shape: const StadiumBorder(),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
          ),
        ),
      ),
      ),
    );
  }
}
