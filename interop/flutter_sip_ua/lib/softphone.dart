import 'dart:async';

import 'package:flutter_sip_ua/sip/audio/audio_sink.dart';
import 'package:flutter_sip_ua/sip/audio/rtp_types.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';

/// A `flutter_sip_ua` [SipUserAgent] driven from a test.
///
/// The UA emits the same mutable [SipCall] object on every change, so
/// this wrapper keeps the latest object per call and polls its state
/// instead of matching individual stream events.
final class Softphone {
  Softphone(
    this.username, {
    required this.password,
    AudioSink Function()? audioSinkFactory,
    RtpPacketTap? rtpPacketTap,
  }) : ua = SipUserAgent(
         audioSinkFactory: audioSinkFactory,
         rtpPacketTap: rtpPacketTap,
       );

  final String username;
  final String password;
  final SipUserAgent ua;
  final Map<String, SipCall> calls = {};
  final List<String> log = [];
  final List<StreamSubscription<Object?>> _subs = [];

  /// Registers via [serverUri], default UDP to [pbxPort] on loopback.
  Future<void> start({
    required String domain,
    int? pbxPort,
    Uri? serverUri,
    SrtpMode srtp = SrtpMode.off,
  }) async {
    _subs
      ..add(ua.callStream.listen((c) => calls[c.id] = c))
      ..add(ua.logStream.listen(log.add));
    await ua.start(
      SipAccount(
        username: username,
        password: password,
        domain: domain,
        serverUri: serverUri ?? Uri.parse('sip:127.0.0.1:$pbxPort'),
        srtp: srtp,
      ),
    );
  }

  /// Waits until registration settles; returns the final state.
  Future<RegistrationState> registered({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    await waitFor(
      () =>
          ua.registrationState == RegistrationState.registered ||
          ua.registrationState == RegistrationState.failed,
      timeout: timeout,
      what: '$username registration',
    );
    return ua.registrationState;
  }

  Future<SipCall> call(String target) async {
    final call = await ua.makeCall(target);
    if (call == null) throw StateError('$username could not place a call');
    calls[call.id] = call;
    return call;
  }

  /// The next call ringing at this phone.
  Future<SipCall> incoming({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    SipCall? found;
    await waitFor(
      () {
        found = calls.values
            .where((c) => !c.outgoing && c.state == CallState.incomingRinging)
            .firstOrNull;
        return found != null;
      },
      timeout: timeout,
      what: '$username ringing',
    );
    return found!;
  }

  Future<void> expectState(
    SipCall call,
    CallState state, {
    Duration timeout = const Duration(seconds: 10),
  }) => waitFor(
    () => (calls[call.id] ?? call).state == state,
    timeout: timeout,
    what: '$username call ${call.id} to reach ${state.name}',
  );

  Future<void> stop() async {
    await ua.stop();
    for (final s in _subs) {
      await s.cancel();
    }
  }

  Future<void> waitFor(
    bool Function() condition, {
    required Duration timeout,
    required String what,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException(
          'timed out waiting for $what\n--- $username UA log ---\n'
          '${log.join('\n')}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }
}
