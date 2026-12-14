import 'dart:async';
import 'dart:convert';

import 'package:sip_core/sip_core.dart';
import 'package:sip_dialog/sip_dialog.dart';
import 'package:sip_uac/sip_uac.dart';
import 'package:sip_uas/sip_uas.dart';
import 'package:sip_transport/sip_transport.dart';

/// Operations a call needs from the phone that owns it.
abstract interface class CallOwner {
  Future<int> sendInDialog(
    Dialog dialog,
    String method,
    Endpoint destination, {
    List<int> body,
    String? contentType,
  });
  void forget(Dialog dialog);
}

/// A call this phone placed.
final class OutgoingCall {
  OutgoingCall(this._owner, this.target, this.destination);

  final CallOwner _owner;

  /// Dialled user part, e.g. `101` or `0977123456`.
  final String target;
  final Endpoint destination;

  final Completer<UacInviteHandle> _firstHandle = Completer<UacInviteHandle>();
  UacInviteHandle? _handle;
  final Completer<SipResponse> _final = Completer<SipResponse>();
  final Completer<void> _remoteHangup = Completer<void>();

  /// Provisional status codes received (after authentication), in order.
  final List<int> provisionalCodes = <int>[];

  /// `true` when the PBX demanded digest credentials first.
  var challenged = false;

  /// Final response to the (authenticated) INVITE.
  Future<SipResponse> get finalResponse => _final.future;

  /// Completes when the far end hangs up an established call.
  Future<void> get remoteHangup => _remoteHangup.future;

  Dialog? get dialog => _handle?.dialog;

  /// CANCEL the call while it is ringing.
  Future<void> cancel() async {
    await _firstHandle.future;
    await _handle!.cancel();
  }

  /// Send BYE on the established call. Returns the BYE's final status.
  Future<int> hangup() async {
    final d = dialog;
    if (d == null) throw StateError('call is not established');
    final status = await _owner.sendInDialog(d, 'BYE', destination);
    if (status >= 200 && status < 300) _owner.forget(d);
    return status;
  }

  /// Sends INFO with [body] on the established call (by default a
  /// `application/dtmf-relay` key press). Returns its final status.
  Future<int> info(
    String body, {
    String contentType = 'application/dtmf-relay',
  }) {
    final d = dialog;
    if (d == null) throw StateError('call is not established');
    return _owner.sendInDialog(d, 'INFO', destination,
        body: utf8.encode(body), contentType: contentType);
  }

  // ---- used by VirtualPhone ----

  void attach(UacInviteHandle handle) {
    _handle = handle;
    if (!_firstHandle.isCompleted) _firstHandle.complete(handle);
    handle.responses.listen((r) {
      if (r.statusCode > 100 && r.statusCode < 200) {
        provisionalCodes.add(r.statusCode);
      }
    });
  }

  void finish(SipResponse response) {
    if (!_final.isCompleted) _final.complete(response);
  }

  void fail(Object error, StackTrace stack) {
    if (!_firstHandle.isCompleted) _firstHandle.completeError(error, stack);
    if (!_final.isCompleted) _final.completeError(error, stack);
  }

  void remoteHungUp() {
    if (!_remoteHangup.isCompleted) _remoteHangup.complete();
  }
}

/// A call arriving at this phone. The phone answers 180 Ringing at once;
/// the test then calls [answer] or [reject].
final class IncomingCall {
  IncomingCall(this._owner, this.inbound, this.context, this._answerSdp);

  final CallOwner _owner;
  final InboundSipMessage inbound;
  final UasInviteContext context;
  final String _answerSdp;

  final Completer<UasReply> _decision = Completer<UasReply>();
  final Completer<void> _cancelled = Completer<void>();
  final Completer<void> _established = Completer<void>();
  final Completer<void> _remoteHangup = Completer<void>();

  SipRequest get invite => inbound.message as SipRequest;
  String get callId => invite.callId!;

  /// The From header as the PBX presented the caller.
  NameAddr get from => invite.parseFrom();

  /// Completes if the caller CANCELs before an answer.
  Future<void> get cancelled => _cancelled.future;

  /// Completes when the PBX ACKs our 200 OK.
  Future<void> get established => _established.future;

  /// Completes when the far end hangs up the established call.
  Future<void> get remoteHangup => _remoteHangup.future;

  bool get isPending => !_decision.isCompleted;

  /// Answers with the phone's SDP, or [sdp].
  void answer({String? sdp}) => _decide(
        UasReply.ok(
          body: (sdp ?? _answerSdp).codeUnits,
          contentType: 'application/sdp',
        ),
      );

  void reject(int status, String reason) =>
      _decide(UasReply.status(status, reason));

  /// Send BYE on the established call. Returns the BYE's final status.
  Future<int> hangup() async {
    final status = await _owner.sendInDialog(
      context.dialog,
      'BYE',
      inbound.source,
    );
    if (status >= 200 && status < 300) _owner.forget(context.dialog);
    return status;
  }

  /// Sends INFO with [body] on the established call (by default a
  /// `application/dtmf-relay` key press). Returns its final status.
  Future<int> info(
    String body, {
    String contentType = 'application/dtmf-relay',
  }) =>
      _owner.sendInDialog(context.dialog, 'INFO', inbound.source,
          body: utf8.encode(body), contentType: contentType);

  // ---- used by VirtualPhone ----

  Future<UasReply> get decision => _decision.future;

  void _decide(UasReply reply) {
    if (_decision.isCompleted) throw StateError('call already decided');
    _decision.complete(reply);
  }

  void cancelledByCaller() {
    if (!_cancelled.isCompleted) _cancelled.complete();
    if (!_decision.isCompleted) {
      _decision.complete(UasReply.status(487, 'Request Terminated'));
    }
  }

  void acked() {
    if (!_established.isCompleted) _established.complete();
  }

  void remoteHungUp() {
    if (!_remoteHangup.isCompleted) _remoteHangup.complete();
  }
}
