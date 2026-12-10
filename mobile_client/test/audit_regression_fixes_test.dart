import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_client/core/services/location_service.dart';
import 'package:mobile_client/core/services/toda_queue_service.dart';
import 'package:mobile_client/core/services/webrtc_voice_call_service.dart';
import 'package:mobile_client/features/fare/services/fare_calculator_service.dart';
import 'package:mobile_client/features/rider/models/activity_trip_model.dart';

void main() {
  group('Audit Regression & Hardening Tests', () {
    test('FareBreakdown.grossFare matches ActivityTrip.totalPaid for PasaDeliver 1.25x', () {
      final regDelivery = FareCalculatorService.calculateFare(
        distanceKm: 1.0,
        category: PassengerCategory.regular,
        tripType: TripType.pabiliPadala,
      );
      expect(regDelivery.grossFare, 25.00);
      expect(regDelivery.finalFare, 25.00);

      final studentDelivery = FareCalculatorService.calculateFare(
        distanceKm: 1.0,
        category: PassengerCategory.student,
        tripType: TripType.pabiliPadala,
      );
      expect(studentDelivery.grossFare, 25.00);
      expect(studentDelivery.discountAmount, 6.25);
      expect(studentDelivery.finalFare, 18.75);

      final receipt = ActivityTrip(
        id: 'TRIP-1',
        title: 'Public Market',
        dateTime: DateTime(2026, 12, 10),
        status: ActivityStatus.completed,
        vehicleType: 'PasaDeliver Express',
        vehicleSubtitle: '1.0 km',
        pickupLocation: 'MMSU',
        dropoffLocation: 'Public Market',
        tripFare: studentDelivery.grossFare,
        discount: studentDelivery.discountAmount,
        paymentMethod: 'Cash (Pay Driver Directly)',
        transactionId: 'TRX1',
        bookingId: 'BKG1',
        driverName: 'Juan Dela Cruz',
        driverVehicle: 'Honda TMX',
        isDelivery: true,
      );
      expect(receipt.totalPaid, studentDelivery.finalFare);
    });

    test('parsePassengerCategoryFromIdType distinguishes PWD, Senior, Student, and Regular', () {
      expect(parsePassengerCategoryFromIdType('[PWD] PWD ID'), PassengerCategory.pwd);
      expect(parsePassengerCategoryFromIdType('[SENIOR] OSCA ID'), PassengerCategory.senior);
      expect(parsePassengerCategoryFromIdType('[STUDENT] School ID'), PassengerCategory.student);
      expect(parsePassengerCategoryFromIdType('National ID (PhilID)'), PassengerCategory.regular);
    });

    test('TodaQueueService blocks mock GPS and avoids substring driver name collisions', () {
      final term = TodaTerminal(
        id: 'term_test',
        name: 'Public Market TODA',
        todaCode: 'TODA-01',
        centerPoint: const LocationPoint(
          name: 'Public Market',
          latitude: 18.1960,
          longitude: 120.5936,
        ),
        radiusMeters: 40.0,
      );

      final mockStatus = TodaQueueService.evaluateQueueStatus(
        currentLat: 18.1960,
        currentLng: 120.5936,
        currentSpeedKmh: 0.0,
        terminal: term,
        driverTodaCode: 'TODA-01',
        dwellSeconds: 45,
        isMockGps: true,
      );
      expect(mockStatus, QueueStatus.mockGpsBlocked);

      TodaQueueService.syncQueuesFromSupabaseDrivers(
        [
          {
            'id': 'drv-1',
            'full_name': 'Juan',
            'toda_code': 'TODA-01',
            'plate_or_mv_file': 'ABC-123',
            'is_online': true,
            'in_pila_terminal_id': 'term_test',
            'pila_joined_at': '2026-12-10T01:00:00Z',
            'last_seen_at': DateTime.now().toUtc().toIso8601String(),
          },
          {
            'id': 'drv-2',
            'full_name': 'Juanito',
            'toda_code': 'TODA-01',
            'plate_or_mv_file': 'XYZ-789',
            'is_online': true,
            'in_pila_terminal_id': 'term_test',
            'pila_joined_at': '2026-12-10T01:05:00Z',
            'last_seen_at': DateTime.now().toUtc().toIso8601String(),
          },
        ],
        currentDriverName: 'Juanito',
      );
      expect(
        TodaQueueService.getCurrentDriverRank('term_test', driverName: 'Juanito'),
        2,
      );
      expect(
        TodaQueueService.getCurrentDriverRank('term_test', driverName: 'Juan'),
        1,
      );
    });

    test('WebRtcVoiceCallService.matchesRideSignal requires non-empty exact ride_id', () {
      final svc = WebRtcVoiceCallService.instance;
      expect(svc.matchesRideSignal({'ride_id': 'ride_1'}, expectedRideId: 'ride_1'), isTrue);
      expect(svc.matchesRideSignal({'ride_id': 'ride_2'}, expectedRideId: 'ride_1'), isFalse);
      expect(svc.matchesRideSignal({'ride_id': ''}, expectedRideId: 'ride_1'), isFalse);
      expect(svc.matchesRideSignal({'ride_id': 'ride_1'}, expectedRideId: ''), isFalse);
    });

    test('LocationService.validateGpsVelocitySanity accepts normal movement', () {
      LocationService.resetVelocitySanityForTesting();
      expect(
        LocationService.validateGpsVelocitySanity(newLat: 18.1960, newLng: 120.5936),
        isTrue,
      );
    });
  });
}
