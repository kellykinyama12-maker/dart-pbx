// flutter_sip_ua's SipUserAgent in a browser page, for the web interop
// test: compiled with `dart compile js` and driven over the DevTools
// protocol through the window.sip* functions below. Media is the web
// build's own (WebRtcMedia: the browser's RTCPeerConnection).
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_sip_ua/sip/sip_user_agent.dart';

final _ua = SipUserAgent();
final _calls = <String, SipCall>{};
final _log = <String>[];

Future<void> _until(bool Function() done, String what) async {
  final deadline = DateTime.now().add(const Duration(seconds: 15));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('timed out waiting for $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

JSPromise<JSString> _async(Future<String> Function() body) =>
    body().then((v) => v.toJS).toJS;

void main() {
  _ua.callStream.listen((c) => _calls[c.id] = c);
  _ua.logStream.listen(_log.add);
  final g = globalContext;

  g['sipStart'] =
      ((JSString user, JSString password, JSString domain, JSString server) =>
              _async(() async {
                await _ua.start(
                  SipAccount(
                    username: user.toDart,
                    password: password.toDart,
                    domain: domain.toDart,
                    serverUri: Uri.parse(server.toDart),
                  ),
                );
                await _until(
                  () =>
                      _ua.registrationState == RegistrationState.registered ||
                      _ua.registrationState == RegistrationState.failed,
                  'registration',
                );
                return _ua.registrationState.name;
              }))
          .toJS;

  g['sipCall'] = ((JSString target) => _async(() async {
    final call = await _ua.makeCall(target.toDart);
    return call?.id ?? '';
  })).toJS;

  g['sipIncoming'] = (() => _async(() async {
    SipCall? ringing;
    await _until(() {
      ringing = _calls.values
          .where((c) => !c.outgoing && c.state == CallState.incomingRinging)
          .firstOrNull;
      return ringing != null;
    }, 'an incoming call');
    return ringing!.id;
  })).toJS;

  g['sipAnswer'] = ((JSString id) => _async(() async {
    await _ua.answer(id.toDart);
    return _calls[id.toDart]?.state.name ?? '';
  })).toJS;

  g['sipHangup'] = ((JSString id) => _ua.hangup(id.toDart)).toJS;

  g['sipHold'] =
      ((JSString id, JSBoolean hold) =>
              (_ua.setHold(id.toDart, hold.toDart) ?? false).toJS)
          .toJS;

  g['sipDtmf'] = ((JSString id, JSString digit) => _async(() async {
    await _ua.sendDtmf(id.toDart, digit.toDart);
    return 'ok';
  })).toJS;

  g['sipCallState'] = ((JSString id) {
    final c = _calls[id.toDart];
    return jsonEncode({'state': c?.state.name, 'held': c?.held}).toJS;
  }).toJS;

  g['sipStats'] = ((JSString id) => _async(() async {
    return jsonEncode(await _ua.webRtcStats(id.toDart));
  })).toJS;

  g['sipLog'] = (() => _log.join('\n').toJS).toJS;

  g['sipStop'] = (() => _async(() async {
    await _ua.stop();
    return 'stopped';
  })).toJS;

  g['sipReady'] = true.toJS;
}
