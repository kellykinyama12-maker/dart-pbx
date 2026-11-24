import 'json.dart';
import 'values.dart';

/// Maps a dialled-in number (DID) arriving on a trunk to an extension.
final class InboundRoute {
  const InboundRoute({
    required this.number,
    required this.target,
    this.description,
  });

  factory InboundRoute.fromJson(Map<String, Object?> json) => InboundRoute(
        number: E164Number(readString(json, 'number')),
        target: ExtensionNumber(readString(json, 'target')),
        description: readOptionalString(json, 'description'),
      );

  final E164Number number;
  final ExtensionNumber target;
  final String? description;

  Map<String, Object?> toJson() => {
        'number': number.value,
        'target': target.value,
        if (description != null) 'description': description,
      };

  @override
  String toString() => 'InboundRoute(${number.value} → ${target.value})';
}
