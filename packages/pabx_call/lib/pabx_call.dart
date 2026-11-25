/// Call control for dart_pabx.
///
/// So far: registration policy for extensions (digest credentials,
/// admission, registration events), the lane router that lets the
/// registrar and the B2BUA share one SIP socket, and the CallRouter that
/// decides what the B2BUA does with each INVITE.
library;

export 'src/activity.dart';
export 'src/call_router.dart';
export 'src/lanes.dart';
export 'src/registration.dart';
