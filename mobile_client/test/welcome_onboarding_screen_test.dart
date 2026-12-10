import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_client/features/auth/views/welcome_onboarding_screen.dart';

void main() {
  testWidgets('WelcomeOnboardingScreen renders clean hero, phone mockup, and bottom sheet',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      const MaterialApp(
        home: WelcomeOnboardingScreen(),
      ),
    );
    await tester.pumpAndSettle();

    // Verify top bar with [4/4] and [Skip] is REMOVED
    expect(find.text('4/4'), findsNothing);
    expect(find.text('Perms'), findsNothing);
    expect(find.text('LAOAG CITY COMMUTE'), findsNothing);

    // Verify First Slide Walkthrough Elements
    expect(
      find.text('Welcome to PasadaNorte - Your\nJourney, Your Way'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Get ready to experience hassle-free transportation'),
      findsOneWidget,
    );

    // Verify phone mockup renders image asset
    expect(find.byType(Image), findsWidgets);

    // Verify Bottom Action Buttons (50/50 Split Skip and Continue)
    expect(find.text('Skip'), findsOneWidget);
    expect(find.text('Continue'), findsOneWidget);
  });

  testWidgets('WelcomeOnboardingScreen advances through all 3 walkthrough slides',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      const MaterialApp(
        home: WelcomeOnboardingScreen(),
      ),
    );
    await tester.pumpAndSettle();

    // Slide 1 -> Slide 2 (Route & Choose Ride)
    final continueBtn = find.text('Continue');
    expect(continueBtn, findsOneWidget);
    await tester.tap(continueBtn);
    await tester.pumpAndSettle();

    expect(
      find.text('Verified TODA Tricycles -\nRide or PasaDeliver'),
      findsOneWidget,
    );
    expect(
      find.textContaining('point-to-point tricycle ride'),
      findsOneWidget,
    );

    // Slide 2 -> Slide 3 (Payment Methods)
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();

    expect(
      find.text('Transparent Ordinance Fares &\nDirect Cash Settlement'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Laoag City Ordinance 2023-005 fare upfront'),
      findsOneWidget,
    );

    // Final Action on Slide 3: Full-width "Let's Get Started"
    expect(find.text('Create Account'), findsOneWidget);
    expect(find.text('Skip'), findsNothing);
  });

  testWidgets('WelcomeOnboardingScreen meets accessibility tap target guidelines',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      const MaterialApp(
        home: WelcomeOnboardingScreen(),
      ),
    );
    await tester.pumpAndSettle();

    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    handle.dispose();
  });
}
