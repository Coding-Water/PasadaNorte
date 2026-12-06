import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_client/features/fare/services/fare_calculator_service.dart';
import 'package:mobile_client/features/rider/models/activity_trip_model.dart';
import 'package:mobile_client/features/rider/views/passenger_activity_screen.dart';
import 'package:mobile_client/features/rider/views/passenger_service_hub_screen.dart';
import 'package:mobile_client/features/rider/views/ride_details_screen.dart';
import 'package:mobile_client/features/rider/views/schedule_pasadeliver_sheet.dart';
import 'package:mobile_client/features/rider/views/share_receipt_sheet.dart';

void main() {
  setUp(ActivityRepository.seedDemoTripsForTesting);

  testWidgets('PassengerServiceHubScreen renders Home, Activity, and Account bottom navigation tabs',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      const MaterialApp(
        home: PassengerServiceHubScreen(
          fullName: 'Juan Dela Cruz',
          lockedCategory: PassengerCategory.regular,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Verify Bottom Navigation Bar Tabs
    expect(find.byType(BottomNavigationBar), findsOneWidget);
    expect(find.text('Home'), findsOneWidget);
    expect(find.text('Address'), findsOneWidget);
    expect(find.text('Activity'), findsOneWidget);
    expect(find.text('Account'), findsOneWidget);

    // Verify Home tab initial content
    expect(find.text('Hello, Juan!'), findsOneWidget);
    expect(find.text('Book a Ride'), findsOneWidget);
    expect(find.text('PasaDeliver (Padala / Pabili)'), findsOneWidget);
    expect(find.byIcon(Icons.sell_rounded), findsNothing);
    expect(find.text('Ordinance Distance Rate + Handling Fee'), findsNothing);

    // Tap Activity tab
    await tester.tap(find.text('Activity'));
    await tester.pumpAndSettle();

    // Verify Activity screen rendered
    expect(find.byType(PassengerActivityScreen), findsOneWidget);
    expect(find.text('Ongoing'), findsOneWidget);
    expect(find.text('Scheduled'), findsOneWidget);
    expect(find.text('Completed'), findsOneWidget);
    expect(find.text('Canceled'), findsOneWidget);

    // Tap Account tab
    await tester.tap(find.text('Account'));
    await tester.pumpAndSettle();

    // Verify Account screen rendered
    expect(find.text('Saved Addresses'), findsOneWidget);
    expect(find.text('Payment Methods'), findsOneWidget);
    expect(find.text('Account & Security'), findsOneWidget);
    expect(find.text('Help & Support'), findsOneWidget);
    expect(find.text('Logout'), findsOneWidget);
  });

  testWidgets('PassengerActivityScreen filters trips and navigates to Ride Details for Completed, Ongoing, and Canceled',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      const MaterialApp(
        home: PassengerActivityScreen(fullName: 'Juan Dela Cruz'),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Ongoing Tab (Default)
    expect(find.text('Ongoing'), findsOneWidget);
    expect(find.text('Track Route'), findsOneWidget);

    // Tap Ongoing trip card to open Image 3 style details
    await tester.tap(find.text('Track Route'));
    await tester.pumpAndSettle();

    expect(find.byType(RideDetailsScreen), findsOneWidget);
    expect(find.text('Your Active Ride'), findsOneWidget);
    expect(find.text('Share Receipt'), findsOneWidget);
    expect(find.text('Cancel Ride'), findsOneWidget);

    // Pop back to Activity
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();

    // 2. Completed Tab (Image 2 style)
    await tester.tap(find.text('Completed'));
    await tester.pumpAndSettle();

    expect(find.text('Fonacier Street, Brgy. 17'), findsOneWidget);

    // Tap Completed trip
    await tester.tap(find.text('Fonacier Street, Brgy. 17'));
    await tester.pumpAndSettle();

    expect(find.byType(RideDetailsScreen), findsOneWidget);
    expect(find.text('Completed'), findsOneWidget);
    expect(find.text('Share Receipt'), findsOneWidget);
    expect(find.text('Cancel Ride'), findsNothing); // Completed ride cannot be canceled

    // Tap Share Receipt to verify Image 4 sheet
    await tester.tap(find.text('Share Receipt'));
    await tester.pumpAndSettle();

    expect(find.byType(ShareReceiptSheet), findsOneWidget);
    expect(find.text('Share Receipt'), findsWidgets);
    expect(find.text('Recent people'), findsOneWidget);
    expect(find.text('Social media'), findsOneWidget);
    expect(find.text('Charlotte\nHanlin'), findsOneWidget);
    expect(find.text('Kristin\nWatson'), findsOneWidget);
    expect(find.text('Clinton\nMcClure'), findsOneWidget);
    expect(find.text('Maryland\nWinkles'), findsOneWidget);
    expect(find.text('Alex\nHern'), findsOneWidget);
    expect(find.text('WhatsApp'), findsWidgets);
    expect(find.text('Facebook'), findsWidgets);
    expect(find.text('Instagram'), findsOneWidget);
    expect(find.text('Telegram'), findsOneWidget);
    expect(find.text('X (Twitter)'), findsOneWidget);

    // Tap WhatsApp to test native share trigger
    await tester.tap(find.text('WhatsApp').first);
    await tester.pumpAndSettle();

    // Verify sheet dismissed
    expect(find.byType(ShareReceiptSheet), findsNothing);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();

    // 3. Canceled Tab
    await tester.ensureVisible(find.text('Canceled'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Canceled'));
    await tester.pumpAndSettle();

    expect(find.text('Robinsons Place Ilocos Norte'), findsOneWidget);
    await tester.tap(find.text('Robinsons Place Ilocos Norte'));
    await tester.pumpAndSettle();

    // In Canceled Ride Details: NO Share Receipt button, but Canceled indicator present
    expect(find.text('Canceled Ride • No fees charged'), findsOneWidget);
    expect(find.text('Share Receipt'), findsNothing);
  });

  testWidgets('PassengerServiceHubScreen AppBar has no left or right icons and filter pills switch cleanly without hit test errors',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      const MaterialApp(
        home: PassengerServiceHubScreen(
          fullName: 'Juan Dela Cruz',
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Verify Home AppBar: Only title 'PasadaNorte', no leading or history icon
    expect(find.text('PasadaNorte'), findsOneWidget);
    expect(find.byIcon(Icons.history_rounded), findsNothing);
    expect(find.byType(Image), findsWidgets); // logo + service card illustration

    // Switch to Activity
    await tester.tap(find.text('Activity'));
    await tester.pumpAndSettle();

    // Verify Activity AppBar has NO top-left logo and NO top-right 3-dots
    expect(find.byIcon(Icons.more_vert_rounded), findsNothing);

    // Rapidly switch across all filter tabs to ensure zero hit-test size exceptions
    await tester.tap(find.text('Completed'));
    await tester.pumpAndSettle();
    expect(find.text('Fonacier Street, Brgy. 17'), findsOneWidget);

    await tester.ensureVisible(find.text('Canceled'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Canceled'));
    await tester.pumpAndSettle();
    expect(find.text('Robinsons Place Ilocos Norte'), findsOneWidget);

    await tester.tap(find.text('Scheduled'));
    await tester.pumpAndSettle();
    expect(find.text('PasaDeliver: Public Market Padala'), findsOneWidget);

    await tester.tap(find.text('Ongoing'));
    await tester.pumpAndSettle();
    expect(find.text('STI College Laoag'), findsOneWidget);
  });

  testWidgets('Switching between Scheduled and other tabs (Ongoing, Completed, Canceled) never throws hit-test exceptions',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      const MaterialApp(
        home: PassengerActivityScreen(fullName: 'Juan Dela Cruz'),
      ),
    );
    await tester.pumpAndSettle();

    // Verify Activity AppBar has NO leading rickshaw icon and NO trailing 3 dots
    expect(find.byIcon(Icons.more_vert_rounded), findsNothing);

    // 1. Start on Ongoing, switch to Scheduled
    await tester.tap(find.text('Scheduled'));
    await tester.pumpAndSettle();
    expect(find.text('PasaDeliver: Public Market Padala'), findsOneWidget);

    // 2. From Scheduled, switch to Ongoing
    await tester.tap(find.text('Ongoing'));
    await tester.pumpAndSettle();
    expect(find.text('STI College Laoag'), findsOneWidget);

    // 3. Switch back to Scheduled
    await tester.tap(find.text('Scheduled'));
    await tester.pumpAndSettle();
    expect(find.text('PasaDeliver: Public Market Padala'), findsOneWidget);

    // 4. From Scheduled, switch to Completed
    await tester.tap(find.text('Completed'));
    await tester.pumpAndSettle();
    expect(find.text('Fonacier Street, Brgy. 17'), findsOneWidget);

    // 5. Switch back to Scheduled
    await tester.tap(find.text('Scheduled'));
    await tester.pumpAndSettle();
    expect(find.text('PasaDeliver: Public Market Padala'), findsOneWidget);

    // 6. From Scheduled, switch to Canceled
    await tester.tap(find.text('Canceled'));
    await tester.pumpAndSettle();
    expect(find.text('Robinsons Place Ilocos Norte'), findsOneWidget);

    // 7. Switch back to Scheduled and open schedule sheet via FAB
    await tester.tap(find.text('Scheduled'));
    await tester.pumpAndSettle();
    expect(find.byType(FloatingActionButton), findsOneWidget);

    // Tap Schedule FAB
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();

    // Modal bottom sheet should be open
    expect(find.byType(SchedulePasaDeliverSheet), findsOneWidget);
    expect(find.text('Schedule PasaDeliver'), findsOneWidget);

    // Submit schedule form
    await tester.tap(find.text('Confirm & Schedule PasaDeliver'));
    await tester.pumpAndSettle();

    // Verify returning to Scheduled tab with updated list
    expect(find.byType(SchedulePasaDeliverSheet), findsNothing);

    // From Scheduled, seamlessly switch back to Ongoing, Completed, Canceled
    await tester.tap(find.text('Ongoing'));
    await tester.pumpAndSettle();
    expect(find.text('STI College Laoag'), findsOneWidget);

    await tester.tap(find.text('Completed'));
    await tester.pumpAndSettle();
    expect(find.text('Fonacier Street, Brgy. 17'), findsOneWidget);

    await tester.tap(find.text('Canceled'));
    await tester.pumpAndSettle();
    expect(find.text('Robinsons Place Ilocos Norte'), findsOneWidget);
  });
}
