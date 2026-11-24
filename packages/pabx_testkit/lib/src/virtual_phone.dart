import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'testbed.dart';

/// Outcome of a REGISTER exchange, after any digest retry.
final class RegistrationResult {
  const RegistrationResult({
    required this.statusCode,
    required this.reasonPhrase,
    required this.contacts,
    required this.challenged,
  });

  final int statusCode;
  final String reasonPhrase;

  /// Contacts the registrar reported as currently bound.
  final List<NameAddr> contacts;

  /// `true` when the registrar asked for digest credentials first.
  final bool challenged;

  bool get isSuccess => statusCode >= 200 && statusCode < 300;

  @override
  String toString() => 'RegistrationResult($statusCode $reasonPhrase)';
}

/// A scripted SIP user agent living on a [Testbed] network.
///
/// v0 supports REGISTER (with one digest retry). Calls arrive in P1.
final class VirtualPhone {
  VirtualPhone({
    required this.testbed,
    required this.user,
    required this.domain,
    required this.registrar,
    this.password,
    this.authUsername,
    Random? random,
  })  : _random = random ?? Random(user.hashCode),
        _responder = DigestResponder(random: random ?? Random(user.hashCode));

  final Testbed testbed;
  final String user;
  final String domain;

  /// Where REGISTER requests are sent.
  final Endpoint registrar;

  /// Digest password. When `null`, a 401 challenge is returned as-is.
  final String? password;

  /// Digest username when it differs from [user].
  final String? authUsername;

  final Random _random;
  final DigestResponder _responder;
  late final SipTransport _transport;
  StreamSubscription<InboundSipMessage>? _sub;

  late final String _registerCallId = '${_token()}@$user';
  late final String _fromTag = _token();
  var _cseq = 0;
  final Map<int, Completer<SipResponse>> _pending =
      <int, Completer<SipResponse>>{};

  Endpoint get localEndpoint => _transport.localEndpoint;

  /// `sip:user@host:port` as advertised in Contact.
  String get contactUri {
    final ep = localEndpoint;
    return 'sip:$user@${ep.address.address}:${ep.port}';
  }

  String get aor => 'sip:$user@$domain';

  Future<void> start({Endpoint? endpoint}) async {
    _transport = await testbed.transport(endpoint: endpoint);
    _sub = _transport.incoming.listen(_onMessage);
  }

  Future<void> close() async {
    await _sub?.cancel();
    _sub = null;
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(StateError('phone closed'));
    }
    _pending.clear();
  }

  /// Register [contactUri] for [expires] seconds.
  Future<RegistrationResult> register({int expires = 600}) =>
      _registerExchange(expires: expires);

  /// Remove this phone's binding (`Expires: 0`).
  Future<RegistrationResult> unregister() => _registerExchange(expires: 0);

  Future<RegistrationResult> _registerExchange({required int expires}) async {
    var response = await _sendRegister(expires: expires);
    var challenged = false;
    if (response.statusCode == 401 && password != null) {
      challenged = true;
      final challenge = response.parseWwwAuthenticates().firstWhere(
            (h) => h.scheme == 'digest',
            orElse: () => throw StateError('401 without a Digest challenge'),
          );
      final auth = _responder.answer(
        challenge: challenge,
        method: 'REGISTER',
        digestUri: 'sip:$domain',
        username: authUsername ?? user,
        password: password!,
      );
      response = await _sendRegister(
        expires: expires,
        authorization: auth.toString(),
      );
    } else if (response.statusCode == 401) {
      challenged = true;
    }
    return RegistrationResult(
      statusCode: response.statusCode,
      reasonPhrase: response.reasonPhrase,
      contacts: response.isSuccess ? response.parseContacts() : const [],
      challenged: challenged,
    );
  }

  Future<SipResponse> _sendRegister({
    required int expires,
    String? authorization,
  }) async {
    final cseq = ++_cseq;
    final ep = localEndpoint;
    final host = '${ep.address.address}:${ep.port}';
    final wire = StringBuffer()
      ..write('REGISTER sip:$domain SIP/2.0\r\n')
      ..write('Via: SIP/2.0/UDP $host;branch=z9hG4bK-${_token()};rport\r\n')
      ..write('Max-Forwards: 70\r\n')
      ..write('From: <$aor>;tag=$_fromTag\r\n')
      ..write('To: <$aor>\r\n')
      ..write('Call-ID: $_registerCallId\r\n')
      ..write('CSeq: $cseq REGISTER\r\n')
      ..write('Contact: <$contactUri>\r\n')
      ..write('Expires: $expires\r\n');
    if (authorization != null) {
      wire.write('Authorization: $authorization\r\n');
    }
    wire.write('Content-Length: 0\r\n\r\n');

    final completer = Completer<SipResponse>();
    _pending[cseq] = completer;
    await _transport.send(utf8.encode(wire.toString()), registrar);
    return completer.future;
  }

  void _onMessage(InboundSipMessage inbound) {
    final msg = inbound.message;
    if (msg is! SipResponse) return;
    if (msg.callId != _registerCallId) return;
    if (msg.statusCode < 200) return;
    final CSeqHeader cseq;
    try {
      cseq = msg.parseCSeq();
    } on SipParseError {
      return;
    }
    _pending.remove(cseq.sequence)?.complete(msg);
  }

  String _token() {
    const alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
    return String.fromCharCodes(
      List<int>.generate(
        10,
        (_) => alphabet.codeUnitAt(_random.nextInt(alphabet.length)),
      ),
    );
  }
}

extension on SipResponse {
  bool get isSuccess => statusCode >= 200 && statusCode < 300;
}
