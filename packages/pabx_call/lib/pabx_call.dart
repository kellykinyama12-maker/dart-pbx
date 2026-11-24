/// Call control for dart_pabx.
///
/// So far: registration policy for extensions (digest credentials,
/// admission, registration events) and the lane router that lets the
/// registrar and the B2BUA share one SIP socket. The per-call controller
/// over sip_b2bua lands in P1.6.
library;

export 'src/lanes.dart';
export 'src/registration.dart';
