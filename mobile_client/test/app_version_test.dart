import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_client/core/app_version.dart';
import 'package:mobile_client/features/rider/models/activity_trip_model.dart';

void main() {
  test('kAppVersion matches pubspec.yaml version', () {
    final line = File('pubspec.yaml')
        .readAsLinesSync()
        .firstWhere((l) => l.startsWith('version:'));
    expect(kAppVersion, line.split(':').last.trim());
  });

  test('ActivityRepository starts empty for a new account', () {
    ActivityRepository.clearForTesting();
    expect(ActivityRepository.trips, isEmpty);
    expect(ActivityRepository.getOngoing(), isEmpty);
    expect(ActivityRepository.getCompleted(), isEmpty);
  });
}
