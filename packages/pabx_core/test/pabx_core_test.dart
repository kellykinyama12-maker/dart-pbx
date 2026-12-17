import 'dart:io';

import 'package:pabx_core/pabx_core.dart';
import 'package:test/test.dart';

const _ha1 = '0123456789abcdef0123456789abcdef';

void main() {
  group('value types', () {
    final cases =
        <(String, Object? Function(String), List<String>, List<String>)>[
      (
        'ExtensionNumber',
        ExtensionNumber.tryParse,
        ['10', '100', '2001', '0123456789'],
        ['', '1', '10a', '12345678901', '+100', ' 100']
      ),
      (
        'E164Number',
        E164Number.tryParse,
        ['+12', '+260211123456', '+123456789012345'],
        ['260211', '+0211', '+1', '+1234567890123456', '+26 021']
      ),
      (
        'SipUser',
        SipUser.tryParse,
        ['alice', 'a.b_c-d+1', 'A' * 64],
        ['', 'a b', 'a@b', 'a:b', 'A' * 65]
      ),
      (
        'TrunkId',
        TrunkId.tryParse,
        ['carrier1', 'my-trunk_2', 'a' * 32],
        ['', 'Carrier', '-x', 'a b', 'a' * 33]
      ),
    ];
    for (final (name, parse, valid, invalid) in cases) {
      test('$name accepts valid and rejects invalid input', () {
        for (final v in valid) {
          expect(parse(v), isNotNull, reason: '"$v" should be valid');
        }
        for (final v in invalid) {
          expect(parse(v), isNull, reason: '"$v" should be invalid');
        }
      });
    }

    test('constructors throw FormatException on invalid input', () {
      expect(() => ExtensionNumber('1'), throwsFormatException);
      expect(() => E164Number('0211'), throwsFormatException);
      expect(() => SipUser('a b'), throwsFormatException);
      expect(() => TrunkId('UPPER'), throwsFormatException);
    });

    test('equality is by type and value', () {
      expect(ExtensionNumber('100'), ExtensionNumber('100'));
      expect(ExtensionNumber('100').hashCode, ExtensionNumber('100').hashCode);
      expect(ExtensionNumber('100'), isNot(equals(SipUser('100'))));
    });
  });

  group('tenants', () {
    test('ids can be the first label of a host name', () {
      expect(TenantId('nexus').value, 'nexus');
      expect(TenantId('a-1').value, 'a-1');
      for (final bad in ['', 'Nexus', '-a', 'a-', 'a_b', 'a.b', 'x' * 64]) {
        expect(() => TenantId(bad), throwsFormatException, reason: bad);
        expect(TenantId.tryParse(bad), isNull);
      }
      expect(TenantId('default'), TenantId.defaultTenant);
      expect(TenantId.defaultTenant.isDefault, isTrue);
    });

    test('a tenant: domains lower case and checked, realm, derived FQDN', () {
      final t = Tenant(
        id: TenantId('nexus'),
        domains: ['PBX.nexus.example', 'nexus.example.com'],
      );
      expect(t.name, 'nexus');
      expect(t.domains, ['pbx.nexus.example', 'nexus.example.com']);
      expect(t.realm, 'pbx.nexus.example');
      expect(t.derivedFqdn('SBC1.example.com'), 'nexus.sbc1.example.com');
      expect(Tenant(id: TenantId('teams-only')).realm, isNull);
      expect(t.toJson(), {
        'id': 'nexus',
        'domains': ['pbx.nexus.example', 'nexus.example.com'],
      });
      for (final bad in [
        ['bad host'],
        ['a.com', 'A.com'],
        ['-a.com'],
      ]) {
        expect(() => Tenant(id: TenantId('t'), domains: bad),
            throwsFormatException,
            reason: '$bad');
      }
    });

    test('events are in the default tenant unless told otherwise', () {
      final at = DateTime.utc(2026);
      expect(
          CallEnded(at, callId: 'c', disposition: CallDisposition.answered)
              .tenant,
          TenantId.defaultTenant);
      expect(
          DeviceRegistered(at,
                  tenant: TenantId('nexus'),
                  extension: ExtensionNumber('100'),
                  contact: 'sip:a@b',
                  expires: Duration.zero)
              .tenant,
          TenantId('nexus'));
    });
  });

  group('Extension', () {
    test('round-trips through JSON', () {
      final ext = Extension(
        number: ExtensionNumber('100'),
        sipUser: SipUser('alice'),
        ha1: _ha1,
        displayName: 'Alice',
        maxDevices: 2,
        enabled: false,
        srtp: SrtpPolicy.required,
      );
      final copy = Extension.fromJson(ext.toJson());
      expect(copy.toJson(), ext.toJson());
      expect(copy.srtp, SrtpPolicy.required);
    });

    test('applies defaults for optional JSON fields', () {
      final ext = Extension.fromJson(
        {'number': '100', 'sipUser': 'alice', 'ha1': _ha1},
      );
      expect(ext.maxDevices, 3);
      expect(ext.enabled, isTrue);
      expect(ext.displayName, isNull);
      expect(ext.srtp, SrtpPolicy.optional);
      expect(ext.toJson(), isNot(contains('srtp')));
    });

    test('reads srtp: dtls (a WebRTC browser)', () {
      final ext = Extension.fromJson(
        {'number': '100', 'sipUser': 'a', 'ha1': _ha1, 'srtp': 'dtls'},
      );
      expect(ext.srtp, SrtpPolicy.dtls);
      expect(ext.toJson()['srtp'], 'dtls');
    });

    test('reads srtp: roq (RTP over QUIC)', () {
      final ext = Extension.fromJson(
        {'number': '100', 'sipUser': 'a', 'ha1': _ha1, 'srtp': 'roq'},
      );
      expect(ext.srtp, SrtpPolicy.roq);
      expect(ext.toJson()['srtp'], 'roq');
    });

    test('reads forwarding, DND and call waiting', () {
      final ext = Extension.fromJson({
        'number': '101',
        'sipUser': 'bob',
        'ha1': _ha1,
        'forward': {
          'busy': '200',
          'noAnswer': '0977123456',
          'noAnswerSeconds': 15
        },
        'dnd': true,
        'callWaiting': false,
      });

      expect(ext.forward.busy, '200');
      expect(ext.forward.noAnswer, '0977123456');
      expect(ext.forward.noAnswerAfter, const Duration(seconds: 15));
      expect(ext.forward.always, isNull);
      expect((ext.dnd, ext.callWaiting), (true, false));
      expect(Extension.fromJson(ext.toJson()).toJson(), ext.toJson());
      expect(
        Extension.fromJson({'number': '100', 'sipUser': 'a', 'ha1': _ha1})
            .toJson(),
        isNot(contains('forward')),
      );
      expect(() => CallForwarding(always: 'sip:x'), throwsFormatException);
    });

    test('reads a codec list and rejects unknown codecs', () {
      final ext = Extension.fromJson({
        'number': '100',
        'sipUser': 'a',
        'ha1': _ha1,
        'codecs': ['g722', 'pcma'],
      });

      expect(ext.codecs, ['g722', 'pcma']);
      expect(Extension.fromJson(ext.toJson()).codecs, ['g722', 'pcma']);
      for (final bad in [
        ['speex'],
        <String>[],
        'pcmu',
      ]) {
        expect(
          () => Extension.fromJson(
            {'number': '100', 'sipUser': 'a', 'ha1': _ha1, 'codecs': bad},
          ),
          throwsFormatException,
          reason: '$bad',
        );
      }
    });

    test('rejects an unknown SRTP policy', () {
      expect(
        () => Extension.fromJson(
          {'number': '100', 'sipUser': 'a', 'ha1': _ha1, 'srtp': 'maybe'},
        ),
        throwsFormatException,
      );
    });

    test('rejects a malformed HA1 and a zero device limit', () {
      Extension make({String ha1 = _ha1, int maxDevices = 1}) => Extension(
            number: ExtensionNumber('100'),
            sipUser: SipUser('alice'),
            ha1: ha1,
            maxDevices: maxDevices,
          );
      expect(() => make(ha1: 'secret'), throwsFormatException);
      expect(() => make(ha1: _ha1.toUpperCase()), throwsFormatException);
      expect(() => make(maxDevices: 0), throwsArgumentError);
    });

    test('JSON errors name the offending key', () {
      expect(
        () => Extension.fromJson({'number': 100, 'sipUser': 'a', 'ha1': _ha1}),
        throwsA(
          isA<FormatException>()
              .having((e) => e.message, 'message', contains('"number"')),
        ),
      );
    });
  });

  group('Trunk', () {
    test('round-trips through JSON', () {
      final trunk = Trunk(
        id: TrunkId('carrier'),
        host: 'sip.carrier.example',
        port: 5061,
        transport: TrunkTransport.tls,
        credentials: const TrunkCredentials(
          username: 'acct',
          password: 'pw',
          realm: 'carrier',
        ),
        register: true,
        callerId: E164Number('+260211000000'),
        fromDomain: 'pbx.example',
        maxChannels: 4,
      );
      expect(Trunk.fromJson(trunk.toJson()).toJson(), trunk.toJson());
    });

    test('rejects invalid settings', () {
      expect(
        () => Trunk(id: TrunkId('t'), host: 'bad host'),
        throwsFormatException,
      );
      expect(
        () => Trunk(id: TrunkId('t'), host: 'h', port: 0),
        throwsArgumentError,
      );
      expect(
        () => Trunk(id: TrunkId('t'), host: 'h', register: true),
        throwsArgumentError,
        reason: 'registering needs credentials',
      );
      expect(
        () => Trunk.fromJson({'id': 't', 'host': 'h', 'transport': 'sctp'}),
        throwsFormatException,
      );
    });

    test('type teams fills in Direct Routing defaults', () {
      final teams = Trunk.fromJson({
        'id': 'teams',
        'type': 'teams',
        'contactHost': 'sbc.example.com',
      });

      expect(teams.hosts, TeamsDirectRouting.hosts);
      expect((teams.port, teams.transport), (5061, TrunkTransport.tls));
      expect(teams.srtp, SrtpPolicy.required);
      expect(teams.isSource(InternetAddress('52.113.4.5')), isTrue);
      expect(teams.isSource(InternetAddress('52.123.255.1')), isTrue);
      expect(teams.isSource(InternetAddress('52.116.0.1')), isFalse);
      expect(
        (teams.fqdnContact, teams.userPhone, teams.allowRefer),
        (true, true, false),
      );
      expect(teams.optionsInterval, const Duration(seconds: 60));
      expect(Trunk.fromJson(teams.toJson()).toJson(), teams.toJson());

      final quiet = Trunk.fromJson({
        'id': 'teams',
        'type': 'teams',
        'optionsIntervalSeconds': 0,
        'failoverHosts': <String>[],
      });
      expect((quiet.optionsInterval, quiet.hosts.length), (null, 1));
      expect(
        () => Trunk.fromJson({'id': 't', 'type': 'pbx', 'host': 'h'}),
        throwsFormatException,
      );
    });

    test('IpSubnet matches by prefix', () {
      final v6 = IpSubnet.parse('2001:db8::/32');
      expect(v6.contains(InternetAddress('2001:db8:1::5')), isTrue);
      expect(v6.contains(InternetAddress('2001:db9::5')), isFalse);
      expect(v6.contains(InternetAddress('52.112.0.1')), isFalse);
      expect(
        IpSubnet.parse('192.0.2.7').contains(InternetAddress('192.0.2.7')),
        isTrue,
      );
      expect(() => IpSubnet.parse('192.0.2.0/33'), throwsFormatException);
      expect(() => IpSubnet.parse('host/24'), throwsFormatException);
    });
  });

  test('InboundRoute round-trips through JSON', () {
    final route = InboundRoute(
      number: E164Number('+260211000100'),
      target: ExtensionNumber('100'),
      description: 'reception',
    );
    expect(InboundRoute.fromJson(route.toJson()).toJson(), route.toJson());
  });

  group('PabxConfig', () {
    test('round-trips through JSON', () {
      final config = PabxConfig(
        domain: 'pbx.example.com',
        sipPort: 5070,
        media: MediaMode.rtpengine,
        rtpengineUrl: Uri.parse('http://127.0.0.1:2223'),
        ringTimeout: const Duration(seconds: 20),
      );
      expect(PabxConfig.fromJson(config.toJson()).toJson(), config.toJson());
    });

    test('reads in-process media settings', () {
      final config = PabxConfig.fromJson({
        'domain': 'pbx.test',
        'media': 'inprocess',
        'rtpPorts': '30000 - 30999',
        'mediaTimeoutSeconds': 90,
      });

      expect(config.media, MediaMode.inprocess);
      expect((config.rtpPortMin, config.rtpPortMax), (30000, 30999));
      expect(config.mediaTimeout, const Duration(seconds: 90));
      expect(PabxConfig.fromJson(config.toJson()).toJson(), config.toJson());
      expect(
        () => PabxConfig.fromJson({'domain': 'pbx.test', 'rtpPorts': 30000}),
        throwsFormatException,
      );
      expect(
        () => PabxConfig(domain: 'pbx.test', rtpPortMin: 80),
        throwsArgumentError,
      );
    });

    test('media workers: auto by default, a count, or 0', () {
      PabxConfig parse(Object? workers) => PabxConfig.fromJson({
            'domain': 'pbx.test',
            if (workers != null) 'mediaWorkers': workers,
          });
      expect(parse(null).mediaWorkers, isNull);
      expect(parse('auto').mediaWorkers, isNull);
      expect(parse(4).mediaWorkers, 4);
      expect(parse(0).mediaWorkers, 0);
      expect(parse(4).toJson()['mediaWorkers'], 4);
      expect(parse(null).toJson()['mediaWorkers'], 'auto');
      expect(PabxConfig.fromJson(parse(3).toJson()).mediaWorkers, 3);
      expect(() => parse('many'), throwsFormatException);
      expect(() => parse(-1), throwsArgumentError);
      expect(() => parse(65), throwsArgumentError);
    });

    test('SIP workers: off by default, auto, a count', () {
      PabxConfig parse(Object? workers) => PabxConfig.fromJson({
            'domain': 'pbx.test',
            if (workers != null) 'sipWorkers': workers,
          });
      expect(parse(null).sipWorkers, 0);
      expect(parse('auto').sipWorkers, isNull);
      expect(parse(2).sipWorkers, 2);
      expect(parse(null).toJson()['sipWorkers'], 0);
      expect(PabxConfig.fromJson(parse('auto').toJson()).sipWorkers, isNull);
      expect(PabxConfig.fromJson(parse(3).toJson()).sipWorkers, 3);
      expect(() => parse('many'), throwsFormatException);
      expect(() => parse(-1), throwsArgumentError);
    });

    test('rtpengine media requires a URL', () {
      expect(
        () => PabxConfig(domain: 'pbx.example', media: MediaMode.rtpengine),
        throwsArgumentError,
      );
    });

    test('rejects an invalid domain', () {
      expect(() => PabxConfig(domain: 'pbx example'), throwsFormatException);
      expect(() => PabxConfig(domain: '-pbx'), throwsFormatException);
    });

    test('defaults to one UDP listener on sipPort', () {
      final config = PabxConfig(domain: 'pbx.test', sipPort: 5070);
      expect(config.listeners.map((l) => '$l'), ['udp:5070']);
    });

    test('parses listeners, with default ports and TLS key material', () {
      final config = PabxConfig.fromJson({
        'domain': 'pbx.test',
        'listeners': [
          {'transport': 'udp'},
          {'transport': 'tcp'},
          {'transport': 'tls', 'certificate': 'c.pem', 'privateKey': 'k.pem'},
          {'transport': 'ws', 'port': 8088},
          {'transport': 'wss', 'certificate': 'c.pem', 'privateKey': 'k.pem'},
          {'transport': 'quic', 'certificate': 'c.pem', 'privateKey': 'k.pem'},
        ],
      });

      expect(config.listeners.map((l) => '$l'), [
        'udp:5060',
        'tcp:5060',
        'tls:5061',
        'ws:8088',
        'wss:8443',
        'quic:443',
      ]);
      expect(PabxConfig.fromJson(config.toJson()).toJson(), config.toJson());
    });

    test('rejects unusable listener sets', () {
      expect(
        () => SipListener(transport: SipTransportKind.tls),
        throwsArgumentError,
        reason: 'TLS needs a certificate',
      );
      expect(
        () => SipListener(transport: SipTransportKind.quic),
        throwsArgumentError,
        reason: 'so does QUIC',
      );
      expect(
        () => PabxConfig(domain: 'pbx.test', listeners: [
          SipListener(transport: SipTransportKind.udp),
          SipListener(transport: SipTransportKind.udp, port: 5070),
        ]),
        throwsArgumentError,
      );
      expect(
        () => SipListener.fromJson({'transport': 'sctp'}),
        throwsFormatException,
      );
    });
  });

  test('SIP INFO DTMF bodies', () {
    (String, int)? read(String? type, String body) => switch (dtmfFromInfo(
          type,
          body,
        )) {
          final d? => (d.digit, d.duration.inMilliseconds),
          null => null,
        };
    expect(read('application/dtmf-relay', 'Signal=5\r\nDuration=160\r\n'),
        ('5', 160));
    expect(
        read('Application/DTMF-Relay', 'signal= #\nduration = 90'), ('#', 90));
    expect(read('application/dtmf-relay', 'Signal=11'), ('#', 250),
        reason: 'event code; default duration');
    expect(read('application/dtmf', '*'), ('*', 250));
    expect(read('application/dtmf-relay', 'Signal=x'), isNull);
    expect(read('application/dtmf-relay', 'Duration=100'), isNull);
    expect(read('text/plain', '5'), isNull);
    expect(read(null, '5'), isNull);
  });
}
