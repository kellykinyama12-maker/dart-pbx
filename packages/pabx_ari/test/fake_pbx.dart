import 'dart:async';

import 'package:pabx_ari/pabx_ari.dart';
import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_cdr/pabx_cdr.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:sip_core/sip_core.dart';

final at = DateTime.utc(2026, 12, 10, 12);
ExtensionNumber n(String v) => ExtensionNumber(v);

Extension ext(String number, String user, {bool enabled = true}) => Extension(
      number: n(number),
      sipUser: SipUser(user),
      ha1: 'a' * 32,
      displayName: user[0].toUpperCase() + user.substring(1),
      enabled: enabled,
      callWaiting: number != '101',
      pickupGroup: 'sales',
      forward: number == '101'
          ? CallForwarding(noAnswer: '102')
          : CallForwarding.none,
    );

/// A PBX with alice (100, one device), bob (101, none), carol (102,
/// disabled), a pinged trunk with one host up and one down, and park
/// slots 701-702.
final class FakePbx implements AriPbx {
  final view = FakeView();
  final _extensions = {
    for (final e in [
      ext('100', 'alice'),
      ext('101', 'bob'),
      ext('102', 'carol', enabled: false),
    ])
      e.number: e,
  };

  @override
  Future<List<Extension>> extensions() async => [..._extensions.values];

  @override
  Future<Extension?> setExtensionFeatures(
    ExtensionNumber number, {
    bool? dnd,
    bool? callWaiting,
    CallForwarding? forward,
  }) async {
    final e = _extensions[number];
    if (e == null) return null;
    return _extensions[number] = e.copyWith(
      dnd: dnd,
      callWaiting: callWaiting,
      forward: forward,
    );
  }

  @override
  Future<List<Trunk>> trunks() async => [
        Trunk(
          id: TrunkId('carrier'),
          host: '192.0.2.1',
          failoverHosts: ['192.0.2.2'],
          optionsInterval: const Duration(seconds: 60),
        ),
      ];

  @override
  Future<List<AriDevice>> devicesOf(Extension e) async =>
      e.number.value == '100'
          ? [
              AriDevice(
                contact: 'sip:alice@198.51.100.7:5060',
                expiresAt: at.add(const Duration(minutes: 1)),
                transport: 'udp',
                address: '198.51.100.7',
                port: 5060,
              ),
            ]
          : const [];

  @override
  ({bool up, String? reason})? trunkHost(Trunk trunk, String host) =>
      host == '192.0.2.1'
          ? (up: true, reason: null)
          : (up: false, reason: 'timeout');

  @override
  ActivityView get activity => view;

  @override
  Iterable<String> get parkSlots => const ['701', '702'];

  @override
  final CustomLamps lamps = CustomLamps();

  /// Originations ([originate]); each is `orig-<n>`, and [onOriginate]
  /// sees it (to feed the call's events).
  final originated = <(ExtensionNumber, String)>[];
  final originateOptions = <OriginateOptions>[];
  void Function(String callId)? onOriginate;
  final hungUp = <String>[];

  /// bob (101) has no device; 999 doesn't exist; 555 isn't in the plan.
  @override
  Future<String> originate(
    ExtensionNumber extension,
    String dial, {
    OriginateOptions options = const OriginateOptions(),
  }) async {
    switch ((extension.value, dial)) {
      case ('999', _):
        throw const OriginateRefused(404, 'No Such Extension');
      case ('101', _):
        throw const OriginateRefused(480, 'Temporarily Unavailable');
      case (_, '555'):
        throw const OriginateRefused(404, 'Not Found');
    }
    originated.add((extension, dial));
    originateOptions.add(options);
    final id = 'orig-${originated.length}';
    onOriginate?.call(id);
    return id;
  }

  @override
  Future<void> hangup(String callId) async => hungUp.add(callId);

  /// Redirects and parks asked for; 555 isn't in the plan, slot 709
  /// doesn't exist.
  final redirected = <(String, bool, String)>[];
  final parked = <(String, bool, String)>[];

  @override
  Future<void> redirect(
    String callId, {
    required bool callerStays,
    required String dial,
  }) async {
    if (dial == '555') throw const CallControlRefused(404, 'Not Found');
    redirected.add((callId, callerStays, dial));
  }

  @override
  Future<String> park(
    String callId, {
    required bool parkCaller,
    String? slot,
  }) async {
    if (slot == '709') throw const CallControlRefused(404, 'No Such Slot');
    final s = slot ?? '701';
    parked.add((callId, parkCaller, s));
    return s;
  }
}

/// An [ActivityView] the test sets directly.
final class FakeView implements ActivityView {
  final Map<ExtensionNumber, List<ExtensionDialog>> dialogs = {};
  final Map<String, String> parked = {};

  @override
  Stream<void> get changes => const Stream.empty();

  @override
  List<ExtensionDialog> dialogsOf(ExtensionNumber number) =>
      dialogs[number] ?? const [];

  @override
  String? parkedAt(String slot) => parked[slot];

  @override
  NameAddr? parkedIdentity(String callId) => null;

  @override
  CallState? callState(String callId) => null;
}

/// alice (100) called 0977123456 via the carrier: answered.
List<PabxEvent> answeredTrunkCall(String callId) => [
      CallStarted(at,
          callId: callId,
          from: 'sip:100@pbx.test',
          to: '0977123456',
          callerExtension: n('100'),
          toTrunk: TrunkId('carrier')),
      CallAnswered(at.add(const Duration(seconds: 3)), callId: callId),
    ];

CdrRecord cdr(String callId, {String? caller, DateTime? ended}) => CdrRecord(
      callId: callId,
      startedAt: at,
      endedAt: ended ?? at,
      from: 'sip:${caller ?? '+260977000001'}@carrier',
      dialled: '101',
      callerExtension: caller == null ? null : n(caller),
      disposition: CallDisposition.answered,
    );
