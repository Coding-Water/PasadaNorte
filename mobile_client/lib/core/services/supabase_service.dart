import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../features/auth/models/user_model.dart';
import '../../features/fare/services/fare_calculator_service.dart';
import 'driver_stats_service.dart';
import 'face_verification_service.dart';
import 'location_service.dart';
import 'system_notification_service.dart';
import 'toda_queue_service.dart';

class SupabaseService {
  static const String supabaseUrl = 'https://zrkkbknndavvprejskjy.supabase.co';
  static const String supabasePublishableKey =
      'sb_publishable_kMbiVj_on1b8XUdkTKvHmw_urG_F5sz';

  static bool _isConnected = false;
  static bool get isConnected => _isConnected;

  static SupabaseClient? get client =>
      _isConnected ? Supabase.instance.client : null;

  static Future<void> initialize() async {
    try {
      // ignore: deprecated_member_use
      await Supabase.initialize(
        url: supabaseUrl,
        // ignore: deprecated_member_use
        anonKey: supabasePublishableKey,
      ).timeout(const Duration(seconds: 8));
      _isConnected = true;
      getDispatchChannel();
      // Run cloud table sync in the background so runApp() renders the first frame immediately
      syncAllFromSupabase();
    } catch (_) {
      try {
        // Recover if Supabase.instance was already initialized or finished after timeout
        Supabase.instance.client;
        _isConnected = true;
        getDispatchChannel();
      } catch (_) {
        _isConnected = false;
      }
    }
  }

  // Pulls live Fare Guide Table, TODA Terminal Geofences, and 1:1 Face Verification Queue from Supabase PostgreSQL/PostGIS
  static Future<void> syncAllFromSupabase() async {
    if (!_isConnected) return;
    // Allow emulator network stack and DNS (10.0.2.3) a moment to settle on cold start
    await Future.delayed(const Duration(milliseconds: 600));

    final sb = Supabase.instance.client;

    try {
      // 1. Sync Approved Fare Table (Objective 1 & 5b)
      final fareRow = await sb
          .from('fare_guide_table')
          .select()
          .eq('id', 1)
          .maybeSingle()
          .timeout(const Duration(seconds: 4));

      if (fareRow != null) {
        FareCalculatorService.updateFareConfig(
          regularFirstKmFare: (fareRow['regular_first_km_fare'] as num).toDouble(),
          discountedFirstKmFare: (fareRow['discounted_first_km_fare'] as num).toDouble(),
          succeedingKmRate: (fareRow['succeeding_km_rate'] as num).toDouble(),
          fifthKmOnwardRate:
              (fareRow['fifth_km_onward_rate'] as num?)?.toDouble() ?? 5.0,
          baseDistanceKm: (fareRow['base_distance_km'] as num?)?.toDouble() ?? 1.0,
          succeedingDiscountRate:
              (fareRow['statutory_discount_share_rate'] as num?)?.toDouble() ?? 0.0,
          ordinanceLabel: fareRow['ordinance_label'] as String?,
          syncToCloud: false,
        );
      }

      // 2. Sync TODA Terminals & Geofence Radii from Admin Web Portal
      final terminals = await sb
          .from('toda_terminals')
          .select()
          .order('name', ascending: true)
          .timeout(const Duration(seconds: 4));
      TodaQueueService.replaceTerminalsFromSupabase(
        List<Map<String, dynamic>>.from(terminals),
      );

      // 3. Sync 1:1 Face Verification Records (Objective 2 & 5b)
      final usersRows = await sb
          .from('users')
          .select()
          .order('created_at', ascending: false)
          .limit(25)
          .timeout(const Duration(seconds: 4));

      if (usersRows.isNotEmpty) {
        final List<FaceVerificationRecord> fetched = [];
        for (final r in usersRows) {
          final statusStr = (r['verification_status'] as String?) ?? 'pending';
          final status = VerificationStatus.values.firstWhere(
            (e) => e.name == statusStr || (statusStr == 're_upload_requested' && e == VerificationStatus.reUploadRequested),
            orElse: () => VerificationStatus.pending,
          );
          final roleStr = (r['role'] as String?) ?? 'rider';
          final role = roleStr == 'driver' ? UserRole.driver : UserRole.rider;

          fetched.add(
            FaceVerificationRecord(
              id: (r['id'] as String?) ?? 'VER-SB',
              fullName: (r['full_name'] as String?) ?? 'Unknown User',
              phoneNumber: (r['phone_number'] as String?) ?? '',
              role: role,
              idType: (r['id_type'] as String?) ?? 'Government ID',
              similarityScorePercent: (r['ai_similarity_percent'] as num?)?.toDouble() ?? 0.0,
              processingTimeMs: (r['verification_latency_ms'] as num?)?.toInt() ?? 1400,
              status: status,
              adminNote: (r['admin_review_note'] as String?) ?? '',
              timestamp: DateTime.tryParse((r['created_at'] as String?) ?? '') ?? DateTime.now(),
            ),
          );
        }
        FaceVerificationService.verificationQueue
          ..clear()
          ..addAll(fetched);
      }
    } catch (_) {
      // Keeps local state if offline
    }
  }

  // Saves updated Laoag City Fare Guide Table to Supabase
  static Future<void> upsertFareConfig(FareConfig config) async {
    if (!_isConnected) return;
    try {
      await Supabase.instance.client.from('fare_guide_table').upsert({
        'id': 1,
        'ordinance_label': config.ordinanceLabel,
        'regular_first_km_fare': config.regularFirstKmFare,
        'discounted_first_km_fare': config.discountedFirstKmFare,
        'succeeding_km_rate': config.succeedingKmRate,
        'fifth_km_onward_rate': config.fifthKmOnwardRate,
        'base_distance_km': config.baseDistanceKm,
        'statutory_discount_share_rate': config.succeedingDiscountRate,
        'updated_at': DateTime.now().toIso8601String(),
      });
    } catch (e) {
      debugPrint('Supabase upsertFareConfig error: $e');
    }
  }

  // Saves updated TODA Geofence Radius to Supabase PostGIS table
  static Future<void> updateTerminalRadius(String terminalId, double radiusMeters) async {
    if (!_isConnected) return;
    try {
      await Supabase.instance.client
          .from('toda_terminals')
          .update({'radius_meters': radiusMeters})
          .eq('id', terminalId);
    } catch (e) {
      debugPrint('Supabase updateTerminalRadius error: $e');
    }
  }

