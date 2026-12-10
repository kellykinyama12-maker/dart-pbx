import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_testnet/sip_testnet.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

Endpoint _tls(String ip) => Endpoint(
      address: InternetAddress(ip),
      port: 5061,
      protocol: TransportProtocol.tls,
    );

/// A Teams proxy that answers OPTIONS with [status].
final class _Proxy {
  _Proxy(VirtualNetwork network, String ip)
      : transport = VirtualSipTransport(network: network, endpoint: _tls(ip));

  final VirtualSipTransport transport;
  int status = 200;
  final requests = <SipRequest>[];

  Future<void> start() async {
    await transport.start();
    transport.incoming.listen((m) {
      final req = m.message as SipRequest;
      requests.add(req);
      final wire = StringBuffer('SIP/2.0 $status Reply\r\n');
      for (final h in ['via', 'from', 'to', 'call-id', 'cseq']) {
        for (final v in req.headersOf(h)) {
          wire.write('$h: ${v.value()}\r\n');
        }
      }
      wire.write('Content-Length: 0\r\n\r\n');
      unawaited(transport.send(utf8.encode('$wire'), m.source));
    });
  }
}

void main() {
  late FakeScheduler scheduler;
  late VirtualNetwork network;
  late VirtualSipTransport pbx;
  late InMemoryPabxStore store;
  late TrunkMonitor monitor;
  late List<TrunkHostChange> changes;
  late Map<String, _Proxy> proxies;
  final resolved = <String, String>{};
  final base = DateTime.utc(2026, 12, 3, 12);

  setUp(() async {
    scheduler = FakeScheduler();
    network = VirtualNetwork(scheduler: scheduler);
    pbx = VirtualSipTransport(network: network, endpoint: _tls('10.0.0.254'));
    await pbx.start();
    store = InMemoryPabxStore();
    await store.trunks.put(
      Trunk.fromJson({
        'id': 'teams',
        'type': 'teams',
        'contactHost': 'sbc.example.com',
      }),
    );
    final dns = {
      for (final (i, h) in TeamsDirectRouting.hosts.indexed)
        h: InternetAddress('52.114.0.${i + 1}'),
    };
    resolved.clear();
    monitor = TrunkMonitor(
      transport: pbx,
      store: store,
      domain: 'pbx.test',
      contactFor: (_) =>
          NameAddr.parse('<sip:pbx@sbc.example.com:5061;transport=tls>'),
      resolveHost: (h) async => dns[h],
      scheduler: scheduler,
      clock: () => base.add(scheduler.now),
      onResolved: (t, a) => resolved[a.address] = t.id.value,
    );
    changes = [];
    monitor.changes.listen(changes.add);
    proxies = {
      for (final ip in ['52.114.0.1', '52.114.0.2']) ip: _Proxy(network, ip),
    };
    // sip3 (52.114.0.3) never answers.
    for (final p in proxies.values) {
      await p.start();
    }
  });

  tearDown(() async {
    await monitor.stop();
    await pbx.close();
  });

  /// Moves virtual time on by [span], letting async work run between
  /// steps.
  Future<void> advance(Duration span) async {
    const step = Duration(milliseconds: 250);
    for (var t = Duration.zero; t < span; t += step) {
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      scheduler.advance(step);
    }
    await Future<void>.delayed(Duration.zero);
  }

  test('pings every host with an FQDN Contact and tracks answers', () async {
    proxies['52.114.0.2']!.status = 503;
    await monitor.start();
    await advance(const Duration(seconds: 40));

    final options = proxies['52.114.0.1']!.requests.single;
    expect(options.method, 'OPTIONS');
    expect(
      options.requestUri,
      'sip:sip.pstnhub.microsoft.com:5061;transport=tls',
    );
    expect(options.parseContacts().single.uri.host, 'sbc.example.com');
    expect(options.parseFrom().uri.host, 'sbc.example.com');
    expect(monitor.ownsCallId(options.callId!), isFalse,
        reason: 'forgotten once answered');

    final trunk = (await store.trunks.byId(TrunkId('teams')))!;
    expect(
      [for (final h in trunk.hosts) monitor.isUp(trunk, h)],
      [true, false, false],
    );
    expect(
      [for (final h in trunk.hosts) monitor.hostState(trunk, h)],
      [
        (up: true, reason: null),
        (up: false, reason: '503 Reply'),
        (up: false, reason: 'timeout'),
      ],
    );
    expect(changes.map((c) => '$c'), [
      'trunk teams host sip2.pstnhub.microsoft.com down (503 Reply)',
      'trunk teams host sip3.pstnhub.microsoft.com down (timeout)',
    ]);
    expect(resolved['52.114.0.3'], 'teams');
  });

  test('pings once per interval, and reports recovery', () async {
    final sip2 = proxies['52.114.0.2']!..status = 503;
    await monitor.start();
    await advance(const Duration(seconds: 30));
    expect(sip2.requests, hasLength(1), reason: 'interval is 60 s');

    sip2.status = 200;
    await advance(const Duration(seconds: 40));
    expect(sip2.requests, hasLength(2));
    expect(
      changes.where((c) => c.host == 'sip2.pstnhub.microsoft.com').map(
            (c) => c.up,
          ),
      [false, true],
    );
  });
}
