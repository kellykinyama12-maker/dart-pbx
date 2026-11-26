/// Call control for dart_pabx.
///
/// Registration policy for extensions (digest credentials, admission,
/// registration events), the lane router that lets the registrar, the
/// presence server and the B2BUA share one SIP socket, the [CallRouter]
/// that decides what the B2BUA does with each INVITE and REFER
/// (forwarding, ring groups, transfer, pickup, park, caller ID), and
/// [ExtensionActivity], which tracks who is in which call.
library;

export 'src/activity.dart';
export 'src/call_router.dart';
export 'src/lanes.dart';
export 'src/registration.dart';