  /// Syncs driver online/offline duty status, real GPS coordinates, and Pila terminal occupancy.
  static Future<void> setDriverDutyStatus({
    required String phoneNumber,
    required bool isOnline,
    double? lat,
    double? lng,
    String? inPilaTerminalId,
    bool updatePila = false,
  }) async {
    final cleanPhone = phoneNumber.trim();
    if (!_isConnected || cleanPhone.isEmpty) return;
    try {
      await Supabase.instance.client.rpc(
        'set_driver_duty_status',
        params: {
          'p_phone': cleanPhone,
          'p_is_online': isOnline,
          'p_lat': lat,
          'p_lng': lng,
          'p_in_pila_terminal_id': inPilaTerminalId,
          'p_update_pila': updatePila,
        },
      );
    } catch (e) {
      debugPrint('Supabase setDriverDutyStatus error: $e');
    }
  }

  // Local in-memory registry for active session caching (no hardcoded mock accounts)
  static final Map<String, Map<String, dynamic>> _localRegisteredUsers = {};

  // Saves 1:1 Face Verification result to Supabase users + biometric_access_logs tables
  static Future<String?> recordFaceVerification({
    required String fullName,
    required String phoneNumber,
    required UserRole role,
    PassengerCategory passengerCategory = PassengerCategory.regular,
    required String idType,
    required FaceVerificationResult result,
    String? idPhotoPath,
    String? profilePhotoPath,
    bool keepReuploadStatus = false,
  }) async {
    final tagIdType = role == UserRole.rider
        ? '[${passengerCategory.name.toUpperCase()}] $idType'
        : idType;

    // For riders, passengers are reviewed by admin (target: 1 hour or less).
    // When keepReuploadStatus is true (partial resubmission), keep re_upload_requested
    // until all flagged items are completed.
    final verificationStatusStr = keepReuploadStatus
        ? 're_upload_requested'
        : (role == UserRole.rider
            ? 'pending'
            : (result.status == VerificationStatus.reUploadRequested
                ? 're_upload_requested'
                : result.status.name));

    String? uploadedIdPhotoUrl = idPhotoPath;
    String? uploadedProfilePhotoUrl = profilePhotoPath;
    if (_isConnected) {
      final prefix = role == UserRole.rider ? 'rider' : 'driver';
      if (idPhotoPath != null && idPhotoPath.isNotEmpty) {
        uploadedIdPhotoUrl = await _uploadDriverDocument(
          phoneNumber: phoneNumber,
          docType: '${prefix}_id',
          localPathOrName: idPhotoPath,
        );
      }
      if (profilePhotoPath != null &&
          profilePhotoPath.isNotEmpty &&
          !profilePhotoPath.startsWith('assets/')) {
        uploadedProfilePhotoUrl = await _uploadDriverDocument(
          phoneNumber: phoneNumber,
          docType: '${prefix}_live_selfie',
          localPathOrName: profilePhotoPath,
        );
      }
    }

    // Cache locally so instant login works immediately even if Supabase is offline
    _localRegisteredUsers[phoneNumber] = {
      'id': 'local_${DateTime.now().millisecondsSinceEpoch}',
      'phone_number': phoneNumber,
      'full_name': fullName,
      'role': role.name,
      'id_type': tagIdType,
      'ai_similarity_percent': result.similarityScorePercent,
      'verification_latency_ms': result.processingTimeMs,
      'verification_status': verificationStatusStr,
      'admin_review_note': result.decisionNote,
      if (uploadedIdPhotoUrl != null) 'id_photo_url': uploadedIdPhotoUrl,
      if (uploadedProfilePhotoUrl != null)
        'profile_photo_url': uploadedProfilePhotoUrl,
    };

    if (!_isConnected) return _localRegisteredUsers[phoneNumber]!['id'] as String;
    try {
      final inserted = await Supabase.instance.client
          .from('users')
          .upsert({
            'phone_number': phoneNumber,
            'full_name': fullName,
            'role': role.name,
            'id_type': tagIdType,
            'informed_consent_signed': true,
            'informed_consent_timestamp': DateTime.now().toIso8601String(),
            'ai_similarity_percent': result.similarityScorePercent,
            'verification_latency_ms': result.processingTimeMs,
            'verification_status': verificationStatusStr,
            'verification_images_deleted': result.verificationImagesDeleted,
            if (!keepReuploadStatus) 'admin_review_note': result.decisionNote,
            if (uploadedIdPhotoUrl != null && uploadedIdPhotoUrl.isNotEmpty)
              'id_photo_url': uploadedIdPhotoUrl,
            if (uploadedProfilePhotoUrl != null &&
                uploadedProfilePhotoUrl.isNotEmpty)
              'profile_photo_url': uploadedProfilePhotoUrl,
          }, onConflict: 'phone_number')
          .select()
          .maybeSingle();

      // Best-effort update for optional passenger media columns so missing schema
      // columns never break core registration.
      final mediaUpdates = <String, dynamic>{};
      if (uploadedIdPhotoUrl != null && uploadedIdPhotoUrl.isNotEmpty) {
        mediaUpdates['id_photo_url'] = uploadedIdPhotoUrl;
      }
      if (uploadedProfilePhotoUrl != null &&
          uploadedProfilePhotoUrl.isNotEmpty) {
        mediaUpdates['profile_photo_url'] = uploadedProfilePhotoUrl;
      }
      if (mediaUpdates.isNotEmpty) {
        try {
          await Supabase.instance.client
              .from('users')
              .update(mediaUpdates)
              .eq('phone_number', phoneNumber);
        } catch (e) {
          debugPrint('Supabase users media update error: $e');
        }
      }

      if (role != UserRole.rider && result.isApproved) {
        if (uploadedIdPhotoUrl != null &&
            uploadedIdPhotoUrl.isNotEmpty &&
            !uploadedIdPhotoUrl.startsWith('http')) {
          await purgeBiometricStagingImage(
            bucket: 'id-documents',
            path: uploadedIdPhotoUrl,
          );
        }
        if (uploadedProfilePhotoUrl != null &&
            uploadedProfilePhotoUrl.isNotEmpty &&
            !uploadedProfilePhotoUrl.startsWith('http') &&
            !uploadedProfilePhotoUrl.startsWith('assets/')) {
          await purgeBiometricStagingImage(
            bucket: 'biometric-vault',
            path: uploadedProfilePhotoUrl,
          );
        }
      }

      if (inserted != null && inserted['id'] != null) {
        final userId = inserted['id'] as String;
        await Supabase.instance.client.from('biometric_access_logs').insert({
          'target_user_id': userId,
          'action_type': role == UserRole.rider
              ? 'PASSENGER_SUBMITTED_FOR_ADMIN_REVIEW'
              : (result.isApproved
                  ? '1_TO_1_AUTO_APPROVED_IMAGES_PURGED'
                  : 'REFERRED_TO_ADMIN_PORTAL_QUEUE'),
        });
        return userId;
      }
    } catch (e) {
      debugPrint('Supabase registerOrUpdateUser error: $e');
    }
    return _localRegisteredUsers[phoneNumber]!['id'] as String;
  }

