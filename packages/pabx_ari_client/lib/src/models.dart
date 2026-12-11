/// Typed views of ARI resources (docs/api/openapi.yaml). Each keeps the
/// raw [json] for fields not wrapped here.
library;

/// An extension or a trunk (`GET /endpoints`).
final class AriEndpoint {
  AriEndpoint(this.json);

  final Map<String, Object?> json;

  /// `extension` or `trunk`.
  String get technology => json['technology']! as String;

  /// The extension number or trunk ID.
  String get resource => json['resource']! as String;

  /// Extensions: `online`, `offline`, `disabled`; trunks also `unknown`.
  String get state => json['state']! as String;

  bool get isExtension => technology == 'extension';
  String? get displayName => json['display_name'] as String?;

  /// An extension's registered devices.
  List<Map<String, Object?>> get devices =>
      ((json['devices'] as List<Object?>?) ?? const [])
          .cast<Map<String, Object?>>();

  /// A trunk's hosts and their states.
  List<Map<String, Object?>> get hosts =>
      ((json['hosts'] as List<Object?>?) ?? const [])
          .cast<Map<String, Object?>>();

  List<String> get channelIds =>
      (json['channel_ids']! as List<Object?>).cast<String>();

  /// An extension's do-not-disturb and call waiting.
  bool get dnd => json['dnd'] as bool? ?? false;
  bool get callWaiting => json['call_waiting'] as bool? ?? true;

  /// An extension's forwarding: `always`, `busy`, `no_answer`,
  /// `no_answer_after_seconds`, `unreachable` (only those set).
  Map<String, Object?> get forward =>
      (json['forward'] as Map<String, Object?>?) ?? const {};

  @override
  String toString() => '$technology/$resource ($state)';
}

/// One side of a call in progress (`GET /channels`).
final class AriChannel {
  AriChannel(this.json);

  final Map<String, Object?> json;

  String get id => json['id']! as String;
  String get name => json['name']! as String;

  /// `Ring` until answered, then `Up`.
  String get state => json['state']! as String;

  /// The call's A-leg SIP Call-ID, as in events.
  String get callId => json['call_id']! as String;

  /// `caller` or `callee`.
  String get role => json['role']! as String;

  /// `extension/<number>` or `trunk/<id>`; null for outside parties.
  String? get endpoint => json['endpoint'] as String?;
  String get callerNumber =>
      (json['caller']! as Map<String, Object?>)['number']! as String;
  String get connectedNumber =>
      (json['connected']! as Map<String, Object?>)['number']! as String;
  String get dialled =>
      (json['dialplan']! as Map<String, Object?>)['exten']! as String;
  DateTime get created => DateTime.parse(json['creationtime']! as String);
  String? get bridgeId => json['bridge_id'] as String?;

  @override
  String toString() => '$id $role $state $callerNumber -> $connectedNumber';
}

/// Channels joined together (`GET /bridges`).
final class AriBridge {
  AriBridge(this.json);

  final Map<String, Object?> json;

  String get id => json['id']! as String;

  /// `mixing` (an answered call) or `holding` (a parked call).
  String get bridgeType => json['bridge_type']! as String;

  /// `call` or `park`.
  String get bridgeClass => json['bridge_class']! as String;

  /// The park slot, for parked calls.
  String? get name => json['name'] as String?;
  String get callId => json['call_id']! as String;
  List<String> get channelIds =>
      (json['channels']! as List<Object?>).cast<String>();
  DateTime get created => DateTime.parse(json['creationtime']! as String);
}

/// A busy-lamp state (`GET /deviceStates`).
final class AriDeviceState {
  AriDeviceState(this.json);

  final Map<String, Object?> json;

  /// `extension:<number>` or `park:<slot>`.
  String get name => json['name']! as String;

  /// `NOT_INUSE`, `INUSE`, `RINGING`, `RINGINUSE` or `UNAVAILABLE`.
  String get state => json['state']! as String;

  @override
  String toString() => '$name $state';
}
