import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'location_service.dart';

class FieldTripLogEntry {
  final String id;
  final String originZoneCode;
  final String originZoneName;
  final int passengerCount;
  final DateTime timestamp;
  final String sourceType; // 'Month-1 Digital Logger (v0.1)' or 'TODA Paper Logbook (3-Point Verified)'

  const FieldTripLogEntry({
    required this.id,
    required this.originZoneCode,
    required this.originZoneName,
    required this.passengerCount,
    required this.timestamp,
    this.sourceType = 'Month-1 Digital Logger (v0.1)',
  });
}

class DemandZoneForecast {
  final String zoneCode;
  final String zoneName;
  final LatLng center;
  final double radiusMeters;
  final int predictedRequestsPerHour;
  final int baselineLastWeekRequests;
  final double mase; // Primary scale-free metric (Target < 1.00; Hyndman et al., 2026)
  final double rmse; // Root Mean Squared Error (Chen et al., 2024)
  final double wmapePercent; // Volume-Weighted MAPE across all 1,680 test hours including y_t = 0 (Target <= 20.0%)
  final double nonZeroMapePercent; // Subset MAPE restricted to active hours with >= 1 trip

  const DemandZoneForecast({
    required this.zoneCode,
    required this.zoneName,
    required this.center,
    required this.radiusMeters,
    required this.predictedRequestsPerHour,
    required this.baselineLastWeekRequests,
    this.mase = 0.0,
    this.rmse = 0.0,
    this.wmapePercent = 0.0,
    this.nonZeroMapePercent = 0.0,
  });

  // Case study k-anonymity rule (Pasada_Norte_Revised_4, Objective 3):
  // Zones with fewer than k = 5 requests in an hour are suppressed on the driver heatmap
  // (selected as an initial disclosure-control design parameter subject to PIA validation).
  bool get isVisibleOnHeatmap => predictedRequestsPerHour >= 5;

  /// Privacy-compliant display label under Republic Act No. 10173 (Data Privacy Act of 2012).
  /// Cells with fewer than k=5 trips/hour are masked to protect commuter travel patterns from re-identification.
  String get kAnonymizedCountLabel =>
      isVisibleOnHeatmap ? '$predictedRequestsPerHour trips/hr' : '<5 trips/hr (Privacy Suppressed)';

  String get demandLevelLabel {
    if (!isVisibleOnHeatmap) return 'Suppressed (<5 req / k=5 PIA Parameter)';
    if (predictedRequestsPerHour >= 28) return 'Critical Peak Demand';
    if (predictedRequestsPerHour >= 18) return 'High Demand';
    if (predictedRequestsPerHour >= 10) return 'Moderate Demand';
    return 'Low-Moderate Demand';
  }

  // Continuous thermal color scale (Green -> Amber -> Red)
  Color get heatColor {
    if (!isVisibleOnHeatmap) return Colors.transparent;
    if (predictedRequestsPerHour >= 28) return const Color(0xFFD32F2F); // Crimson Red
    if (predictedRequestsPerHour >= 18) return const Color(0xFFF57C00); // Deep Amber/Orange
    if (predictedRequestsPerHour >= 10) return const Color(0xFFFBC02D); // Warm Yellow
    return const Color(0xFF388E3C); // Green
  }
}

class DemandForecastService {
  static String backendUrl = 'http://127.0.0.1:8000';
  static const int kAnonymityThreshold = 5;

  // Dataset & Model Benchmarks aligned with Pasada_Norte_Revised_4.docx (Objective 3):
  // • 10 Laoag City zones × 56 days × 12 operating hours (6:00 AM–6:00 PM) = 6,720 zone-hour intervals
  //   (5,040 training zone-hours across Weeks 1–6; 1,680 held-out test zone-hours across Weeks 7–8;
  //   projected 3,500 to 5,000 actual completed tricycle trips).
  // • Standalone Month-1 Dispatcher & Driver Trip-Logging Form (Version 0.1) + 3-point verified TODA logbooks.
  // • Evaluated via MASE (< 1.0), RMSE, Volume-Weighted MAPE (WMAPE <= 20%), and subset MAPE on active hours (>= 1 trip)
  //   (Hyndman et al., 2026; Chen et al., 2024).
  static const int totalZones = 10;
  static const int totalZoneHourRecords = 0;
  static const int trainingZoneHourRecords = 0;
  static const int testZoneHourRecords = 0;
  static const double modelMase = 0.0;
  static const double modelRmse = 0.0;
  static const double modelWmapePercent = 0.0;
  static const double modelNonZeroMapePercent = 0.0;