  /// Fetches the latest passenger (`users`) record from Supabase for live status polling.
  static Future<Map<String, dynamic>?> fetchRiderApplicationByPhone(
      String phoneNumber) async {
    if (_isConnected) {
      try {
        final row = await Supabase.instance.client
            .from('users')
            .select()
            .eq('phone_number', phoneNumber)
            .maybeSingle();
        if (row != null) {
          _localRegisteredUsers[phoneNumber] = row;
          return row;
        }
      } catch (e) {
        debugPrint('Supabase fetchRiderApplicationByPhone error: $e');
      }
    }
    return _localRegisteredUsers[phoneNumber];
  }

  /// Re-uploads a passenger's ID document after admin requests resubmission.
  static Future<bool> resubmitRiderIdDocument({
    required String phoneNumber,
    required String localPath,
    bool markPending = true,
  }) async {
    String? uploadedUrl = localPath;
    if (_isConnected) {
      uploadedUrl = await _uploadDriverDocument(
        phoneNumber: phoneNumber,
        docType: 'rider_id',
        localPathOrName: localPath,
      );
      if (uploadedUrl == null || uploadedUrl.isEmpty) {
        return false;
      }
      try {
        await Supabase.instance.client.rpc(
          'resubmit_rider_verification',
          params: {
            'p_phone': phoneNumber,
            'p_id_photo_url': uploadedUrl,
            'p_mark_pending': markPending,
          },
        );
      } catch (e) {
        debugPrint('Supabase resubmitRiderIdDocument error: $e');
        return false;
      }
    }
    if (_localRegisteredUsers.containsKey(phoneNumber)) {
      if (markPending) {
        _localRegisteredUsers[phoneNumber]!['verification_status'] = 'pending';
      }
      _localRegisteredUsers[phoneNumber]!['id_photo_url'] = uploadedUrl;
    }
    return true;
  }

  /// Updates a passenger's 1:1 Face Bio Scan result after admin requests resubmission.
  static Future<bool> resubmitRiderFaceScan({
    required String phoneNumber,
    required FaceVerificationResult result,
    bool markPending = true,
  }) async {
    if (_isConnected) {
      try {
        await Supabase.instance.client.rpc(
          'resubmit_rider_verification',
          params: {
            'p_phone': phoneNumber,
            'p_ai_similarity': result.similarityScorePercent,
            'p_latency_ms': result.processingTimeMs,
            'p_mark_pending': markPending,
          },
        );
      } catch (e) {
        debugPrint('Supabase resubmitRiderFaceScan error: $e');
        return false;
      }
    }
    if (_localRegisteredUsers.containsKey(phoneNumber)) {
      if (markPending) {
        _localRegisteredUsers[phoneNumber]!['verification_status'] = 'pending';
      }
      _localRegisteredUsers[phoneNumber]!['ai_similarity_percent'] =
          result.similarityScorePercent;
    }
    return true;
  }

  // Checks if a user account already exists by phone number (queries live Supabase first when connected)
  static Future<Map<String, dynamic>?> findUserByPhone(String phoneNumber) async {
    if (_isConnected) {
      try {
        final row = await Supabase.instance.client
            .from('users')
            .select()
            .eq('phone_number', phoneNumber)
            .maybeSingle();
        if (row != null) {
          _localRegisteredUsers[phoneNumber] = row;
          return row;
        } else {
          _localRegisteredUsers.remove(phoneNumber);
          return null;
        }
      } catch (_) {
        return _localRegisteredUsers[phoneNumber];
      }
    }
    return _localRegisteredUsers[phoneNumber];
  }

  // Local registry of submitted driver applications (no hardcoded mock accounts)
  static final Map<String, Map<String, dynamic>> _localDriverApplications = {};

  static String _guessContentType(String fileName) {
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.doc')) return 'application/msword';
    if (lower.endsWith('.docx')) {
      return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
    }
    if (lower.endsWith('.png')) return 'image/png';
    return 'image/jpeg';
  }

  static Future<String?> _uploadDriverDocument({
    required String phoneNumber,
    required String docType,
    required String? localPathOrName,
  }) async {
    if (localPathOrName == null || localPathOrName.trim().isEmpty) {
      return null;
    }
    if (localPathOrName.startsWith('http') ||
        localPathOrName.startsWith('storage://')) {
      return localPathOrName;
    }
    if (!_isConnected || kIsWeb) return localPathOrName;
    try {
      final file = File(localPathOrName);
      if (!file.existsSync()) return localPathOrName;
      final bytes = await file.readAsBytes();
      final rawName = localPathOrName.split(RegExp(r'[/\\]')).last;
      final safeName = rawName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
      final safePhone = phoneNumber.replaceAll(RegExp(r'[^0-9+]'), '');
      final storagePath =
          'applications/$safePhone/${docType}_${DateTime.now().millisecondsSinceEpoch}_$safeName';
      await Supabase.instance.client.storage
          .from('driver-documents')
          .uploadBinary(
            storagePath,
            bytes,
            fileOptions: FileOptions(
              upsert: false,
              contentType: _guessContentType(safeName),
            ),
          );
      return 'storage://driver-documents/$storagePath';
    } catch (e) {
      debugPrint('Supabase Storage upload failed ($docType): $e');
      return null;
    }
  }

