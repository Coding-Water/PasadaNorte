import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_client/core/services/supabase_service.dart';
import 'package:mobile_client/core/services/toda_queue_service.dart';

void main() {
  test('launchCellularPhoneCall returns false and never dials when phone is empty', () async {
    SupabaseService.lastLaunchedTelUri = null;
    SupabaseService.debugForceOnlineForCall = null;

    final launched = await SupabaseService.launchCellularPhoneCall('   ');
    expect(launched, isFalse);
    expect(SupabaseService.lastLaunchedTelUri, isNull);
  });

  test('computeDispatchDelaySeconds prioritizes FIFO #1 over #2 and roaming drivers', () {
    TodaQueueService.resetQueuesForTesting();

    // Rank #1 in term_01 gets immediate dispatch (0s)
    expect(
      TodaQueueService.computeDispatchDelaySeconds(
        queuedTerminalId: 'term_01',
        driverName: 'Eduardo "Manong Eddie" Castro',
      ),
      0,
    );

    // Rank #2 in term_01 waits 15s (1 * autoPassSeconds)
    expect(
      TodaQueueService.computeDispatchDelaySeconds(
        queuedTerminalId: 'term_01',
        driverName: 'Arturo Domingo',
      ),
      TodaQueueService.autoPassSeconds,
    );

    // Roaming driver outside Pila waits 15s while drivers are queued
    expect(
      TodaQueueService.computeDispatchDelaySeconds(
        queuedTerminalId: null,
        driverName: 'Roaming Driver',
      ),
      TodaQueueService.autoPassSeconds,
    );
  });
}
