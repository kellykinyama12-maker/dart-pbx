import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:sip_uac/sip_uac.dart';
import 'package:sip_uas/sip_uas.dart';

import 'calls.dart';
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
/// REGISTERs with one digest retry. Places calls ([call], answering one
/// 401/407 challenge), receives them ([incomingCalls], ringing at once),
/// and hangs up or CANCELs. Requests and in-dialog responses run on
/// `sip_uac` / `sip_uas` transaction runners driven by the testbed's
/// clock, so lossy-network scenarios retransmit like a real phone.
///
/// The SDP is a fixed PCMU offer/answer; no media flows.
final class VirtualPhone implements CallOwner {
  VirtualPhone({
    required this.testbed,
    required this.user,
    required this.domain,
    required this.registrar,
    this.password,
    this.authUsername,
    this.sdp,
    Random? random,
    Scheduler? scheduler,
  })  : _scheduler = scheduler ?? testbed.scheduler,
        _random = random ?? Random(Object.hash(user, domain)),
        _responder = DigestResponder(
            random: random ?? Random(Object.hash(user, domain)));

  final Testbed testbed;
  final String user;
  final String domain;

  /// The PBX: where REGISTERs and INVITEs are sent.
  final Endpoint registrar;

  /// Digest password. When `null`, a 401 challenge is returned as-is.
  final String? password;

  /// Digest username when it differs from [user].
  final String? authUsername;

  /// The SDP its INVITEs and answers carry, when not its own G.711 one
  /// (e.g. a browser's, for a phone whose media is a real WebRTC stack).
  final String Function()? sdp;

  /// Timers of its transactions: the testbed's virtual clock, or e.g. a
  /// `SystemScheduler` for a phone on a real transport.
  final Scheduler _scheduler;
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

  /// `sip:user@host:port` as advertised in Contact (with `transport=`
  /// when it isn't UDP).
  String get contactUri {
    final ep = localEndpoint;
    final transport = ep.protocol == TransportProtocol.udp
        ? ''
        : ';transport=${ep.protocol.token.toLowerCase()}';
    return 'sip:$user@${ep.address.address}:${ep.port}$transport';
  }

  String get aor => 'sip:$user@$domain';

  late final NameAddr _localContact = NameAddr.parse('<$contactUri>');
  final DialogStore _dialogs = InMemoryDialogStore();
  late final TransactionalUacRunner _uac;
  late final TransactionalUasRunner _uas;
  final StreamController<IncomingCall> _incoming =
      StreamController<IncomingCall>.broadcast(sync: true);
  final Map<String, IncomingCall> _ringing = <String, IncomingCall>{};
  final Map<DialogId, OutgoingCall> _outgoing = <DialogId, OutgoingCall>{};
  final Map<DialogId, IncomingCall> _answered = <DialogId, IncomingCall>{};

  /// Calls arriving at this phone, already answered with 180 Ringing.
  Stream<IncomingCall> get incomingCalls => _incoming.stream;

  /// Requests received inside this phone's calls (BYE, INFO, re-INVITE…).
  Stream<SipRequest> get inDialogRequests => _inDialog.stream;
  final StreamController<SipRequest> _inDialog =
      StreamController<SipRequest>.broadcast(sync: true);

  /// Starts on [transport] (already started; e.g. a real one), else on a
  /// new testbed transport at [endpoint].
  Future<void> start({Endpoint? endpoint, SipTransport? transport}) async {
    _transport = transport ?? await testbed.transport(endpoint: endpoint);
    _sub = _transport.incoming.listen(_onMessage);
    _uac = TransactionalUacRunner(
      transport: _transport,
      localContact: _localContact,
      scheduler: _scheduler,
      dialogStore: _dialogs,
    );
    _uas = TransactionalUasRunner(
      transport: _transport,
      dialogStore: _dialogs,
      localContact: _localContact,
      scheduler: _scheduler,
      onInvite: _onInvite,
      onAck: _onAck,
      onInDialogRequest: _onInDialog,
      onNonDialogRequest: _onNonDialog,
    );
    _uac.start();
    await _uas.start();
  }