  // Saves comprehensive Laoag City Driver Application & Vehicle Documentation
  static Future<String?> recordDriverApplication({
    required String fullName,
    required String phoneNumber,
    required DateTime birthDate,
    required String licensePhotoUrl,
    required String nbiClearanceUrl,
    required String policeOrBarangayClearanceUrl,
    required String profilePhotoUrl,
    String? fitToWorkCertUrl,
    required String motorcycleBrandModel,
    required int engineDisplacementCc,
    required int modelYear,
    required String plateOrMvFile,
    required String orPhotoUrl,
    required String crPhotoUrl,
    required bool isMotorcycleOwned,
    String? ownerAuthLetterUrl,
    String? ownerIdPhotoUrl,
    Map<String, String>? vehiclePhotos,
    DateTime? licenseExpiryDate,
    DateTime? orcrExpiryDate,
    DateTime? mtopExpiryDate,
    DateTime? nbiExpiryDate,
  }) async {
    // Upload actual files/photos to Supabase Storage when connected
    final uploaded = await Future.wait<String?>([
      _uploadDriverDocument(phoneNumber: phoneNumber, docType: 'license', localPathOrName: licensePhotoUrl),
      _uploadDriverDocument(phoneNumber: phoneNumber, docType: 'nbi', localPathOrName: nbiClearanceUrl),
      _uploadDriverDocument(phoneNumber: phoneNumber, docType: 'clearance', localPathOrName: policeOrBarangayClearanceUrl),
      _uploadDriverDocument(phoneNumber: phoneNumber, docType: 'profile', localPathOrName: profilePhotoUrl),
      _uploadDriverDocument(phoneNumber: phoneNumber, docType: 'fit_to_work', localPathOrName: fitToWorkCertUrl),
      _uploadDriverDocument(phoneNumber: phoneNumber, docType: 'or', localPathOrName: orPhotoUrl),
      _uploadDriverDocument(phoneNumber: phoneNumber, docType: 'cr', localPathOrName: crPhotoUrl),
      _uploadDriverDocument(phoneNumber: phoneNumber, docType: 'owner_auth', localPathOrName: ownerAuthLetterUrl),
      _uploadDriverDocument(phoneNumber: phoneNumber, docType: 'owner_id', localPathOrName: ownerIdPhotoUrl),
      _uploadDriverDocument(phoneNumber: phoneNumber, docType: 'trike_front', localPathOrName: vehiclePhotos?['Front View']),
      _uploadDriverDocument(phoneNumber: phoneNumber, docType: 'trike_back', localPathOrName: vehiclePhotos?['Back View']),
      _uploadDriverDocument(phoneNumber: phoneNumber, docType: 'trike_left', localPathOrName: vehiclePhotos?['Left Side View']),
      _uploadDriverDocument(phoneNumber: phoneNumber, docType: 'trike_right', localPathOrName: vehiclePhotos?['Right Side View']),
    ]);

    final dbRecord = {
      'phone_number': phoneNumber,
      'full_name': fullName,
      'birth_date': birthDate.toIso8601String().split('T').first,
      'age': (DateTime.now().difference(birthDate).inDays / 365.25).floor(),
      'license_photo_url': uploaded[0] ?? licensePhotoUrl,
      'nbi_clearance_url': uploaded[1] ?? nbiClearanceUrl,
      'police_or_barangay_clearance_url': uploaded[2] ?? policeOrBarangayClearanceUrl,
      'profile_photo_url': uploaded[3] ?? profilePhotoUrl,
      'fit_to_work_cert_url': uploaded[4],
      'motorcycle_brand_model': motorcycleBrandModel,
      'engine_displacement_cc': engineDisplacementCc,
      'model_year': modelYear,
      'plate_or_mv_file': plateOrMvFile,
      'or_photo_url': uploaded[5] ?? orPhotoUrl,
      'cr_photo_url': uploaded[6] ?? crPhotoUrl,
      'is_motorcycle_owned': isMotorcycleOwned,
      'owner_authorization_letter_url': uploaded[7],
      'owner_id_photo_url': uploaded[8],
      'vehicle_front_photo_url': uploaded[9],
      'vehicle_back_photo_url': uploaded[10],
      'vehicle_left_photo_url': uploaded[11],
      'vehicle_right_photo_url': uploaded[12],
      if (licenseExpiryDate != null)
        'license_expiry_date': licenseExpiryDate.toIso8601String().split('T').first,
      if (orcrExpiryDate != null)
        'orcr_expiry_date': orcrExpiryDate.toIso8601String().split('T').first,
      if (mtopExpiryDate != null)
        'mtop_expiry_date': mtopExpiryDate.toIso8601String().split('T').first,
      if (nbiExpiryDate != null)
        'nbi_expiry_date': nbiExpiryDate.toIso8601String().split('T').first,
      'application_status': 'submitted',
      'created_at': DateTime.now().toIso8601String(),
    };

    final localId = 'drv_app_${DateTime.now().millisecondsSinceEpoch}';
    _localDriverApplications[phoneNumber] = {
      'id': localId,
      ...dbRecord,
    };

    if (!_isConnected) return localId;
    try {
      final inserted = await Supabase.instance.client
          .from('driver_applications')
          .insert(dbRecord)
          .select()
          .maybeSingle();

      if (inserted != null && inserted['id'] != null) {
        final remoteId = inserted['id'].toString();
        _localDriverApplications[phoneNumber] = {
          ...dbRecord,
          'id': remoteId,
        };
        return remoteId;
      }
    } catch (e) {
      debugPrint('Supabase recordDriverApplication error: $e');
    }
    return localId;
  }

  /// Fetches the latest driver application row for [phoneNumber] from Supabase (or local cache).
  static Future<Map<String, dynamic>?> getDriverApplicationByPhone(
    String phoneNumber,
  ) async {
    if (_isConnected) {
      try {
        final row = await Supabase.instance.client
            .from('driver_applications')
            .select()
            .eq('phone_number', phoneNumber)
            .order('created_at', ascending: false)
            .limit(1)
            .maybeSingle();
        if (row != null) {
          _localDriverApplications[phoneNumber] = row;
          return row;
        }
      } catch (e) {
        debugPrint('Supabase getDriverApplicationByPhone error: $e');
      }
    }
    return _localDriverApplications[phoneNumber];
  }

  /// Uploads any updated document files and resets application_status to 'submitted'.
  static Future<bool> resubmitDriverDocuments({
    required String phoneNumber,
    required Map<String, String> updatedLocalFilesByColumn,
  }) async {
    if (updatedLocalFilesByColumn.isEmpty) return false;

    final Map<String, dynamic> updates = {
      'application_status': 'submitted',
      'admin_notes': 'Driver resubmitted updated documents for MINC review.',
      'updated_at': DateTime.now().toIso8601String(),
    };

    for (final entry in updatedLocalFilesByColumn.entries) {
      final uploaded = await _uploadDriverDocument(
        phoneNumber: phoneNumber,
        docType: entry.key,
        localPathOrName: entry.value,
      );
      if (_isConnected && (uploaded == null || uploaded.isEmpty)) {
        return false;
      }
      updates[entry.key] = uploaded ?? entry.value;
    }

    final cached = _localDriverApplications[phoneNumber];
    if (cached != null) {
      _localDriverApplications[phoneNumber] = {...cached, ...updates};
    }

    if (!_isConnected) return true;
    try {
      final res = await Supabase.instance.client.rpc(
        'resubmit_driver_documents',
        params: {
          'p_phone': phoneNumber,
          'p_updates': updates,
          'p_admin_note': updates['admin_notes'],
        },
      );
      return res == true;
    } catch (e) {
      debugPrint('Supabase resubmitDriverDocuments error: $e');
      return false;
    }
  }

  /// Marks a driver's resubmitted selfie verification as ready for review.
  static Future<bool> resubmitDriverFaceScan({
    required String phoneNumber,
  }) async {
    final updates = <String, dynamic>{
      'application_status': 'submitted',
      'admin_notes': 'Driver completed a new selfie verification for review.',
      'updated_at': DateTime.now().toIso8601String(),
    };
    final cached = _localDriverApplications[phoneNumber];
    if (cached != null) {
      _localDriverApplications[phoneNumber] = {...cached, ...updates};
    }
    if (!_isConnected) return true;
    try {
      final res = await Supabase.instance.client.rpc(
        'resubmit_driver_face_scan',
        params: {'p_phone': phoneNumber},
      );
      return res == true;
    } catch (e) {
      debugPrint('Supabase resubmitDriverFaceScan error: $e');
      return false;
    }
  }

