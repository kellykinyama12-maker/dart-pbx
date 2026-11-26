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

/// How a [RingGroup] rings its members.
enum RingStrategy {
  /// Every member at once; the first to answer wins.
  ringAll,

  /// Members one after another, in list order, each for
  /// [RingGroup.memberRingTime].
  sequential,

  /// Like [sequential], but each call starts with the member after the
  /// one the previous call started with.
  roundRobin,
}

/// A number that rings several extensions.
final class RingGroup {
  RingGroup({
    required this.number,
    required List<ExtensionNumber> members,
    this.strategy = RingStrategy.ringAll,
    this.ringTime = const Duration(seconds: 30),
    this.memberRingTime = const Duration(seconds: 15),
    this.overflow,
    this.name,
  }) : members = List.unmodifiable(members) {
    if (this.members.isEmpty) {
      throw ArgumentError.value(members, 'members', 'must not be empty');
    }
    if (ringTime <= Duration.zero || memberRingTime <= Duration.zero) {
      throw ArgumentError('ring times must be > 0');
    }
    if (overflow != null && !Dialplan._dialRe.hasMatch(overflow!)) {
      throw FormatException('invalid overflow number', overflow);
    }
  }

  factory RingGroup.fromJson(Map<String, Object?> json) {
    final number = json['number'];
    final members = json['members'];
    if (number is! String ||
        members is! List<Object?> ||
        members.any((m) => m is! String)) {
      throw const FormatException(
        'ring group needs "number" and "members" (strings)',
      );
    }
    final strategy = json['strategy'] ?? 'ringAll';
    int seconds(String key, int fallback) {
      final v = json[key] ?? fallback;
      if (v is! int) throw FormatException('"$key": expected integer');
      return v;
    }

    final overflow = json['overflow'];
    final name = json['name'];
    if ((overflow != null && overflow is! String) ||
        (name != null && name is! String)) {
      throw const FormatException('"overflow" and "name" must be strings');
    }
    return RingGroup(
      number: ExtensionNumber(number),
      members: [for (final m in members.cast<String>()) ExtensionNumber(m)],
      strategy: RingStrategy.values.firstWhere(
        (s) => s.name == strategy,
        orElse: () => throw FormatException('unknown strategy', strategy),
      ),
      ringTime: Duration(seconds: seconds('ringSeconds', 30)),
      memberRingTime: Duration(seconds: seconds('memberRingSeconds', 15)),
      overflow: overflow as String?,
      name: name as String?,
    );
  }

  /// The number callers dial (and inbound routes may target).
  final ExtensionNumber number;
  final List<ExtensionNumber> members;
  final RingStrategy strategy;

  /// How long [RingStrategy.ringAll] rings before overflowing.
  final Duration ringTime;

  /// How long each member rings for the hunting strategies.
  final Duration memberRingTime;

  /// Dialled (as the caller) when nobody answers, everyone is busy or no
  /// member can ring; else the caller gets the members' result.
  final String? overflow;
  final String? name;

  Map<String, Object?> toJson() => {
        'number': number.value,
        'members': [for (final m in members) m.value],
        'strategy': strategy.name,
        'ringSeconds': ringTime.inSeconds,
        'memberRingSeconds': memberRingTime.inSeconds,
        if (overflow != null) 'overflow': overflow,
        if (name != null) 'name': name,
      };
}

final class DialplanConfig {
  DialplanConfig({
    Set<String> emergencyNumbers = const {},
    this.emergencyTrunk,
    List<OutboundRule> outboundRules = const [],
    List<RingGroup> ringGroups = const [],
  })  : emergencyNumbers = Set.unmodifiable(emergencyNumbers),
        outboundRules = List.unmodifiable(outboundRules),
        ringGroups = {for (final g in ringGroups) g.number: g} {
    if (this.ringGroups.length != ringGroups.length) {
      throw ArgumentError('two ring groups with the same number');
    }
  }

  factory DialplanConfig.fromJson(Map<String, Object?> json) {
    final numbers = json['emergencyNumbers'] ?? const <Object?>[];
    final rules = json['outboundRules'] ?? const <Object?>[];
    final trunk = json['emergencyTrunk'];
    final groups = json['ringGroups'] ?? const <Object?>[];
    if (groups is! List<Object?> ||
        groups.any((g) => g is! Map<String, Object?>)) {
      throw const FormatException('"ringGroups" must be objects');
    }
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
      ringGroups: [
        for (final g in groups.cast<Map<String, Object?>>())
          RingGroup.fromJson(g),
      ],
    );
  }

  /// Numbers that always go to [emergencyTrunk], before any other rule.
  final Set<String> emergencyNumbers;
  final TrunkId? emergencyTrunk;

  /// Tried in order; the first match with a usable trunk wins.
  final List<OutboundRule> outboundRules;

  /// Ring groups by number. A group number takes precedence over an
  /// extension with the same number.
  final Map<ExtensionNumber, RingGroup> ringGroups;

  Map<String, Object?> toJson() => {
        'emergencyNumbers': emergencyNumbers.toList(),
        if (emergencyTrunk != null) 'emergencyTrunk': emergencyTrunk!.value,
        'outboundRules': [for (final r in outboundRules) r.toJson()],
        if (ringGroups.isNotEmpty)
          'ringGroups': [for (final g in ringGroups.values) g.toJson()],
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

final class ToRingGroup extends RouteDecision {
  const ToRingGroup(this.group);
  final RingGroup group;

  @override
  String toString() => 'ToRingGroup(${group.number})';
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
///   3. a ring group number rings the group; an existing extension
///      number rings that extension (480 if it is disabled);
///   4. the first outbound rule whose pattern matches and whose trunk
///      exists and is enabled (503 if rules matched but no trunk was
///      usable);
///   5. otherwise 404.
///
/// Calls from trunks are looked up as DIDs, first exactly and then with
/// a `+` prefix (carriers often omit it). The target ring group or
/// extension rings, or 480 if the extension is disabled, or 404 if the
/// DID is unknown.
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
      final group = config.ringGroups[number];
      if (group != null) return ToRingGroup(group);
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
      final group = config.ringGroups[route.target];
      if (group != null) return ToRingGroup(group);
      final target = await directory.extension(route.target);
      if (target == null) return const Reject(404, 'Not Found');
      return target.enabled
          ? ToExtension(target)
          : const Reject(480, 'Temporarily Unavailable');
    }
    return const Reject(404, 'Not Found');
  }
}