  Future<void> close() async {
    await _uas.stop();
    await _uac.stop();
    await _incoming.close();
    await _inDialog.close();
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
      ..write('Via: SIP/2.0/${ep.protocol.token} $host;'
          'branch=z9hG4bK-${_token()};rport\r\n')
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

  // ---------------- calls ----------------

  /// Place a call to [target] (a user part such as `101`). Returns once
  /// the INVITE is sent; await [OutgoingCall.finalResponse] for the
  /// outcome. One 401/407 challenge is answered when [password] is set.
  Future<OutgoingCall> call(String target) async {
    final call = OutgoingCall(this, target, registrar);
    unawaited(_placeCall(call));
    return call;
  }

  Future<void> _placeCall(OutgoingCall call) async {
    final callId = '${_token()}@$user';
    final fromTag = _token();
    try {
      var handle = await _uac.invite(
        _invite(call.target, callId: callId, fromTag: fromTag, cseq: 1),
        registrar,
      );
      call.attach(handle);
      var fin = await handle.finalResponse;
      final code = fin.statusCode;
      if ((code == 401 || code == 407) && password != null) {
        call.challenged = true;
        final challenges = code == 407
            ? fin.parseProxyAuthenticates()
            : fin.parseWwwAuthenticates();
        final credentials = _responder.answer(
          challenge: challenges.firstWhere((h) => h.scheme == 'digest'),
          method: 'INVITE',
          digestUri: 'sip:${call.target}@$domain',
          username: authUsername ?? user,
          password: password!,
        );
        handle = await _uac.invite(
          _invite(
            call.target,
            callId: callId,
            fromTag: fromTag,
            cseq: 2,
            authorization: MapEntry(
              code == 407 ? 'Proxy-Authorization' : 'Authorization',
              '$credentials',
            ),
          ),
          registrar,
        );
        call.attach(handle);
        fin = await handle.finalResponse;
      }
      if (fin.statusCode >= 200 && fin.statusCode < 300) {
        await handle.ack();
        final dialog = handle.dialog;
        if (dialog != null) _outgoing[dialog.id] = call;
      }
      call.finish(fin);
    } catch (e, st) {
      call.fail(e, st);
    }
  }

  OutboundRequest _invite(
    String target, {
    required String callId,
    required String fromTag,
    required int cseq,
    MapEntry<String, String>? authorization,
  }) =>
      OutboundRequest(
        method: 'INVITE',
        requestUri: SipUri.parse('sip:$target@$domain'),
        from: NameAddr.parse('<$aor>;tag=$fromTag'),
        to: NameAddr.parse('<sip:$target@$domain>'),
        callId: callId,
        cseq: cseq,
        body: utf8.encode(_sdp()),
        contentType: 'application/sdp',
        extraHeaders: [if (authorization != null) authorization],
      );

  Future<UasReply> _onInvite(
    InboundSipMessage inbound,
    UasInviteContext ctx,
  ) async {
    final call = IncomingCall(this, inbound, ctx, _sdp());
    _ringing[call.callId] = call;
    _incoming.add(call);
    try {
      if (call.isPending) await ctx.sendProvisional(UasReply.ringing());
      final reply = await call.decision;
      if (reply is UasStatusReply && reply.isSuccess) {
        _answered[ctx.dialog.id] = call;
      }
      return reply;
    } finally {
      _ringing.remove(call.callId);
    }
  }

  void _onAck(Dialog dialog, InboundSipMessage inbound) =>
      _answered[dialog.id]?.acked();

  UasReply _onInDialog(Dialog dialog, InboundSipMessage inbound) {
    final req = inbound.message as SipRequest;
    if (!_inDialog.isClosed) _inDialog.add(req);
    switch (req.method) {
      case 'BYE':
        _outgoing.remove(dialog.id)?.remoteHungUp();
        _answered.remove(dialog.id)?.remoteHungUp();
        return UasReply.ok();
      case 'INVITE' || 'UPDATE':
        return UasReply.ok(
          body: utf8.encode(_sdp()),
          contentType: 'application/sdp',
        );
      default:
        return UasReply.ok();
    }
  }

  UasReply _onNonDialog(InboundSipMessage inbound) {
    final req = inbound.message as SipRequest;
    switch (req.method) {
      case 'CANCEL':
        final call = _ringing[req.callId];
        if (call == null) {
          return UasReply.status(481, 'Call/Transaction Does Not Exist');
        }
        call.cancelledByCaller();
        return UasReply.ok();
      case 'OPTIONS':
        return UasReply.ok();
      default:
        return UasReply.status(405, 'Method Not Allowed');
    }
  }

  @override
  Future<int> sendInDialog(
    Dialog dialog,
    String method,
    Endpoint destination, {
    List<int> body = const [],
    String? contentType,
  }) async {
    final ep = localEndpoint;
    final via = ViaHeader(
      protocolName: 'SIP',
      protocolVersion: '2.0',
      transport: ep.protocol.token,
      host: ep.address.address,
      port: ep.port,
      params: SipParams.fromEntries([
        MapEntry('branch', 'z9hG4bK-${_token()}'),
      ]),
    );
    final bytes = dialog.buildRequest(
      method: method,
      via: via,
      contact: _localContact,
      body: body,
      contentType: contentType,
    );
    final request = const SipParser().parse(bytes) as SipRequest;
    final tx = _uac.manager.createNonInviteClient(
      request: request,
      requestBytes: Uint8List.fromList(bytes),
      destination: destination,
    );
    final result = Completer<int>();
    final sub = tx.events.listen((event) {
      if (result.isCompleted) return;
      switch (event) {
        case FinalResponseEvent(:final response):
          result.complete(response.statusCode);
        case TransactionTimeoutEvent():
          result.complete(408);
        case TransportFailureEvent(:final error):
          result.completeError(error);
        default:
          break;
      }
    });
    try {
      tx.start();
      return await result.future;
    } finally {
      await sub.cancel();
    }
  }

  @override
  void forget(Dialog dialog) {
    dialog.terminate();
    _dialogs.remove(dialog.id);
    _outgoing.remove(dialog.id);
    _answered.remove(dialog.id);
  }

  String _sdp() {
    if (sdp case final custom?) return custom();
    final ip = localEndpoint.address.address;
    final port = 20000 + (user.hashCode % 1000) * 2;
    return 'v=0\r\n'
        'o=$user 1 1 IN IP4 $ip\r\n'
        's=-\r\n'
        'c=IN IP4 $ip\r\n'
        't=0 0\r\n'
        'm=audio $port RTP/AVP 0\r\n'
        'a=rtpmap:0 PCMU/8000\r\n';
  }

  // ---------------- REGISTER ----------------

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