  // Updates Admin decision (Approve / Reject / Ask Clearer Photos) in Supabase
  static Future<void> updateAdminReviewDecision({
    required String phoneNumber,
    required VerificationStatus newStatus,
    required String adminNote,
  }) async {
    if (!_isConnected) return;
    try {
      final dbStatus = newStatus == VerificationStatus.reUploadRequested
          ? 're_upload_requested'
          : newStatus.name;

      final updated = await Supabase.instance.client
          .from('users')
          .update({
            'verification_status': dbStatus,
            'verification_images_deleted': newStatus == VerificationStatus.approved,
            'admin_review_note': adminNote,
          })
          .eq('phone_number', phoneNumber)
          .select()
          .maybeSingle();

      if (updated != null && updated['id'] != null) {
        await Supabase.instance.client.from('biometric_access_logs').insert({
          'target_user_id': updated['id'],
          'action_type': 'ADMIN_REVIEW_${dbStatus.toUpperCase()}',
        });
      }
    } catch (e) {
      debugPrint('Supabase updateRiderReviewStatus error: $e');
    }
  }

  // 1. Broadcasts live Driver GPS telemetry to Supabase active_rides table with velocity sanity checks
  static Future<bool> broadcastDriverTelemetry({
    required String rideId,
    required double latitude,
    required double longitude,
    required double heading,
    required String stage,
    bool? isMocked,
  }) async {
    // Velocity Sanity Check (Pillar 5): Reject impossible speed jumps / teleportation (> 80 km/h)
    final isPhysicallyPlausible = LocationService.validateGpsVelocitySanity(
      newLat: latitude,
      newLng: longitude,
    );
    if (!isPhysicallyPlausible) {
      return false; // Suppress erratic GPS sensor glitch
    }

    if (!_isConnected) return false;

    // Resilience: Retry with exponential backoff on intermittent network drops
    for (int attempt = 1; attempt <= 3; attempt++) {
      try {
        final payload = <String, dynamic>{
          'ride_id': rideId,
          'latitude': latitude,
          'longitude': longitude,
          'heading': heading,
          'stage': stage,
          'updated_at': DateTime.now().toIso8601String(),
        };
        if (isMocked != null) {
          payload['is_mocked'] = isMocked;
        }
        await Supabase.instance.client
            .from('driver_telemetry')
            .upsert(payload, onConflict: 'ride_id');
        return true;
      } catch (_) {
        if (attempt < 3) {
          await Future.delayed(Duration(milliseconds: 250 * attempt));
        }
      }
    }
    return false;
  }

  // 2. Broadcasts Red Alert / Emergency SOS to Laoag PNP & TODA Admin Portal
  static Future<bool> broadcastSosAlert({
    required String driverName,
    required double latitude,
    required double longitude,
    String reason = 'DRIVER_TRIGGERED_EMERGENCY_SOS',
  }) async {
    if (!_isConnected) return true; // Graceful fallback
    try {
      await Supabase.instance.client.from('emergency_sos_alerts').insert({
        'driver_name': driverName,
        'latitude': latitude,
        'longitude': longitude,
        'alert_reason': reason,
        'status': 'ACTIVE_DISPATCHED',
        'created_at': DateTime.now().toIso8601String(),
      });
      return true;
    } catch (_) {
      return true;
    }
  }

  static String? lastWriteError;

