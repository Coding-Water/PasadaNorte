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

  test('syncQueuesFromSupabaseDrivers orders Juan #1 and Gelo #2 by pila_joined_at', () {
    final now = DateTime.utc(2026, 12, 8, 4, 40, 0);
    final rows = [
      {
        'id': 'drv_gelo',
        'full_name': 'Gelo Paulino',
        'phone_number': '+639991112222',
        'plate_or_mv_file': '7890-IN',
        'is_online': true,
        'in_pila_terminal_id': 'pila_toda02',
        'pila_joined_at': '2026-12-08T04:39:10Z',
        'last_seen_at': '2026-12-08T04:39:50Z',
      },
      {
        'id': 'drv_juan',
        'full_name': 'Juan Dela Cruz',
        'phone_number': '+639123456789',
        'plate_or_mv_file': '1234',
        'is_online': true,
        'in_pila_terminal_id': 'pila_toda02',
        'pila_joined_at': '2026-12-08T04:38:00Z',
        'last_seen_at': '2026-12-08T04:39:55Z',
      },
    ];

    TodaQueueService.syncQueuesFromSupabaseDrivers(
      rows,
      currentDriverName: 'Gelo Paulino',
      currentDriverPhone: '+639991112222',
      nowUtc: now,
    );

    expect(
      TodaQueueService.getCurrentDriverRank('pila_toda02', driverName: 'Juan Dela Cruz'),
      1,
    );
    expect(
      TodaQueueService.getCurrentDriverRank('pila_toda02', driverName: 'Gelo Paulino'),
      2,
    );
    expect(
      TodaQueueService.computeDispatchDelaySeconds(
        queuedTerminalId: 'pila_toda02',
        driverName: 'Juan Dela Cruz',
      ),
      0,
    );
    expect(
      TodaQueueService.computeDispatchDelaySeconds(
        queuedTerminalId: 'pila_toda02',
        driverName: 'Gelo Paulino',
      ),
      TodaQueueService.autoPassSeconds,
    );
  });
}
