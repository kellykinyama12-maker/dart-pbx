import 'json.dart';
import 'values.dart';

/// Maps a dialled-in number (DID) arriving on a trunk to an extension (or
/// ring group) [target], or to another [trunk]: e.g. a carrier's DID to
/// the Teams user who has it, through the Teams trunk.
final class InboundRoute {
  InboundRoute({
    required this.number,
    this.target,
    this.trunk,
    this.description,
  }) {
    if ((target == null) == (trunk == null)) {
      throw ArgumentError('an inbound route needs a target or a trunk');
    }
  }

  factory InboundRoute.fromJson(Map<String, Object?> json) {
    final target = readOptionalString(json, 'target');
    final trunk = readOptionalString(json, 'trunk');
    if ((target == null) == (trunk == null)) {
      throw const FormatException(
          'inbound route: give either "target" or "trunk"');
    }
    return InboundRoute(
      number: E164Number(readString(json, 'number')),
      target: target == null ? null : ExtensionNumber(target),
      trunk: trunk == null ? null : TrunkId(trunk),
      description: readOptionalString(json, 'description'),
    );
  }

  final E164Number number;

  /// The extension or ring group that rings.
  final ExtensionNumber? target;

  /// The trunk the call goes on to, with the DID as the number dialled.
  final TrunkId? trunk;
  final String? description;

  Map<String, Object?> toJson() => {
        'number': number.value,
        if (target != null) 'target': target!.value,
        if (trunk != null) 'trunk': trunk!.value,
        if (description != null) 'description': description,
      };

  @override
  String toString() =>
      'InboundRoute(${number.value} → ${target?.value ?? 'trunk ${trunk!.value}'})';
}