  // 3. Records completed trip to Supabase paratransit analytics
  static Future<bool> recordCompletedTrip({
    required String driverName,
    required double fare,
    required double distanceKm,
    required String passengerName,
    required String paymentMethod,
    required String destination,
    double? dropoffLat,
    double? dropoffLng,
  }) async {
    if (!_isConnected) return false;
    try {
      await Supabase.instance.client.from('completed_trips').insert({
        'driver_name': driverName,
        'fare_amount': fare,
        'distance_km': distanceKm,
        'passenger_name': passengerName,
        'payment_method': paymentMethod,
        'dropoff_location': destination,
        if (dropoffLat != null) 'dropoff_lat': dropoffLat,
        if (dropoffLng != null) 'dropoff_lng': dropoffLng,
        'completed_at': DateTime.now().toIso8601String(),
      });
      lastWriteError = null;
      return true;
    } catch (e) {
      lastWriteError = e.toString();
      debugPrint('Supabase recordCompletedTrip error: $e');
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // PILLAR 3: PRIVACY & SECURE STORAGE SENTINEL (RA 10173 & NPC CIRCULAR 2023-03)
  // ---------------------------------------------------------------------------

  /// Generates a time-expiring signed URL (default 300 seconds / 5 minutes)
  /// from a private Supabase Storage bucket (e.g. 'id-documents', 'biometric-vault').
  /// Prevents exposing government IDs and face photos via public CDN URLs.
  static Future<String?> createPrivateDocumentSignedUrl({
    required String bucket,
    required String path,
    int expiresInSeconds = 300,
  }) async {
    if (!_isConnected) return null;
    try {
      final signedUrl = await Supabase.instance.client.storage
          .from(bucket)
          .createSignedUrl(path, expiresInSeconds);
      return signedUrl;
    } catch (_) {
      return null;
    }
  }

  /// Resolves a stored `storage://<bucket>/<path>` or `https://...` document URL
  /// into a displayable HTTPS URL (1-hour signed URL for private storage buckets).
  static Future<String?> resolveDocumentDisplayUrl(String? rawUrl) async {
    final trimmed = (rawUrl ?? '').trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed;
    }
    if (trimmed.startsWith('storage://')) {
      final rest = trimmed.substring('storage://'.length);
      final slash = rest.indexOf('/');
      if (slash <= 0 || slash >= rest.length - 1) return null;
      final bucket = rest.substring(0, slash);
      final path = rest.substring(slash + 1);
      return createPrivateDocumentSignedUrl(
        bucket: bucket,
        path: path,
        expiresInSeconds: 3600,
      );
    }
    return null;
  }

  /// Explicitly purges raw biometric capture image from private storage
  /// immediately upon approval or admin decision (NPC Circular No. 2023-03).
  static Future<bool> purgeBiometricStagingImage({
    required String bucket,
    required String path,
  }) async {
    if (!_isConnected) return true;
    try {
      await Supabase.instance.client.storage.from(bucket).remove([path]);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Appends an access/review audit entry to biometric_access_logs
  static Future<void> logBiometricAccess({
    required String targetUserId,
    required String actionType,
  }) async {
    if (!_isConnected) return;
    try {
      await Supabase.instance.client.from('biometric_access_logs').insert({
        'target_user_id': targetUserId,
        'action_type': actionType,
        'logged_at': DateTime.now().toIso8601String(),
      });
    } catch (e) {
      debugPrint('Supabase logBiometricAccess error: $e');
    }
  }

  static RealtimeChannel? _dispatchChannel;
  static int _dispatchChannelVersion = 0;
  static const int _kRequiredDispatchVersion = 3;
  static bool _isDispatchSubscribed = false;
  static Completer<void>? _dispatchSubscribeCompleter;
  static final ValueNotifier<Map<String, dynamic>?> activeRenewalAlertNotifier =
      ValueNotifier<Map<String, dynamic>?>(null);
  static final ValueNotifier<List<Map<String, dynamic>>> tripChatNotifier =
      ValueNotifier<List<Map<String, dynamic>>>([]);
  static final StreamController<Map<String, dynamic>> _tripChatStreamController =
      StreamController<Map<String, dynamic>>.broadcast();
  static final StreamController<Map<String, dynamic>> _tripCallSignalStreamController =
      StreamController<Map<String, dynamic>>.broadcast();
  static final StreamController<Map<String, dynamic>> _tripStageUpdateStreamController =
      StreamController<Map<String, dynamic>>.broadcast();
  static bool? debugForceOnlineForCall;
  static String? lastLaunchedTelUri;
  static final StreamController<Map<String, dynamic>> _rideAcceptedStreamController =
      StreamController<Map<String, dynamic>>.broadcast();
  static final StreamController<Map<String, dynamic>> _rideRequestedStreamController =
      StreamController<Map<String, dynamic>>.broadcast();
  static final StreamController<Map<String, dynamic>> _renewalNoticeStreamController =
      StreamController<Map<String, dynamic>>.broadcast();

  /// Reactive stream for ride acceptance events
  static Stream<Map<String, dynamic>> get onRideAccepted =>
      _rideAcceptedStreamController.stream;

  /// Reactive stream for incoming ride requests (Passenger -> Drivers)
  static Stream<Map<String, dynamic>> get onRideRequested =>
      _rideRequestedStreamController.stream;

  /// Reactive stream for admin document renewal / grace-period notices
  static Stream<Map<String, dynamic>> get onDocumentRenewalNotice =>
      _renewalNoticeStreamController.stream;

  /// Syncs an incoming renewal notice payload into local driver state and fires notification.
  static Future<void> handleIncomingRenewalNotice(
    Map<String, dynamic> payload, {
    String? currentDriverPhone,
    String? currentDriverName,
  }) async {
    final targetPhone = (payload['phone_number'] ?? '').toString().trim();
    final targetName = (payload['driver_name'] ?? '').toString().trim();
    final matchesPhone = currentDriverPhone == null ||
        currentDriverPhone.isEmpty ||
        targetPhone.isEmpty ||
        targetPhone == currentDriverPhone;
    final matchesName = currentDriverName == null ||
        currentDriverName.isEmpty ||
        targetName.isEmpty ||
        targetName.toLowerCase().contains(currentDriverName.toLowerCase()) ||
        currentDriverName.toLowerCase().contains(targetName.toLowerCase());

    if (!matchesPhone && !matchesName) return;

    if (targetPhone.isNotEmpty && _localDriverApplications.containsKey(targetPhone)) {
      _localDriverApplications[targetPhone] = {
        ..._localDriverApplications[targetPhone]!,
        'renewal_grace_until': payload['grace_until'],
        'renewal_notice_sent_at': DateTime.now().toIso8601String(),
        'renewal_notice_message': payload['message'],
      };
    }

    activeRenewalAlertNotifier.value = payload;
    _renewalNoticeStreamController.add(payload);

    final graceDays = (payload['grace_days'] as num?)?.toInt() ?? 14;
    final graceUntilStr = (payload['grace_until'] ?? '').toString().split('T').first;
    final docsRaw = (payload['expired_docs'] as List?) ?? const [];
    final docNames = docsRaw.isEmpty
        ? "Professional Driver's License, LTO OR/CR"
        : docsRaw.map((d) => (d is Map ? d['label'] : d).toString()).join(', ');

    await SystemNotificationService.notifyDriverDocumentRenewalGrace(
      driverName: targetName.isNotEmpty ? targetName : (currentDriverName ?? 'Driver'),
      documentsSummary: docNames,
      graceDays: graceDays,
      graceDeadlineLabel: graceUntilStr.isNotEmpty ? graceUntilStr : '$graceDays days',
    );
  }

  /// Submits renewed documents from the mobile driver app for MINC Admin review.
  /// Moves local state to `on_review` (Yellow) and broadcasts `document_renewal_submitted`.
  static Future<void> submitRenewedDriverDocuments({
    required String phoneNumber,
    required String driverName,
    required Map<String, String> renewedFileNames,
  }) async {
    final existing = activeRenewalAlertNotifier.value ?? <String, dynamic>{};
    final onReviewPayload = <String, dynamic>{
      ...existing,
      'phone_number': phoneNumber,
      'driver_name': driverName,
      'renewal_status': 'on_review',
      'renewed_files': renewedFileNames,
      'submitted_at': DateTime.now().toIso8601String(),
    };

    if (_localDriverApplications.containsKey(phoneNumber)) {
      _localDriverApplications[phoneNumber] = {
        ..._localDriverApplications[phoneNumber]!,
        'renewal_status': 'on_review',
        'renewed_files': renewedFileNames,
      };
    }
    activeRenewalAlertNotifier.value = onReviewPayload;

    if (_isConnected && phoneNumber.isNotEmpty) {
      try {
        await Supabase.instance.client.rpc(
          'submit_driver_renewal_documents',
          params: {
            'p_phone': phoneNumber,
            'p_message':
                'ON_REVIEW: Driver submitted renewed files (${renewedFileNames.values.join(', ')})',
          },
        );
      } catch (e) {
        debugPrint('Supabase submitRenewedDriverDocuments error: $e');
      }
      try {
        final channel = getDispatchChannel();
        await channel?.sendBroadcastMessage(
          event: 'document_renewal_submitted',
          payload: {
            'phone_number': phoneNumber,
            'driver_name': driverName,
            'renewed_files': renewedFileNames,
            'submitted_at': DateTime.now().toIso8601String(),
          },
        );
      } catch (e) {
        debugPrint('Supabase broadcast document_renewal_submitted error: $e');
      }
    }
  }

  /// Handles `document_renewal_approved` from web_client MINC Admin.
  /// Clears the yellow On Review ping & unlocks passenger acceptance.
  static Future<void> handleIncomingRenewalApproved(
    Map<String, dynamic> payload,
  ) async {
    final phone = (payload['phone_number'] ?? '').toString().trim();
    final validUntil = (payload['valid_until'] ??
            DateTime.now().add(const Duration(days: 365)).toIso8601String().split('T').first)
        .toString();

    if (phone.isNotEmpty && _localDriverApplications.containsKey(phone)) {
      _localDriverApplications[phone] = {
        ..._localDriverApplications[phone]!,
        'license_expiry_date': validUntil,
        'orcr_expiry_date': validUntil,
        'mtop_expiry_date': validUntil,
        'nbi_expiry_date': validUntil,
        'renewal_grace_until': null,
        'renewal_notice_sent_at': null,
        'renewal_notice_message': null,
        'renewal_status': 'approved',
        'application_status': 'approved',
      };
    }

    DriverStatsService.isFranchiseActive = true;
    DriverStatsService.lastInspectionStatus = 'Passed (MINC Verified)';
    activeRenewalAlertNotifier.value = null;

    await SystemNotificationService.showDriverApplicationNotification(
      title: 'Renewed Documents Approved! ✅',
      body: 'MINC Admin approved your renewed documents. You can now go online and accept passengers.',
      payload: 'document_renewal_approved',
    );
  }

  /// Initializes or retrieves the shared Supabase Realtime dispatch channel
  static RealtimeChannel? getDispatchChannel() {
    if (!_isConnected) {
      try {
        Supabase.instance.client;
        _isConnected = true;
      } catch (_) {
        return null;
      }
    }
    if (_dispatchChannel != null &&
        _dispatchChannelVersion == _kRequiredDispatchVersion) {
      return _dispatchChannel;
    }
    try {
      final sb = Supabase.instance.client;
      if (_dispatchChannel != null) {
        try {
          sb.removeChannel(_dispatchChannel!);
        } catch (_) {}
        _dispatchChannel = null;
      }
      _isDispatchSubscribed = false;
      _dispatchSubscribeCompleter = Completer<void>();
      _dispatchChannelVersion = _kRequiredDispatchVersion;
      _dispatchChannel = sb.channel('rides_dispatch');
      _dispatchChannel
          ?.onBroadcast(
            event: 'ride_accepted',
            callback: (payload) {
              _rideAcceptedStreamController.add(payload);
            },
          )
          .onBroadcast(
            event: 'ride_requested',
            callback: (payload) {
              _rideRequestedStreamController.add(payload);
            },
          )
          .onBroadcast(
            event: 'document_renewal_notice',
            callback: (payload) {
              handleIncomingRenewalNotice(payload);
            },
          )
          .onBroadcast(
            event: 'document_renewal_approved',
            callback: (payload) {
              handleIncomingRenewalApproved(payload);
            },
          )
          .onBroadcast(
            event: 'trip_chat',
            callback: (payload) {
              handleIncomingTripChat(payload);
            },
          )
          .onBroadcast(
            event: 'trip_call_signal',
            callback: (payload) {
              handleIncomingTripCallSignal(payload);
            },
          )
          .onBroadcast(
            event: 'trip_stage_update',
            callback: (payload) {
              _tripStageUpdateStreamController.add(payload);
            },
          )
          .subscribe((status, [error]) {
        if (status == RealtimeSubscribeStatus.subscribed) {
          _isDispatchSubscribed = true;
          if (_dispatchSubscribeCompleter != null &&
              !_dispatchSubscribeCompleter!.isCompleted) {
            _dispatchSubscribeCompleter!.complete();
          }
        }
      });
      return _dispatchChannel;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _sendOnDispatchChannel({
    required String event,
    required Map<String, dynamic> payload,
  }) async {
    final channel = getDispatchChannel();
    if (channel == null) return;
    if (!_isDispatchSubscribed && _dispatchSubscribeCompleter != null) {
      try {
        await _dispatchSubscribeCompleter!.future
            .timeout(const Duration(milliseconds: 1500));
      } catch (_) {}
    }
    await channel.sendBroadcastMessage(
      event: event,
      payload: payload,
    );
  }

  static Stream<Map<String, dynamic>> get onTripChatMessage =>
      _tripChatStreamController.stream;

  static Stream<Map<String, dynamic>> get onTripCallSignal =>
      _tripCallSignalStreamController.stream;

  static Stream<Map<String, dynamic>> get onTripStageUpdate =>
      _tripStageUpdateStreamController.stream;

  static Future<void> broadcastTripStageUpdate({
    required String stage,
    String? driverName,
    String? reason,
    double? lat,
    double? lng,
    String? rideId,
    Map<String, dynamic>? extra,
  }) async {
    final payload = <String, dynamic>{
      'stage': stage,
      if (rideId != null && rideId.isNotEmpty) 'ride_id': rideId,
      if (driverName != null) 'driver_name': driverName,
      if (reason != null) 'reason': reason,
      if (lat != null) 'lat': lat,
      if (lng != null) 'lng': lng,
      'updated_at': DateTime.now().toIso8601String(),
      if (extra != null) ...extra,
    };
    _tripStageUpdateStreamController.add(payload);
    try {
      await _sendOnDispatchChannel(
        event: 'trip_stage_update',
        payload: payload,
      );
    } catch (e) {
      debugPrint('Supabase broadcastTripStageUpdate error: $e');
    }
  }

  static void handleIncomingTripChat(Map<String, dynamic> payload) {
    final msgId = (payload['id'] ?? '').toString();
    final current = List<Map<String, dynamic>>.from(tripChatNotifier.value);
    if (msgId.isNotEmpty && current.any((m) => m['id'] == msgId)) {
      return;
    }
    final normalized = <String, dynamic>{
      'id': msgId.isEmpty ? 'msg_${DateTime.now().microsecondsSinceEpoch}' : msgId,
      if (payload['ride_id'] != null) 'ride_id': payload['ride_id'].toString(),
      'sender': (payload['sender'] ?? 'passenger').toString(),
      'sender_name': (payload['sender_name'] ?? '').toString(),
      'text': (payload['text'] ?? '').toString(),
      'time': (payload['time'] ?? 'Now').toString(),
    };
    current.add(normalized);
    tripChatNotifier.value = current;
    _tripChatStreamController.add(normalized);
  }

  static Future<void> sendTripChatMessage({
    required String senderRole,
    required String senderName,
    required String text,
    String? timeLabel,
    String? rideId,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final payload = <String, dynamic>{
      'id': 'msg_${DateTime.now().microsecondsSinceEpoch}',
      if (rideId != null && rideId.isNotEmpty) 'ride_id': rideId,
      'sender': senderRole,
      'sender_name': senderName,
      'text': trimmed,
      'time': timeLabel ?? 'Now',
    };
    handleIncomingTripChat(payload);
    try {
      await _sendOnDispatchChannel(
        event: 'trip_chat',
        payload: payload,
      );
    } catch (e) {
      debugPrint('Supabase sendTripChatMessage error: $e');
    }
  }

  static void handleIncomingTripCallSignal(Map<String, dynamic> payload) {
    _tripCallSignalStreamController.add(payload);
  }

  static Future<void> sendTripCallSignal({
    required String callerRole,
    required String callerName,
    required String callerPhone,
    required String state,
    String? rideId,
    Map<String, dynamic>? webrtcData,
  }) async {
    final payload = <String, dynamic>{
      if (rideId != null && rideId.isNotEmpty) 'ride_id': rideId,
      'caller_role': callerRole,
      'caller_name': callerName,
      'caller_phone': callerPhone,
      'state': state,
      if (webrtcData != null) 'webrtc': webrtcData,
      'sent_at': DateTime.now().toIso8601String(),
    };
    _tripCallSignalStreamController.add(payload);
    try {
      await _sendOnDispatchChannel(
        event: 'trip_call_signal',
        payload: payload,
      );
    } catch (e) {
      debugPrint('Supabase sendTripCallSignal error: $e');
    }
  }

  /// Checks whether Wi-Fi or mobile data is available for an in-app VoIP call.
  /// Returns `false` only when the device has no Wi-Fi/data connectivity,
  /// triggering automatic fallback to the cellular phone dialer (`tel:`).
  static Future<bool> hasWifiOrDataForCall() async {
    if (debugForceOnlineForCall != null) {
      return debugForceOnlineForCall!;
    }
    if (_isConnected) return true;
    try {
      final result = await InternetAddress.lookup('supabase.co')
          .timeout(const Duration(seconds: 2));
      return result.isNotEmpty && result.first.rawAddress.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Launches the native mobile phone dialer (`tel:<phone>`).
  /// Returns `false` without dialing if [rawPhone] has no digits.
  static Future<bool> launchCellularPhoneCall(String rawPhone) async {
    final clean = rawPhone.replaceAll(RegExp(r'[^0-9+]'), '');
    if (clean.isEmpty) return false;
    final uri = Uri(scheme: 'tel', path: clean);
    lastLaunchedTelUri = uri.toString();
    if (debugForceOnlineForCall != null) {
      unawaited(
        launchUrl(uri, mode: LaunchMode.externalApplication)
            .catchError((_) => false),
      );
      return true;
    }
    try {
      final opened = await launchUrl(uri, mode: LaunchMode.externalApplication)
          .catchError((_) => false);
      if (opened) return true;
      return await launchUrl(uri, mode: LaunchMode.platformDefault)
          .catchError((_) => false);
    } catch (_) {
      return false;
    }
  }

  /// Atomically claims a ride request in Supabase so two drivers cannot accept the same ride.
  static Future<bool> claimRideRequest({
    required String rideId,
    required String driverPhone,
    required String driverName,
  }) async {
    if (!_isConnected || rideId.trim().isEmpty) return true;
    try {
      final claimed = await Supabase.instance.client.rpc(
        'claim_ride_request',
        params: {
          'p_ride_id': rideId,
          'p_driver_phone': driverPhone,
          'p_driver_name': driverName,
        },
      );
      return claimed == true;
    } catch (e) {
      debugPrint('Supabase claimRideRequest error: $e');
      return false;
    }
  }

  /// Broadcasts ride request from passenger to online drivers via Supabase Realtime
  static Future<String> broadcastRideRequest({
    required String passengerName,
    String? passengerPhone,
    required String pickupName,
    required double pickupLat,
    required double pickupLng,
    required String dropoffName,
    required double dropoffLat,
    required double dropoffLng,
    required double fare,
    double? regularFare,
    required double distanceKm,
    required String passengerCategory,
    required String paymentMethod,
    String? deliveryNotes,
    String? rideId,
  }) async {
    final effectiveRideId = rideId ?? 'RIDE_${DateTime.now().millisecondsSinceEpoch}';
    final payload = <String, dynamic>{
      'ride_id': effectiveRideId,
      'passenger_name': passengerName,
      if (passengerPhone != null && passengerPhone.trim().isNotEmpty)
        'passenger_phone': passengerPhone.trim(),
      'pickup_name': pickupName,
      'pickup_lat': pickupLat,
      'pickup_lng': pickupLng,
      'dropoff_name': dropoffName,
      'dropoff_lat': dropoffLat,
      'dropoff_lng': dropoffLng,
      'fare': fare,
      'regular_fare': regularFare ?? fare,
      'distance_km': distanceKm,
      'passenger_category': passengerCategory,
      'payment_method': paymentMethod,
      'delivery_notes': deliveryNotes,
      'requested_at': DateTime.now().toIso8601String(),
    };

    if (_isConnected) {
      try {
        await Supabase.instance.client.from('ride_requests').insert({
          'id': effectiveRideId,
          'passenger_name': passengerName,
          'pickup_name': pickupName,
          'pickup_lat': pickupLat,
          'pickup_lng': pickupLng,
          'dropoff_name': dropoffName,
          'dropoff_lat': dropoffLat,
          'dropoff_lng': dropoffLng,
          'regular_fare': regularFare ?? fare,
          'discounted_fare': fare,
          'distance_km': distanceKm,
          'passenger_category': passengerCategory,
          'payment_method': paymentMethod,
          'delivery_notes': deliveryNotes,
        });
      } catch (e) {
        lastWriteError = e.toString();
        debugPrint('Supabase ride_requests insert error: $e');
      }
    }

    // 1. Local in-app stream dispatch (instantaneous reactivity if testing locally)
    _rideRequestedStreamController.add(payload);

    // 2. Realtime WebSocket broadcast across network
    try {
      await _sendOnDispatchChannel(
        event: 'ride_requested',
        payload: payload,
      );
    } catch (e) {
      debugPrint('Supabase broadcastRideRequested error: $e');
    }
    return effectiveRideId;
  }

  /// Broadcasts ride acceptance from DriverMapDutyScreen to connected passengers via Supabase Realtime
  static Future<void> broadcastRideAccepted({
    required String driverName,
    required String todaName,
    required String bodyNumber,
    required String plateNumber,
    required String phone,
    required String vehicleHeadline,
    required double driverLat,
    required double driverLng,
    Map<String, dynamic>? extra,
  }) async {
    final payload = <String, dynamic>{
      'driver_name': driverName,
      'toda': todaName,
      'body_number': bodyNumber,
      'plate_number': plateNumber,
      'phone': phone,
      'vehicle_headline': vehicleHeadline,
      'driver_lat': driverLat,
      'driver_lng': driverLng,
      'accepted_at': DateTime.now().toIso8601String(),
      if (extra != null) ...extra,
    };

    // 1. Local in-app stream dispatch (instantaneous UI reactivity)
    _rideAcceptedStreamController.add(payload);

    // 2. Realtime WebSocket broadcast across network
    try {
      await _sendOnDispatchChannel(
        event: 'ride_accepted',
        payload: payload,
      );
    } catch (e) {
      debugPrint('Supabase broadcastRideAccepted error: $e');
    }
  }
}
