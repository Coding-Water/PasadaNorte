import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web_client/main.dart';
import 'package:web_client/utils/staging_retention.dart';

void main() {
  testWidgets('Web Command Center renders MINC Admin login gate cleanly', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(const PasadaNorteWebAdminApp());
    await tester.pump();

    expect(find.textContaining('PasadaNorte'), findsWidgets);
    expect(find.byType(TextField), findsWidgets);
  });

  test('isStagingDocExpired enforces 72-hour RA 10173 staging window', () {
    final now = DateTime.utc(2026, 12, 5, 12, 0, 0);
    expect(
      isStagingDocExpired(now.subtract(const Duration(hours: 71)).toIso8601String(), now: now),
      isFalse,
    );
    expect(
      isStagingDocExpired(now.subtract(const Duration(hours: 73)).toIso8601String(), now: now),
      isTrue,
    );
    expect(isStagingDocExpired(null, now: now), isFalse);
  });
}
