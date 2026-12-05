import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mobile_client/core/services/demand_forecast_service.dart';
import 'package:mobile_client/core/services/driver_stats_service.dart';
import 'package:mobile_client/core/services/supabase_service.dart';
import 'package:mobile_client/core/services/toda_queue_service.dart';
import 'package:mobile_client/core/theme/app_theme.dart';
import 'package:mobile_client/features/auth/views/otp_verification_screen.dart';
import 'package:mobile_client/features/auth/views/phone_input_screen.dart';
import 'package:mobile_client/features/auth/views/role_selection_screen.dart';
import 'package:mobile_client/features/driver/views/driver_map_duty_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Real-user readiness fixes', () {
    test('DemandForecastService starts at 0 with empty synthetic fieldTripLogs', () async {
      expect(DemandForecastService.fieldTripLogs, isEmpty);
      expect(DemandForecastService.totalZoneHourRecords, 0);
      final forecasts = await DemandForecastService.getHourlyForecast(
        hourOfDay: 12,
        isWeekday: true,
      );
      expect(forecasts, isNotEmpty);
      expect(forecasts.every((f) => f.predictedRequestsPerHour == 0), isTrue);
    });

    testWidgets('PhoneInputScreen bypasses SMS OTP when kEnableSmsOtp is false', (tester) async {
      expect(kEnableSmsOtp, isFalse);

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme,
          home: const PhoneInputScreen(initialIsRegisterMode: true),
        ),
      );

      await tester.enterText(find.byType(TextFormField), '9171234567');
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();

      expect(find.byType(OtpVerificationScreen), findsNothing);
      expect(find.byType(RoleSelectionScreen), findsOneWidget);
    });

    test('broadcastRideRequest propagates ride_id and regular_fare without cross-ride leakage', () async {
      final events = <Map<String, dynamic>>[];
      final sub = SupabaseService.onRideRequested.listen(events.add);
      addTearDown(sub.cancel);

      final returnedId = await SupabaseService.broadcastRideRequest(
        rideId: 'RIDE_TEST_99',
        passengerName: 'Test Rider',
        pickupName: 'Market',
        pickupLat: 18.1945,
        pickupLng: 120.5959,
        dropoffName: 'MMSU',
        dropoffLat: 18.2075,
        dropoffLng: 120.5942,
        fare: 15.0,
        regularFare: 20.0,
        distanceKm: 1.0,
        passengerCategory: 'STUDENT',
        paymentMethod: 'Cash',
      );
      await Future<void>.delayed(Duration.zero);

      expect(returnedId, 'RIDE_TEST_99');
      expect(events.last['ride_id'], 'RIDE_TEST_99');
      expect(events.last['fare'], 15.0);
      expect(events.last['regular_fare'], 20.0);
    });

    testWidgets('DriverMapDutyScreen starts offline and not queued in a Pila', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await DriverStatsService.resetForNewDriver(
        fullName: 'Real Driver',
        plateNo: 'ABC-1234',
      );
      TodaQueueService.replaceTerminalsFromSupabase([
        {
          'id': 'pila_test',
          'name': 'STI',
          'toda_code': 'TODA-01',
          'latitude': 18.1932888,
          'longitude': 120.5984647,
          'radius_meters': 15.0,
        },
      ]);

      await tester.binding.setSurfaceSize(const Size(400, 850));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme,
          home: const DriverMapDutyScreen(fullName: 'Real Driver'),
        ),
      );
      await tester.pump(const Duration(seconds: 1));

      expect(find.text('OFFLINE • TAP TO GO'), findsOneWidget);
      expect(find.text('ONLINE • DUTY ACTIVE'), findsNothing);
      expect(find.text('Not in Pila • Outside Bay'), findsOneWidget);
      expect(find.textContaining('Pila #1'), findsNothing);
    });
  });
}
