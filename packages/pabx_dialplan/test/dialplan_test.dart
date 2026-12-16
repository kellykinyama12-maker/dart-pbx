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
  features: FeatureCodes(parkSlots: ['701', '702']),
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
      ToRingGroup(:final group) => 'group ${group.number}',
      ToPickup(:final target) => 'pickup ${target ?? 'group'}',
      ToParkSlot(:final slot) => 'park $slot',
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
    ('group pickup', fromAlice, '*8', 'pickup group'),
    ('directed pickup', fromAlice, '**101', 'pickup 101'),
    ('park slot', fromAlice, '702', 'park 702'),
    ('park slots are internal only', fromCarrier, '701', 'reject 404'),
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

    test('feature codes read from JSON, slots as a range', () {
      final f = FeatureCodes.fromJson(
        {'pickup': '*9', 'parkSlots': '701-703', 'parkTimeoutSeconds': 30},
      );
      expect(f.pickup, '*9');
      expect(f.parkSlots, ['701', '702', '703']);
      expect(f.parkTimeout, const Duration(seconds: 30));
      expect(f.stripWithhold('*670977123456'), ('0977123456', true));
      expect(f.stripWithhold('*67'), ('*67', false));
      expect(() => FeatureCodes.fromJson({'parkSlots': '9-1'}),
          throwsFormatException);
    });

    test('in-call codes: off by default, start with * or #, no prefixes', () {
      final off = FeatureCodes.fromJson({});
      expect((off.inCallTransfer, off.inCallPark), ('', ''));
      expect(off.inCallDigitTimeout, const Duration(seconds: 3));
      final f = FeatureCodes.fromJson({
        'inCallTransfer': '##',
        'inCallPark': '#72',
        'inCallDigitTimeoutSeconds': 5,
      });
      expect((f.inCallTransfer, f.inCallPark), ('##', '#72'));
      expect(FeatureCodes.fromJson(f.toJson()).inCallDigitTimeout,
          const Duration(seconds: 5));
      for (final bad in [
        {'inCallTransfer': '72'},
        {'inCallTransfer': '#', 'inCallPark': '#72'},
        {'inCallDigitTimeoutSeconds': 0},
      ]) {
        expect(() => FeatureCodes.fromJson(bad), throwsFormatException,
            reason: '$bad');
      }
    });

    test('emergency uses the pinned trunk even when it is disabled', () async {
      final plan = Dialplan(
        DialplanConfig(
            emergencyNumbers: {'112'}, emergencyTrunk: TrunkId('broken')),
        _directory,
      );
      expect(_describe(await plan.route(fromAlice, '112')),
          'trunk broken 112 (emergency)');
    });

    test('pbx routes: by origin, rewritten, never back to the PBX', () async {
      final ivr = _ext('103');
      final plan = Dialplan(
        DialplanConfig.fromJson({
          'pbxRoutes': [
            {'pattern': '_XXXX', 'target': '103', 'from': 'carrier'},
            {'pattern': '_6XXXX', 'target': '103', 'strip': 1},
          ],
          'outboundRules': [
            {'pattern': '_XXXX', 'trunk': 'carrier'},
          ],
        }),
        _Directory([
          ivr,
          ...[_ext('100')]
        ], [
          _carrier
        ], []),
      );
      Future<String> route(CallOrigin o, String d) async =>
          switch (await plan.route(o, d)) {
            ToExtension(:final extension, :final dialString) =>
              'ext ${extension.number} $dialString',
            final other => _describe(other),
          };

      expect(await route(fromCarrier, '4321'), 'ext 103 4321');
      expect(
          await route(fromAlice, '4321'), 'trunk carrier 4321 as +260211000000',
          reason: 'the first route is for the carrier only');
      expect(await route(fromAlice, '61234'), 'ext 103 1234');
      expect(await route(FromExtension(ivr), '61234'), 'reject 404',
          reason: 'not back to the PBX itself');
      expect(await route(fromCarrier, '+260211000100'), 'reject 404');
      expect(plan.config.toJson()['pbxRoutes'], hasLength(2));
    });

    group('ring groups', () {
      final plan = Dialplan(
        DialplanConfig(
          ringGroups: [
            RingGroup(
              number: ExtensionNumber('300'),
              members: [ExtensionNumber('100'), ExtensionNumber('101')],
            ),
            // Shadows extension 101 on purpose.
            RingGroup(
              number: ExtensionNumber('101'),
              members: [ExtensionNumber('100')],
            ),
          ],
        ),
        _Directory(
          [_ext('100'), _ext('101')],
          [],
          [
            InboundRoute(
              number: E164Number('+260211000300'),
              target: ExtensionNumber('300'),
            ),
          ],
        ),
      );

      test('a group number rings the group, before an extension', () async {
        expect(_describe(await plan.route(fromAlice, '300')), 'group 300');
        expect(_describe(await plan.route(fromAlice, '101')), 'group 101');
      });

      test('trunk to trunk: DIDs to a trunk; dialling out only with dialOut',
          () async {
        final teams = Trunk(
            id: TrunkId('teams'),
            host: 'sip.pstnhub.microsoft.com',
            dialOut: true);
        final plan = Dialplan(
          DialplanConfig(outboundRules: [
            _rule('_+.', 'teams'),
            _rule('_+.', 'carrier'),
          ]),
          _Directory(
            [],
            [_carrier, teams],
            [
              InboundRoute(
                  number: E164Number('+260211000300'), trunk: TrunkId('teams')),
              InboundRoute(
                  number: E164Number('+260211000301'),
                  trunk: TrunkId('carrier')),
            ],
          ),
        );
        // A carrier DID goes to the Teams user who has it.
        expect(_describe(await plan.route(fromCarrier, '260211000300')),
            'trunk teams +260211000300');
        // Never back where it came from.
        expect(_describe(await plan.route(fromCarrier, '+260211000301')),
            'reject 482');
        // A carrier can't dial out through the PBX (no dialOut)...
        expect(_describe(await plan.route(fromCarrier, '+260977123456')),
            'reject 404');
        // ...Teams can, skipping its own trunk's rules.
        expect(_describe(await plan.route(FromTrunk(teams), '+260977123456')),
            'trunk carrier +260977123456 as +260211000000');
      });

      test('an inbound route has a target or a trunk', () {
        expect(
            InboundRoute.fromJson({'number': '+260211000300', 'trunk': 'teams'})
                .toJson(),
            {'number': '+260211000300', 'trunk': 'teams'});
        for (final bad in [
          {'number': '+260211000300'},
          {'number': '+260211000300', 'trunk': 'teams', 'target': '100'},
        ]) {
          expect(() => InboundRoute.fromJson(bad), throwsFormatException);
        }
        expect(
            Trunk.fromJson({'id': 'teams', 'type': 'teams'}).dialOut, isTrue);
        expect(
            Trunk.fromJson({'id': 'c', 'host': 'c.example'}).dialOut, isFalse);
      });

      test('a DID can target a group', () async {
        expect(
          _describe(await plan.route(fromCarrier, '+260211000300')),
          'group 300',
        );
      });

      test('reads and writes JSON', () {
        final config = DialplanConfig.fromJson({
          'ringGroups': [
            {
              'number': '300',
              'members': ['100', '101'],
              'strategy': 'roundRobin',
              'memberRingSeconds': 10,
              'overflow': '0977123456',
            },
          ],
        });
        final g = config.ringGroups[ExtensionNumber('300')]!;

        expect(g.strategy, RingStrategy.roundRobin);
        expect(g.memberRingTime, const Duration(seconds: 10));
        expect(g.overflow, '0977123456');
        expect(
          DialplanConfig.fromJson(config.toJson()).toJson(),
          config.toJson(),
        );
        for (final bad in [
          {'number': '300', 'members': <String>[]},
          {
            'number': '300',
            'members': ['100'],
            'strategy': 'random'
          },
          {
            'number': '300',
            'members': ['1']
          },
        ]) {
          expect(
            () => DialplanConfig.fromJson({
              'ringGroups': [bad],
            }),
            throwsA(anyOf(isFormatException, isArgumentError)),
            reason: '$bad',
          );
        }
      });
    });

    test('emergency without a configured trunk is 503', () async {
      final plan =
          Dialplan(DialplanConfig(emergencyNumbers: {'112'}), _directory);
      expect(_describe(await plan.route(fromAlice, '112')), 'reject 503');
    });
  });
}
