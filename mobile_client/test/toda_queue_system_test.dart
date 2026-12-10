import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_client/core/services/toda_queue_service.dart';

void main() {
  setUpAll(() {
    TodaQueueService.replaceTerminalsFromSupabase([
      {
        'id': 'term_01',
        'name': 'Laoag Central Terminal & Public Market TODA',
        'toda_code': 'CENTRAL-TODA',
        'latitude': 18.1972,
        'longitude': 120.5925,
        'radius_meters': 25.0,
      },
    ]);
  });

  setUp(() {
    TodaQueueService.resetQueuesForTesting();
  });

  group('TodaQueueService Dynamic FIFO Queue Logic', () {
    test('Initial state: Eduardo is Rank #1 in term_01', () {
      final rank = TodaQueueService.getCurrentDriverRank('term_01', driverName: 'Eduardo "Manong Eddie" Castro');
      expect(rank, 1);
      expect(TodaQueueService.isDriverQueued('term_01', driverName: 'Eduardo "Manong Eddie" Castro'), isTrue);

      final queue = TodaQueueService.getTerminalQueue('term_01', driverName: 'Eduardo "Manong Eddie" Castro');
      expect(queue.length, 5);
      expect(queue.first.driverName, contains('Eduardo "Manong Eddie" Castro'));
      expect(queue.first.isCurrentDriver, isTrue);
    });

    test('Trip Acceptance: Dequeueing driver removes them and shifts line forward', () {
      TodaQueueService.dequeueDriverForTrip('term_01', 'Eduardo "Manong Eddie" Castro');

      final rank = TodaQueueService.getCurrentDriverRank('term_01', driverName: 'Eduardo "Manong Eddie" Castro');
      expect(rank, 0);
      expect(TodaQueueService.isDriverQueued('term_01', driverName: 'Eduardo "Manong Eddie" Castro'), isFalse);

      final queue = TodaQueueService.getTerminalQueue('term_01', driverName: 'Eduardo "Manong Eddie" Castro');
      expect(queue.length, 4);
      expect(queue[0].rank, 1);
      expect(queue[0].driverName, 'Arturo Domingo');
      expect(queue[0].status, contains('Next to Board'));
      expect(queue[1].rank, 2);
      expect(queue[1].driverName, 'Nestor Valdez');
    });

    test('Trip Return: Enqueueing driver joins at tail of FIFO queue (no line cutting)', () {
      TodaQueueService.dequeueDriverForTrip('term_01', 'Eduardo "Manong Eddie" Castro');
      expect(TodaQueueService.getTerminalQueue('term_01').length, 4);

      final assignedRank = TodaQueueService.enqueueDriverAtTail(
        'term_01',
        'Eduardo "Manong Eddie" Castro',
        '#0042',
      );

      expect(assignedRank, 5);

      final queue = TodaQueueService.getTerminalQueue('term_01', driverName: 'Eduardo "Manong Eddie" Castro');
      expect(queue.length, 5);
      expect(queue.last.rank, 5);
      expect(queue.last.bodyNumber, '#0042');
      expect(queue.last.isCurrentDriver, isTrue);
      expect(queue.last.status, contains('Just Queued'));
    });
  });
}
