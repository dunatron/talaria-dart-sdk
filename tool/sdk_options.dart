// Emits sdk-options.json (CFG-7) for the docs configuration pages.
// The option table below is the documented surface; the script fails when it
// and the TalariaOptions constructor disagree, so neither can drift.
// Run from the repo root: dart run tool/sdk_options.dart [--check]
import 'dart:convert';
import 'dart:io';

/// Constructor parameters that are internal (set by talaria_flutter or the
/// fail-safe path), not user options.
const internal = {'platform', 'disabledReason'};

/// name: [type, default, env, description]
const table = <String, List<String?>>{
  'apiKey': [
    'String',
    null,
    'TALARIA_API_KEY (server); --dart-define=TALARIA_BROWSER_API_KEY (Flutter)',
    'tal_sk_ on servers, tal_pk_ in Flutter apps. The key decides the environment and the ingest host. Missing or invalid: Talaria is disabled with one warning.',
  ],
  'url': [
    'String?',
    'from the key',
    'TALARIA_URL (env or --dart-define)',
    'Ingest origin. Set it for the local stack or a self-hosted cell.',
  ],
  'release': [
    'String?',
    'CI commit, then none',
    'TALARIA_RELEASE',
    'Release name, <service>@<sha7> by default from CI variables.',
  ],
  'commitSha': [
    'String?',
    'from CI',
    'TALARIA_COMMIT_SHA',
    'Commit for the release when release is not set.',
  ],
  'serviceName': [
    'String?',
    'dart or flutter',
    'TALARIA_SERVICE_NAME (then OTEL_SERVICE_NAME)',
    'service.name on events, analytics and spans.',
  ],
  'serviceVersion': [
    'String?',
    'the release',
    'TALARIA_SERVICE_VERSION',
    'service.version on events, analytics and spans.',
  ],
  'minLevel': [
    'SeverityLevel or String',
    'debug',
    null,
    'Lowest severity the SDK sends.',
  ],
  'loggers': [
    'Map<String, LoggerPreset>',
    '{}',
    null,
    'Named logger presets for Talaria.logger(name).',
  ],
  'tags': ['Map<String, String>', '{}', null, 'Tags on every event.'],
  'beforeSend': [
    'BeforeSendCallback?',
    null,
    null,
    'Change or drop (return null) an event before it is sent. Runs after the default scrubber.',
  ],
  'ignoreErrors': [
    'List<Pattern>',
    '[]',
    null,
    'Drop events whose message matches.',
  ],
  'ignoreUrls': [
    'List<Pattern>',
    '[]',
    null,
    'Drop events from matching URLs.',
  ],
  'maxBatchSize': ['int', '50', null, 'Events per /v1/events request.'],
  'flushIntervalMs': [
    'int',
    '2000',
    null,
    'Longest an event waits before a partial batch is sent; 0 starts no timers (flush() sends).',
  ],
  'httpTimeoutSeconds': [
    'double',
    '3.0',
    null,
    'Timeout for one ingest request (at least 0.5).',
  ],
  'defaultIntegrations': [
    'bool',
    'true',
    null,
    'Install the zone and isolate error hooks.',
  ],
  'userId': ['String?', null, null, 'User id on every event.'],
  'storage': [
    'TalariaStorage?',
    'memory',
    null,
    'Where the anonymous id and consent live; talaria_flutter passes SharedPreferences storage.',
  ],
  'scrubFields': [
    'List<String>',
    '[]',
    null,
    'Extra key names whose values become [Filtered] in tags, extra and breadcrumbs, on top of the built-in list. Case and separators are ignored; a key that ends with a name matches.',
  ],
  'offlineBufferSize': [
    'int?',
    'off (Flutter: 100)',
    null,
    'Events kept in storage while the device is offline and sent on the next successful flush (at most 24 hours old). talaria_flutter turns it on with SharedPreferences storage.',
  ],
};

void main(List<String> args) {
  final root = File.fromUri(Platform.script).parent.parent.path;
  final config = File('$root/packages/talaria/lib/src/config.dart')
      .readAsStringSync();
  final start = config.indexOf('TalariaOptions({');
  final end = config.indexOf('})', start);
  if (start < 0 || end < 0) {
    stderr.writeln('TalariaOptions constructor not found');
    exit(1);
  }
  final params = RegExp(r'(?:this\.|\s)(\w+)\s*(?:=[^,]*)?,')
      .allMatches(config.substring(start + 'TalariaOptions({'.length, end))
      .map((m) => m.group(1)!)
      .where((name) => !internal.contains(name) && name != 'required')
      .toSet();
  final documented = table.keys.toSet();
  final missing = params.difference(documented);
  final extra = documented.difference(params);
  if (missing.isNotEmpty || extra.isNotEmpty) {
    stderr.writeln(
      'Option table out of sync with TalariaOptions: missing $missing, not in TalariaOptions $extra',
    );
    exit(1);
  }
  final pubspec = File('$root/packages/talaria/pubspec.yaml')
      .readAsStringSync();
  final version = RegExp(
    r'^version:\s*(\S+)',
    multiLine: true,
  ).firstMatch(pubspec)?.group(1);
  final options = [
    for (final entry in table.entries)
      {
        'name': entry.key,
        'type': entry.value[0],
        'required': entry.key == 'apiKey',
        'default': entry.value[1],
        'env': entry.value[2],
        'description': entry.value[3],
      },
  ];
  final out = {
    'schemaVersion': 1,
    'repo': 'dunatron/talaria-dart-sdk',
    'generatedBy': 'tool/sdk_options.dart',
    'packages': {
      'talaria': {
        'version': version,
        'role': 'server/core',
        'options': options,
      },
      'talaria_flutter': {
        'role': 'client',
        'optionsFrom': 'talaria',
        'init': 'TalariaFlutter.init(TalariaOptions(...))',
      },
      'talaria_serverpod': {'role': 'server', 'optionsFrom': 'talaria'},
    },
  };
  final text = '${const JsonEncoder.withIndent('  ').convert(out)}\n';
  final target = File('$root/sdk-options.json');
  if (args.contains('--check')) {
    if (!target.existsSync() || target.readAsStringSync() != text) {
      stderr.writeln(
        'sdk-options.json is stale: run dart run tool/sdk_options.dart',
      );
      exit(1);
    }
    stdout.writeln('sdk-options.json is current');
    return;
  }
  target.writeAsStringSync(text);
  stdout.writeln('wrote sdk-options.json (${options.length} options)');
}
