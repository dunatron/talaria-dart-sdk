import 'package:talaria/src/analytics/analytics_event.dart';
import 'package:talaria/src/event.dart';
import 'package:talaria/src/service_field.dart';
import 'package:talaria/src/severity.dart';
import 'package:test/test.dart';

void main() {
  test('normalizeServiceField cleans values', () {
    expect(normalizeServiceField('  web '), 'web');
    expect(normalizeServiceField('My App/v2'), 'My-App-v2');
    expect(normalizeServiceField('-_x'), 'x');
    expect(normalizeServiceField('a' * 200)!.length, 128);
    expect(normalizeServiceField('  '), isNull);
    expect(normalizeServiceField(null), isNull);
  });

  test('event wire carries top-level serviceName/serviceVersion', () {
    final wire = Event(
      message: 'boom',
      level: SeverityLevel.error,
      tags: {'service': 'plain'},
      serviceName: 'api server',
      serviceVersion: '1.0',
    ).toWire();
    expect(wire['serviceName'], 'api-server');
    expect(wire['serviceVersion'], '1.0');
    expect((wire['tags'] as Map)['service'], 'plain');
    expect(Event.tryFromWire(wire)!.serviceName, 'api-server');
  });

  test('analytics wire carries serviceName/serviceVersion', () {
    final wire = AnalyticsEvent(
      eventId: 'e1',
      name: 'signup',
      kind: AnalyticsEventKind.track,
      anonymousId: 'a',
      sessionId: 's',
      timestamp: DateTime.utc(2026, 12, 15),
      serviceName: 'app',
      serviceVersion: '2',
    ).toWire();
    expect(wire['serviceName'], 'app');
    expect(wire['serviceVersion'], '2');
  });
}