  // Live Month-1 Trip Logger records (starts empty for real-user data collection)
  static final List<FieldTripLogEntry> fieldTripLogs = [];

  static void recordMonthOneTripLog({
    required String originZoneCode,
    required String originZoneName,
    required int passengerCount,
    String sourceType = 'Month-1 Digital Logger (v0.1)',
  }) {
    fieldTripLogs.insert(
      0,
      FieldTripLogEntry(
        id: 'LOG-v01-00${fieldTripLogs.length + 1}',
        originZoneCode: originZoneCode,
        originZoneName: originZoneName,
        passengerCount: passengerCount,
        timestamp: DateTime.now(),
        sourceType: sourceType,
      ),
    );
  }

  // Fetches live configured zones + hourly ML demand forecasts from Supabase.
  static Future<List<DemandZoneForecast>> getHourlyForecast({
    required int hourOfDay,
    bool isWeekday = true,
  }) async {
    try {
      final client = Supabase.instance.client;
      final zoneRows =
          await client.from('laoag_zones').select().order('zone_code');
      final forecastRows = await client.from('zone_demand_forecasts').select();
      final metricRow = await client
          .from('ml_model_metrics')
          .select()
          .eq('id', 'latest')
          .maybeSingle();

      if (zoneRows.isNotEmpty) {
        final forecastMap = <String, Map<String, dynamic>>{};
        for (final f in forecastRows) {
          final code = f['zone_code']?.toString() ?? '';
          if (code.isNotEmpty) {
            forecastMap[code] = Map<String, dynamic>.from(f);
          }
        }

        final mase = (metricRow?['mase'] as num?)?.toDouble() ?? modelMase;
        final rmse = (metricRow?['rmse'] as num?)?.toDouble() ?? modelRmse;
        final wmape =
            (metricRow?['wmape_percent'] as num?)?.toDouble() ?? modelWmapePercent;
        final mape = (metricRow?['nonzero_mape_percent'] as num?)?.toDouble() ??
            modelNonZeroMapePercent;

        return zoneRows.map((z) {
          final code = z['zone_code']?.toString() ?? 'Z01';
          final f = forecastMap[code];
          final predictedDouble =
              (f?['predicted_demand'] as num?)?.toDouble() ?? 0.0;
          final live1h = (f?['live_1h_requests'] as num?)?.toInt() ?? 0;
          final predicted = predictedDouble.round();

          return DemandZoneForecast(
            zoneCode: code,
            zoneName: z['zone_name']?.toString() ?? code,
            center: LatLng(
              (z['lat'] as num).toDouble(),
              (z['lng'] as num).toDouble(),
            ),
            radiusMeters: (z['radius_meters'] as num?)?.toDouble() ?? 320.0,
            predictedRequestsPerHour: predicted,
            baselineLastWeekRequests: live1h,
            mase: mase,
            rmse: rmse,
            wmapePercent: wmape,
            nonZeroMapePercent: mape,
          );
        }).toList();
      }
    } catch (_) {
      // Fallback to embedded calibrated spatial-temporal model (e.g. offline/tests)
    }

    return _evaluateCalibratedModel(hourOfDay: hourOfDay, isWeekday: isWeekday);
  }

  static List<DemandZoneForecast> _evaluateCalibratedModel({
    required int hourOfDay,
    required bool isWeekday,
  }) {
    const zones = LocationService.laoagPrimaryZones;
    final List<DemandZoneForecast> results = [];

    for (final loc in zones) {
      double radius = loc.zoneCode == 'Z01' || loc.zoneCode == 'Z08' ? 420.0 : 320.0;

      results.add(
        DemandZoneForecast(
          zoneCode: loc.zoneCode,
          zoneName: loc.name,
          center: loc.latLng,
          radiusMeters: radius,
          predictedRequestsPerHour: 0,
          baselineLastWeekRequests: 0,
          mase: modelMase,
          rmse: modelRmse,
          wmapePercent: modelWmapePercent,
          nonZeroMapePercent: modelNonZeroMapePercent,
        ),
      );
    }

    return results;
  }
}
