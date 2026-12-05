import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_client/core/services/location_service.dart';
import 'package:mobile_client/features/fare/services/fare_calculator_service.dart';

void main() {
  group('LocationService Hard Geofence', () {
    test('allows Laoag City and Ilocos Norte municipalities', () {
      // Laoag City Plaza
      expect(LocationService.isWithinServiceArea(18.1965, 120.5938), isTrue);
      // Robinsons San Nicolas
      expect(LocationService.isWithinServiceArea(18.1845, 120.5912), isTrue);
      // Batac City
      expect(LocationService.isWithinServiceArea(18.0556, 120.5639), isTrue);
      // Paoay
      expect(LocationService.isWithinServiceArea(18.0614, 120.5217), isTrue);
      // Bangui
      expect(LocationService.isWithinServiceArea(18.5378, 120.7667), isTrue);
      // Pagudpud
      expect(LocationService.isWithinServiceArea(18.5614, 120.7931), isTrue);
    });

    test('blocks Hong Kong, Manila, and Vigan (Ilocos Sur)', () {
      // Hong Kong
      expect(LocationService.isWithinServiceArea(22.3193, 114.1694), isFalse);
      // Metro Manila
      expect(LocationService.isWithinServiceArea(14.5995, 120.9842), isFalse);
      // Vigan City (Ilocos Sur)
      expect(LocationService.isWithinServiceArea(17.5747, 120.3869), isFalse);
    });
  });

  group('FareCalculatorService Two-Tier Pricing', () {
    setUp(() {
      FareCalculatorService.activeConfig = FareConfig();
    });

    test('applies City Ordinance No. 2023-005 1st km base and flat ₱5.00 discount', () {
      expect(
        FareCalculatorService.calculateFare(
          distanceKm: 1.0,
          category: PassengerCategory.regular,
        ).finalFare,
        20.00,
      );
      expect(
        FareCalculatorService.calculateFare(
          distanceKm: 0.8,
          category: PassengerCategory.student,
        ).finalFare,
        15.00,
      );
    });

    test('charges +₱3/km for 2nd–4th km and +₱5/km for 5th–8th km', () {
      final km2Reg = FareCalculatorService.calculateFare(
        distanceKm: 2.0,
        category: PassengerCategory.regular,
      );
      expect(km2Reg.finalFare, 23.00); // 20 + (1 * 3)

      final km2Student = FareCalculatorService.calculateFare(
        distanceKm: 2.0,
        category: PassengerCategory.student,
      );
      expect(km2Student.finalFare, 18.00); // 15 + (1 * 3)

      final km4Reg = FareCalculatorService.calculateFare(
        distanceKm: 4.0,
        category: PassengerCategory.regular,
      );
      expect(km4Reg.finalFare, 29.00); // 20 + (3 * 3)

      final km4Senior = FareCalculatorService.calculateFare(
        distanceKm: 4.0,
        category: PassengerCategory.senior,
      );
      expect(km4Senior.finalFare, 24.00); // 15 + (3 * 3)

      final km5Reg = FareCalculatorService.calculateFare(
        distanceKm: 5.0,
        category: PassengerCategory.regular,
      );
      expect(km5Reg.isInterMunicipality, isFalse);
      expect(km5Reg.finalFare, 34.00); // 20 + (3 * 3) + (1 * 5)

      final km5Pwd = FareCalculatorService.calculateFare(
        distanceKm: 5.0,
        category: PassengerCategory.pwd,
      );
      expect(km5Pwd.finalFare, 29.00); // 15 + (3 * 3) + (1 * 5)

      final km8Reg = FareCalculatorService.calculateFare(
        distanceKm: 8.0,
        category: PassengerCategory.regular,
      );
      expect(km8Reg.isInterMunicipality, isFalse);
      expect(km8Reg.finalFare, 49.00); // 20 + (3 * 3) + (4 * 5)
    });

    test('applies inter-municipality rate for trips > 8 km', () {
      final batacTrip = FareCalculatorService.calculateFare(
        distanceKm: 20.0,
        category: PassengerCategory.regular,
      );
      expect(batacTrip.isInterMunicipality, isTrue);
      // 20 + (3 * 3) + (4 * 5) + (12 * 15) = 229.00
      expect(batacTrip.finalFare, 229.00);

      final pagudpudTrip = FareCalculatorService.calculateFare(
        distanceKm: 72.0,
        category: PassengerCategory.regular,
      );
      expect(pagudpudTrip.isInterMunicipality, isTrue);
      // 20 + (3 * 3) + (4 * 5) + (64 * 15) = 1009.00
      expect(pagudpudTrip.finalFare, 1009.00);
    });
  });
}
