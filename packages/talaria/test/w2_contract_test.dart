import 'package:talaria/src/transport/fake_transport.dart';
import 'package:talaria/talaria.dart';
import 'package:test/test.dart';

const _sk = 'tal_sk_test_nz1_0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefg3B299S';

TalariaClient _client(FakeTransport transport) => TalariaClient(
      TalariaOptions(
        url: 'https://api.example.com',
        apiKey: _sk,
        defaultIntegrations: false,
        flushIntervalMs: 0,
      ),
      transport: transport,
    );

void main() {
  test('every event carries sdkVersion', () async {
    final transport = FakeTransport();
    final client = _client(transport);
    await client.captureException(StateError('boom'));
    await client.captureMessage('hello', level: SeverityLevel.info);
    await client.flush();
    final events = transport.batches.expand((List<Event> b) => b).toList();
    expect(events, hasLength(2));
    for (final event in events) {
      expect(event.toWire()['sdkVersion'], talariaSdkVersion);
    }
    await client.close();
  });

  test('checkIn sends status and schedule; withMonitor reports error',
      () async {
    final transport = FakeTransport();
    final client = _client(transport);
    expect(
      await client.checkIn('nightly-sync', schedule: {'crontab': '0 2 * * *'}),
      isTrue,
    );
    await expectLater(
      client.withMonitor('nightly-sync', () => throw StateError('job failed')),
      throwsStateError,
    );
    expect(transport.checkIns, hasLength(2));
    expect(transport.checkIns[0].$1, 'nightly-sync');
    expect(transport.checkIns[0].$2, {'status': 'ok', 'crontab': '0 2 * * *'});
    expect(transport.checkIns[1].$2['status'], 'error');
    expect(transport.checkIns[1].$2['durationSeconds'], isA<num>());
    await client.close();
  });

  test('a disabled client checks in nothing', () async {
    final transport = FakeTransport();
    final client = TalariaClient(
      TalariaOptions(apiKey: 'not-a-key'),
      transport: transport,
    );
    expect(await client.checkIn('x'), isFalse);
    expect(transport.checkIns, isEmpty);
  });
}
