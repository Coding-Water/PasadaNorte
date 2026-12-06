import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'location_service.dart';
import 'system_notification_service.dart';

class AndroidPermissionsState {
  final bool locationGranted;
  final bool isPreciseLocation;
  final bool notificationsGranted;
  final bool cameraGranted;
  final bool galleryGranted;

  const AndroidPermissionsState({
    required this.locationGranted,
    required this.isPreciseLocation,
    required this.notificationsGranted,
    required this.cameraGranted,
    required this.galleryGranted,
  });

  bool get allGranted =>
      locationGranted && notificationsGranted && cameraGranted && galleryGranted;
}

class AndroidPermissionsService {
  static const String _kLocGranted = 'pn_perm_location_granted';
  static const String _kLocPrecise = 'pn_perm_location_precise';
  static const String _kNotifGranted = 'pn_perm_notif_granted';
  static const String _kCameraGranted = 'pn_perm_camera_granted';
  static const String _kGalleryGranted = 'pn_perm_gallery_granted';
  static const String _kFlowPrompted = 'pn_perm_v4_sequence_prompted';

  static Future<AndroidPermissionsState> getSavedState() async {
    final prefs = await SharedPreferences.getInstance();
    return AndroidPermissionsState(
      locationGranted: prefs.getBool(_kLocGranted) ?? false,
      isPreciseLocation: prefs.getBool(_kLocPrecise) ?? true,
      notificationsGranted: prefs.getBool(_kNotifGranted) ?? false,
      cameraGranted: prefs.getBool(_kCameraGranted) ?? false,
      galleryGranted: prefs.getBool(_kGalleryGranted) ?? false,
    );
  }

  /// Requests real Android OS permissions once without showing duplicate
  /// custom Flutter dialogs that mimic Android system popups.
  /// Camera and Gallery permissions are requested natively on-demand by the
  /// OS when the user opens the camera or photo picker.
  static Future<AndroidPermissionsState> ensureAllPermissionsSequential(
    BuildContext context, {
    bool forceShowAll = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final alreadyPrompted = prefs.getBool(_kFlowPrompted) ?? false;
    final current = await getSavedState();

    if (!forceShowAll && alreadyPrompted) {
      if (current.locationGranted) {
        LocationService.warmUpDeviceGpsLocation();
      }
      return current;
    }

    // 1. Real Android Location permission (asked once by OS)
    bool locGranted = current.locationGranted;
    try {
      LocationPermission perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
      locGranted = perm == LocationPermission.whileInUse ||
          perm == LocationPermission.always;
    } catch (_) {}
    await prefs.setBool(_kLocGranted, locGranted);
    await prefs.setBool(_kLocPrecise, true);
    if (locGranted) {
      LocationService.warmUpDeviceGpsLocation();
    }

    // 2. Real Android Notification permission (no-op if already granted on launch)
    bool notifGranted = current.notificationsGranted;
    try {
      notifGranted = await SystemNotificationService.requestPermission();
    } catch (_) {}
    await prefs.setBool(_kNotifGranted, notifGranted);

    await prefs.setBool(_kFlowPrompted, true);
    return AndroidPermissionsState(
      locationGranted: locGranted,
      isPreciseLocation: true,
      notificationsGranted: notifGranted,
      cameraGranted: current.cameraGranted,
      galleryGranted: current.galleryGranted,
    );
  }

  /// Native Android camera/image_picker plugins request CAMERA permission
  /// directly from the OS when needed — no duplicate custom dialog required.
  static Future<bool> ensureCameraPermission(BuildContext context) async {
    return true;
  }

  /// Native Android photo picker handles gallery/media access directly —
  /// no duplicate custom dialog required.
  static Future<bool> ensureGalleryPermission(BuildContext context) async {
    return true;
  }
}
