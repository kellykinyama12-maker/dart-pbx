import 'dart:math';

import 'package:pabx_core/pabx_core.dart';

import 'pattern.dart';

/// Sends matching numbers out through a trunk, rewriting them first:
/// drop [strip] leading characters, then add [prepend].
///
/// `OutboundRule(pattern: DialPattern('_0Z.'), strip: 1, prepend: '+260',
/// trunk: ...)` turns `0211123456` into `+260211123456`.
final class OutboundRule {
  OutboundRule({
    required this.pattern,
    required this.trunk,
    this.strip = 0,
    this.prepend = '',
    this.name,
  }) {
    if (strip < 0) throw ArgumentError.value(strip, 'strip', 'must be >= 0');
    if (!RegExp(r'^[0-9*#+]*$').hasMatch(prepend)) {
      throw FormatException('invalid prepend', prepend);
    }
  }

  factory OutboundRule.fromJson(Map<String, Object?> json) {
    T read<T>(String key, T fallback) {
      final v = json[key];
      if (v == null) return fallback;
      if (v is! T) throw FormatException('"$key": wrong type');
      return v as T;
    }

    final pattern = json['pattern'];
    final trunk = json['trunk'];
    if (pattern is! String || trunk is! String) {
      throw const FormatException('outbound rule needs "pattern" and "trunk"');
    }
    return OutboundRule(
      pattern: DialPattern(pattern),
      trunk: TrunkId(trunk),
      strip: read<int>('strip', 0),
      prepend: read<String>('prepend', ''),
      name: read<String?>('name', null),
    );
  }

  final DialPattern pattern;
  final TrunkId trunk;
  final int strip;
  final String prepend;
  final String? name;

  String rewrite(String dialled) =>
      prepend + dialled.substring(min(strip, dialled.length));

  Map<String, Object?> toJson() => {
        'pattern': pattern.source,
        'trunk': trunk.value,
        'strip': strip,
        'prepend': prepend,
        if (name != null) 'name': name,
      };
}

final class DialplanConfig {
  DialplanConfig({
    Set<String> emergencyNumbers = const {},
    this.emergencyTrunk,
    List<OutboundRule> outboundRules = const [],
  })  : emergencyNumbers = Set.unmodifiable(emergencyNumbers),
        outboundRules = List.unmodifiable(outboundRules);

  factory DialplanConfig.fromJson(Map<String, Object?> json) {
    final numbers = json['emergencyNumbers'] ?? const <Object?>[];
    final rules = json['outboundRules'] ?? const <Object?>[];
    final trunk = json['emergencyTrunk'];
    if (numbers is! List<Object?> || numbers.any((n) => n is! String)) {
      throw const FormatException('"emergencyNumbers" must be strings');
    }
    if (rules is! List<Object?> ||
        rules.any((r) => r is! Map<String, Object?>)) {
      throw const FormatException('"outboundRules" must be objects');
    }
    if (trunk != null && trunk is! String) {
      throw const FormatException('"emergencyTrunk" must be a string');
    }
    return DialplanConfig(
      emergencyNumbers: numbers.cast<String>().toSet(),
      emergencyTrunk: trunk == null ? null : TrunkId(trunk as String),
      outboundRules: [
        for (final r in rules.cast<Map<String, Object?>>())
          OutboundRule.fromJson(r),
      ],
    );
  }

  /// Numbers that always go to [emergencyTrunk], before any other rule.
  final Set<String> emergencyNumbers;
  final TrunkId? emergencyTrunk;

  /// Tried in order; the first match with a usable trunk wins.
  final List<OutboundRule> outboundRules;

  Map<String, Object?> toJson() => {
        'emergencyNumbers': emergencyNumbers.toList(),
        if (emergencyTrunk != null) 'emergencyTrunk': emergencyTrunk!.value,
        'outboundRules': [for (final r in outboundRules) r.toJson()],
      };
}

/// Who placed the call.
sealed class CallOrigin {
  const CallOrigin();
}

final class FromExtension extends CallOrigin {
  const FromExtension(this.extension);
  final Extension extension;
}

final class FromTrunk extends CallOrigin {
  const FromTrunk(this.trunk);
  final Trunk trunk;
}

/// What to do with a call.
sealed class RouteDecision {
  const RouteDecision();
}

final class ToExtension extends RouteDecision {
  const ToExtension(this.extension);
  final Extension extension;

