import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:test/test.dart';

const _ha1 = '0123456789abcdef0123456789abcdef';

Extension _ext(String number, {bool enabled = true}) => Extension(
      number: ExtensionNumber(number),
      sipUser: SipUser('u$number'),
      ha1: _ha1,
      enabled: enabled,
    );

final class _Directory implements DialplanDirectory {
  _Directory(
      List<Extension> extensions, List<Trunk> trunks, List<InboundRoute> routes)
      : _extensions = {for (final e in extensions) e.number: e},
        _trunks = {for (final t in trunks) t.id: t},
        _routes = {for (final r in routes) r.number: r};

  final Map<ExtensionNumber, Extension> _extensions;
  final Map<TrunkId, Trunk> _trunks;
  final Map<E164Number, InboundRoute> _routes;

  @override
  Future<Extension?> extension(ExtensionNumber number) async =>
      _extensions[number];

  @override
  Future<Trunk?> trunk(TrunkId id) async => _trunks[id];

  @override
  Future<InboundRoute?> inboundRoute(E164Number number) async =>
      _routes[number];
}

final _carrier = Trunk(
  id: TrunkId('carrier'),
  host: 'sip.carrier.example',
  callerId: E164Number('+260211000000'),
);
final _backup = Trunk(id: TrunkId('backup'), host: 'sip.backup.example');
final _broken =
    Trunk(id: TrunkId('broken'), host: 'sip.broken.example', enabled: false);

final _directory = _Directory(
  [
    _ext('100'),
    _ext('101'),
    _ext('102', enabled: false),
    _ext('109', enabled: false)
  ],
  [_carrier, _backup, _broken],
  [
    InboundRoute(
        number: E164Number('+260211000100'), target: ExtensionNumber('100')),
    InboundRoute(
        number: E164Number('+260211000102'), target: ExtensionNumber('102')),
    InboundRoute(
        number: E164Number('+260211000199'), target: ExtensionNumber('199')),
  ],
);

OutboundRule _rule(String pattern, String trunk,
        {int strip = 0, String prepend = ''}) =>
    OutboundRule(
      pattern: DialPattern(pattern),
      trunk: TrunkId(trunk),
      strip: strip,
      prepend: prepend,
    );

final _config = DialplanConfig(
  emergencyNumbers: {'112', '999'},
  emergencyTrunk: TrunkId('carrier'),
  outboundRules: [
    _rule('_00.', 'broken', strip: 2, prepend: '+'),
    _rule('_00.', 'backup', strip: 2, prepend: '+'),
    _rule('_0Z.', 'carrier', strip: 1, prepend: '+260'),
    _rule('_+.', 'carrier'),
    _rule('_8XXX', 'missing'),
  ],
);

/// Compact rendering so the table below reads like a spec.
String _describe(RouteDecision d) => switch (d) {
      ToExtension(:final extension) => 'ext ${extension.number}',
      ToTrunk(
        :final trunk,
        :final dialString,
        :final callerId,
        :final emergency
      ) =>
        'trunk ${trunk.id} $dialString'
            '${callerId == null ? '' : ' as $callerId'}'
            '${emergency ? ' (emergency)' : ''}',
      Reject(:final status) => 'reject $status',
    };

void main() {
  final dialplan = Dialplan(_config, _directory);
  final fromAlice = FromExtension(_ext('100'));
  final fromDisabled = FromExtension(_ext('109', enabled: false));
  final fromCarrier = FromTrunk(_carrier);

  final table = <(String, CallOrigin, String, String)>[
    // Internal calls.
    ('other extension', fromAlice, '101', 'ext 101'),
    ('own extension', fromAlice, '100', 'ext 100'),
    ('disabled extension', fromAlice, '102', 'reject 480'),
    ('unknown extension', fromAlice, '103', 'reject 404'),
    // Emergency.
    (
      'emergency 112',
      fromAlice,
      '112',
      'trunk carrier 112 as +260211000000 (emergency)'
    ),
    (
      'emergency 999',
      fromAlice,
      '999',
      'trunk carrier 999 as +260211000000 (emergency)'
    ),
    (
      'emergency from a disabled extension',
      fromDisabled,
      '112',
      'trunk carrier 112 as +260211000000 (emergency)'
    ),
    // Outbound.
    (
      'national number',
      fromAlice,
      '0211123456',
      'trunk carrier +260211123456 as +260211000000'
    ),
    (
      'international, first trunk disabled',
      fromAlice,
      '00441234567',
      'trunk backup +441234567'
    ),
    (
      'already E.164',
      fromAlice,
      '+260977123456',
      'trunk carrier +260977123456 as +260211000000'
    ),
    ('rule matches but its trunk is missing', fromAlice, '8123', 'reject 503'),
    ('too short for any rule', fromAlice, '0', 'reject 404'),
    ('feature code without a rule', fromAlice, '*70', 'reject 404'),
    ('disabled caller', fromDisabled, '101', 'reject 403'),
    ('disabled caller dialling out', fromDisabled, '0211123456', 'reject 403'),
    // Malformed input.
    ('empty', fromAlice, '', 'reject 484'),
    ('letters', fromAlice, '12a', 'reject 484'),
    ('spaces', fromAlice, '021 112', 'reject 484'),
    // Inbound from the carrier.
    ('DID in E.164', fromCarrier, '+260211000100', 'ext 100'),
    ('DID without +', fromCarrier, '260211000100', 'ext 100'),
    ('DID to a disabled extension', fromCarrier, '+260211000102', 'reject 480'),
    ('DID to a deleted extension', fromCarrier, '+260211000199', 'reject 404'),
    ('unknown DID', fromCarrier, '+260211000555', 'reject 404'),
    ('national format is not a DID', fromCarrier, '0211000100', 'reject 404'),
    ('emergency number inbound', fromCarrier, '112', 'reject 404'),
    ('extension number inbound', fromCarrier, '100', 'reject 404'),
  ];

  group('Dialplan.route', () {
    for (final (name, origin, dialled, expected) in table) {
      test('$name: "$dialled" → $expected', () async {
        expect(_describe(await dialplan.route(origin, dialled)), expected);
      });
    }

    test('emergency uses the pinned trunk even when it is disabled', () async {
      final plan = Dialplan(
        DialplanConfig(
            emergencyNumbers: {'112'}, emergencyTrunk: TrunkId('broken')),
        _directory,
      );
      expect(_describe(await plan.route(fromAlice, '112')),
          'trunk broken 112 (emergency)');
    });

    test('emergency without a configured trunk is 503', () async {
      final plan =
          Dialplan(DialplanConfig(emergencyNumbers: {'112'}), _directory);
      expect(_describe(await plan.route(fromAlice, '112')), 'reject 503');
    });
  });
}