  @override
  String toString() => 'ToExtension(${extension.number})';
}

final class ToTrunk extends RouteDecision {
  const ToTrunk(
    this.trunk,
    this.dialString, {
    this.callerId,
    this.emergency = false,
  });

  final Trunk trunk;

  /// Number to put in the outbound Request-URI and `To`.
  final String dialString;
  final E164Number? callerId;
  final bool emergency;

  @override
  String toString() =>
      'ToTrunk(${trunk.id}, $dialString${emergency ? ', emergency' : ''})';
}

final class Reject extends RouteDecision {
  const Reject(this.status, this.reason);
  final int status;
  final String reason;

  @override
  String toString() => 'Reject($status $reason)';
}

/// Lookups the dial plan needs. `pabx_call` adapts a `PabxStore` to it.
abstract interface class DialplanDirectory {
  Future<Extension?> extension(ExtensionNumber number);
  Future<Trunk?> trunk(TrunkId id);
  Future<InboundRoute?> inboundRoute(E164Number number);
}

/// Decides where a call goes. Deterministic: the same directory contents
/// and input always give the same [RouteDecision].
///
/// Calls from extensions are checked in this order:
///   1. emergency numbers go to the emergency trunk, even from a
///      disabled extension and even if that trunk is disabled for normal
///      traffic (503 if none is configured);
///   2. a disabled caller is rejected (403);
///   3. an existing extension number rings that extension (480 if it is
///      disabled);
///   4. the first outbound rule whose pattern matches and whose trunk
///      exists and is enabled (503 if rules matched but no trunk was
///      usable);
///   5. otherwise 404.
///
/// Calls from trunks are looked up as DIDs, first exactly and then with
/// a `+` prefix (carriers often omit it). The target extension rings,
/// or 480 if it is disabled, or 404 if the DID is unknown.
final class Dialplan {
  Dialplan(this.config, this.directory);

  final DialplanConfig config;
  final DialplanDirectory directory;

  static final _dialRe = RegExp(r'^[0-9*#+]+$');

  Future<RouteDecision> route(CallOrigin origin, String dialled) async {
    if (!_dialRe.hasMatch(dialled)) {
      return const Reject(484, 'Address Incomplete');
    }
    return switch (origin) {
      FromExtension(:final extension) => _fromExtension(extension, dialled),
      FromTrunk() => _fromTrunk(dialled),
    };
  }

  Future<RouteDecision> _fromExtension(Extension caller, String dialled) async {
    // Emergency calls are never refused for permission reasons.
    if (config.emergencyNumbers.contains(dialled)) {
      return _emergency(dialled);
    }
    if (!caller.enabled) return const Reject(403, 'Forbidden');
    final number = ExtensionNumber.tryParse(dialled);
    if (number != null) {
      final target = await directory.extension(number);
      if (target != null) {
        return target.enabled
            ? ToExtension(target)
            : const Reject(480, 'Temporarily Unavailable');
      }
    }
    return _outbound(dialled);
  }

  Future<RouteDecision> _emergency(String dialled) async {
    final id = config.emergencyTrunk;
    final trunk = id == null ? null : await directory.trunk(id);
    if (trunk == null) return const Reject(503, 'Service Unavailable');
    return ToTrunk(trunk, dialled, callerId: trunk.callerId, emergency: true);
  }

  Future<RouteDecision> _outbound(String dialled) async {
    var matched = false;
    for (final rule in config.outboundRules) {
      if (!rule.pattern.matches(dialled)) continue;
      matched = true;
      final trunk = await directory.trunk(rule.trunk);
      if (trunk == null || !trunk.enabled) continue;
      return ToTrunk(trunk, rule.rewrite(dialled), callerId: trunk.callerId);
    }
    return matched
        ? const Reject(503, 'Service Unavailable')
        : const Reject(404, 'Not Found');
  }

  Future<RouteDecision> _fromTrunk(String dialled) async {
    final candidates = <E164Number>{
      if (E164Number.tryParse(dialled) case final n?) n,
      if (E164Number.tryParse('+$dialled') case final n?) n,
    };
    for (final number in candidates) {
      final route = await directory.inboundRoute(number);
      if (route == null) continue;
      final target = await directory.extension(route.target);
      if (target == null) return const Reject(404, 'Not Found');
      return target.enabled
          ? ToExtension(target)
          : const Reject(480, 'Temporarily Unavailable');
    }
    return const Reject(404, 'Not Found');
  }
}
