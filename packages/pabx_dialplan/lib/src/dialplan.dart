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

/// Sends matching numbers to an extension that is another PBX or IVR
/// ([Extension.trunk]), with the number (rewritten like an
/// [OutboundRule]) in the Request-URI. [from] limits the rule to calls
/// from those trunks; without it the rule applies to calls from
/// extensions and trunks alike.
///
/// `PbxRoute(pattern: DialPattern('_XXXX'), target: ExtensionNumber('200'),
/// from: {TrunkId('teams')})` sends 4-digit numbers dialled in Teams to
/// the IVR registered as extension 200.
final class PbxRoute {
  PbxRoute({
    required this.pattern,
    required this.target,
    Set<TrunkId> from = const {},
    this.strip = 0,
    this.prepend = '',
    this.name,
  }) : from = Set.unmodifiable(from) {
    if (strip < 0) throw ArgumentError.value(strip, 'strip', 'must be >= 0');
    if (!RegExp(r'^[0-9*#+]*$').hasMatch(prepend)) {
      throw FormatException('invalid prepend', prepend);
    }
  }

  factory PbxRoute.fromJson(Map<String, Object?> json) {
    final pattern = json['pattern'];
    final target = json['target'];
    if (pattern is! String || target is! String) {
      throw const FormatException('pbx route needs "pattern" and "target"');
    }
    final from = switch (json['from']) {
      null => const <String>[],
      final String s => [s],
      final List<Object?> l when l.every((e) => e is String) =>
        l.cast<String>(),
      _ => throw const FormatException('"from": trunk id or list of ids'),
    };
    final strip = json['strip'] ?? 0;
    final prepend = json['prepend'] ?? '';
    final name = json['name'];
    if (strip is! int ||
        prepend is! String ||
        (name != null && name is! String)) {
      throw const FormatException('pbx route: wrong type');
    }
    return PbxRoute(
      pattern: DialPattern(pattern),
      target: ExtensionNumber(target),
      from: {for (final f in from) TrunkId(f)},
      strip: strip,
      prepend: prepend,
      name: name as String?,
    );
  }

  final DialPattern pattern;
  final ExtensionNumber target;
  final Set<TrunkId> from;
  final int strip;
  final String prepend;
  final String? name;

  bool appliesTo(CallOrigin origin) =>
      from.isEmpty || (origin is FromTrunk && from.contains(origin.trunk.id));

  String rewrite(String dialled) =>
      prepend + dialled.substring(min(strip, dialled.length));

  Map<String, Object?> toJson() => {
        'pattern': pattern.source,
        'target': target.value,
        if (from.isNotEmpty) 'from': [for (final f in from) f.value],
        if (strip != 0) 'strip': strip,
        if (prepend.isNotEmpty) 'prepend': prepend,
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

/// Codes extensions dial for PBX features.
final class FeatureCodes {
  FeatureCodes({
    this.withhold = '*67',
    this.pickup = '*8',
    this.directedPickup = '**',
    List<String> parkSlots = const [],
    this.parkTimeout = const Duration(seconds: 60),
    this.inCallTransfer = '',
    this.inCallPark = '',
    this.inCallDigitTimeout = const Duration(seconds: 3),
  }) : parkSlots = List.unmodifiable(parkSlots) {
    for (final code in [withhold, pickup, directedPickup, ...parkSlots]) {
      if (!RegExp(r'^[0-9*#]+$').hasMatch(code)) {
        throw FormatException('feature code must be digits, * or #', code);
      }
    }
    for (final code in [inCallTransfer, inCallPark]) {
      if (code.isNotEmpty && !RegExp(r'^[*#][0-9*#]*$').hasMatch(code)) {
        throw FormatException(
            'in-call feature code must start with * or #, then digits, * '
            'or #',
            code);
      }
    }
    if (inCallTransfer.isNotEmpty &&
        inCallPark.isNotEmpty &&
        (inCallTransfer.startsWith(inCallPark) ||
            inCallPark.startsWith(inCallTransfer))) {
      throw FormatException(
          'in-call feature codes must not be prefixes of each other',
          '$inCallTransfer $inCallPark');
    }
  }

  /// `parkSlots` is a list (`['701', '702']`) or a range (`'701-709'`).
  factory FeatureCodes.fromJson(Map<String, Object?> json) {
    String code(String key, String fallback) {
      final v = json[key] ?? fallback;
      if (v is! String) throw FormatException('features.$key: a string');
      return v;
    }

    final slots = switch (json['parkSlots']) {
      null => const <String>[],
      final String range => _range(range),
      final List<Object?> l when l.every((s) => s is String) =>
        l.cast<String>(),
      _ => throw const FormatException(
          'features.parkSlots: a list or a range like 701-709'),
    };
    final timeout = json['parkTimeoutSeconds'] ?? 60;
    if (timeout is! int || timeout < 5) {
      throw const FormatException('features.parkTimeoutSeconds: >= 5');
    }
    final digitTimeout = json['inCallDigitTimeoutSeconds'] ?? 3;
    if (digitTimeout is! int || digitTimeout < 1 || digitTimeout > 30) {
      throw const FormatException(
          'features.inCallDigitTimeoutSeconds: 1 to 30');
    }
    return FeatureCodes(
      withhold: code('withhold', '*67'),
      pickup: code('pickup', '*8'),
      directedPickup: code('directedPickup', '**'),
      parkSlots: slots,
      parkTimeout: Duration(seconds: timeout),
      inCallTransfer: code('inCallTransfer', ''),
      inCallPark: code('inCallPark', ''),
      inCallDigitTimeout: Duration(seconds: digitTimeout),
    );
  }

  static List<String> _range(String range) {
    final m = RegExp(r'^(\d+)-(\d+)$').firstMatch(range);
    final from = m == null ? null : int.parse(m[1]!);
    final to = m == null ? null : int.parse(m[2]!);
    if (from == null || to == null || to < from || to - from > 999) {
      throw FormatException('features.parkSlots: bad range', range);
    }
    return [for (var i = from; i <= to; i++) '$i'];
  }

  /// Prefix that withholds the caller's identity for one call.
  final String withhold;

  /// Picks up a call ringing in the caller's pickup group.
  final String pickup;

  /// Followed by an extension number: picks up a call ringing there.
  final String directedPickup;

  /// Numbers a call can be transferred to (parked) and dialled to
  /// retrieve it.
  final List<String> parkSlots;

  /// A parked call rings back whoever parked it after this long.
  final Duration parkTimeout;

  /// Pressed by an extension in an answered call, followed by a number
  /// and `#`: the extension leaves, the other party is sent to the number
  /// (a blind transfer). Empty: off.
  final String inCallTransfer;

  /// Pressed by an extension in an answered call: the other party is
  /// parked in a free [parkSlots] slot and the extension leaves. Empty:
  /// off.
  final String inCallPark;

  /// The most time between the keys of an in-call feature code; a
  /// transfer number not ended with `#` is dialled after it.
  final Duration inCallDigitTimeout;

  /// [dialled] without the withhold prefix, and whether it had it.
  (String, bool) stripWithhold(String dialled) => withhold.isNotEmpty &&
          dialled.startsWith(withhold) &&
          dialled.length > withhold.length
      ? (dialled.substring(withhold.length), true)
      : (dialled, false);

  Map<String, Object?> toJson() => {
        'withhold': withhold,
        'pickup': pickup,
        'directedPickup': directedPickup,
        if (parkSlots.isNotEmpty) 'parkSlots': parkSlots,
        'parkTimeoutSeconds': parkTimeout.inSeconds,
        if (inCallTransfer.isNotEmpty) 'inCallTransfer': inCallTransfer,
        if (inCallPark.isNotEmpty) 'inCallPark': inCallPark,
        'inCallDigitTimeoutSeconds': inCallDigitTimeout.inSeconds,
      };
}

final class DialplanConfig {
  DialplanConfig({
    Set<String> emergencyNumbers = const {},
    this.emergencyTrunk,
    List<OutboundRule> outboundRules = const [],
    List<RingGroup> ringGroups = const [],
    FeatureCodes? features,
    List<PbxRoute> pbxRoutes = const [],
  })  : features = features ?? FeatureCodes(),
        pbxRoutes = List.unmodifiable(pbxRoutes),
        emergencyNumbers = Set.unmodifiable(emergencyNumbers),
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
    final features = json['features'] ?? const <String, Object?>{};
    final pbxRoutes = json['pbxRoutes'] ?? const <Object?>[];
    if (pbxRoutes is! List<Object?> ||
        pbxRoutes.any((r) => r is! Map<String, Object?>)) {
      throw const FormatException('"pbxRoutes" must be objects');
    }
    if (features is! Map<String, Object?>) {
      throw const FormatException('"features" must be a mapping');
    }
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
      features: FeatureCodes.fromJson(features),
      pbxRoutes: [
        for (final r in pbxRoutes.cast<Map<String, Object?>>())
          PbxRoute.fromJson(r),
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
  final FeatureCodes features;

  /// Numbers served by another PBX or IVR, tried in order after
  /// extensions and DIDs and before [outboundRules].
  final List<PbxRoute> pbxRoutes;

  Map<String, Object?> toJson() => {
        'emergencyNumbers': emergencyNumbers.toList(),
        if (emergencyTrunk != null) 'emergencyTrunk': emergencyTrunk!.value,
        'outboundRules': [for (final r in outboundRules) r.toJson()],
        if (ringGroups.isNotEmpty)
          'ringGroups': [for (final g in ringGroups.values) g.toJson()],
        'features': features.toJson(),
        if (pbxRoutes.isNotEmpty)
          'pbxRoutes': [for (final r in pbxRoutes) r.toJson()],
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
  const ToExtension(this.extension, {this.dialString});
  final Extension extension;

  /// The number to put in the Request-URI and `To` for an
  /// [Extension.trunk] (another PBX that routes on it); `null` uses the
  /// extension's own.
  final String? dialString;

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

/// Pick up a ringing call: one ringing at [target], or (when `null`) one
/// ringing in the caller's pickup group.
final class ToPickup extends RouteDecision {
  const ToPickup([this.target]);
  final ExtensionNumber? target;

  @override
  String toString() => 'ToPickup(${target ?? 'group'})';
}

/// A park slot: park a transferred call there, or retrieve the call
/// parked there.
final class ToParkSlot extends RouteDecision {
  const ToParkSlot(this.slot);
  final String slot;

  @override
  String toString() => 'ToParkSlot($slot)';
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
///   3. feature codes ([FeatureCodes]): pickup, directed pickup, park
///      slots;
///   4. a ring group number rings the group; an existing extension
///      number rings that extension (480 if it is disabled);
///   5. the first [PbxRoute] for any origin whose pattern matches;
///   6. the first outbound rule whose pattern matches and whose trunk
///      exists and is enabled (503 if rules matched but no trunk was
///      usable);
///   7. otherwise 404.
///
/// Calls from trunks are looked up as DIDs, first exactly and then with
/// a `+` prefix (carriers often omit it). The target ring group or
/// extension rings, or 480 if the extension is disabled; a DID routed
/// to a trunk goes out on it (not back to the trunk it came from: 482).
/// Unknown DIDs go to the first [PbxRoute] for that trunk whose pattern
/// matches, then, for a trunk with [Trunk.dialOut] (Teams), to the
/// outbound rules (never to the trunk the call came from), else 404.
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
      FromTrunk() => _fromTrunk(origin, dialled),
    };
  }

  Future<RouteDecision> _fromExtension(Extension caller, String dialled) async {
    // Emergency calls are never refused for permission reasons.
    if (config.emergencyNumbers.contains(dialled)) {
      return _emergency(dialled);
    }
    if (!caller.enabled) return const Reject(403, 'Forbidden');
    final features = config.features;
    if (dialled == features.pickup) return const ToPickup();
    if (features.parkSlots.contains(dialled)) return ToParkSlot(dialled);
    if (dialled.startsWith(features.directedPickup)) {
      final target = ExtensionNumber.tryParse(
        dialled.substring(features.directedPickup.length),
      );
      if (target != null) return ToPickup(target);
    }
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
    return await _pbxRoute(origin: FromExtension(caller), dialled) ??
        await _outbound(dialled);
  }

  Future<RouteDecision?> _pbxRoute(
    String dialled, {
    required CallOrigin origin,
  }) async {
    for (final route in config.pbxRoutes) {
      if (!route.appliesTo(origin) || !route.pattern.matches(dialled)) {
        continue;
      }
      // A PBX's own numbers never route back to it.
      if (origin is FromExtension && origin.extension.number == route.target) {
        continue;
      }
      final target = await directory.extension(route.target);
      if (target == null) return const Reject(404, 'Not Found');
      return target.enabled
          ? ToExtension(target, dialString: route.rewrite(dialled))
          : const Reject(480, 'Temporarily Unavailable');
    }
    return null;
  }

  Future<RouteDecision> _emergency(String dialled) async {
    final id = config.emergencyTrunk;
    final trunk = id == null ? null : await directory.trunk(id);
    if (trunk == null) return const Reject(503, 'Service Unavailable');
    return ToTrunk(trunk, dialled, callerId: trunk.callerId, emergency: true);
  }

  /// The first usable outbound rule for [dialled]; [notVia]'s rules are
  /// skipped (a call never goes back out on the trunk it came in on).
  Future<RouteDecision> _outbound(String dialled, {TrunkId? notVia}) async {
    var matched = false;
    for (final rule in config.outboundRules) {
      if (rule.trunk == notVia || !rule.pattern.matches(dialled)) continue;
      matched = true;
      final trunk = await directory.trunk(rule.trunk);
      if (trunk == null || !trunk.enabled) continue;
      return ToTrunk(trunk, rule.rewrite(dialled), callerId: trunk.callerId);
    }
    return matched
        ? const Reject(503, 'Service Unavailable')
        : const Reject(404, 'Not Found');
  }

  Future<RouteDecision> _fromTrunk(FromTrunk origin, String dialled) async {
    final candidates = <E164Number>{
      if (E164Number.tryParse(dialled) case final n?) n,
      if (E164Number.tryParse('+$dialled') case final n?) n,
    };
    for (final number in candidates) {
      final route = await directory.inboundRoute(number);
      if (route == null) continue;
      if (route.trunk case final id?) {
        if (id == origin.trunk.id) return const Reject(482, 'Loop Detected');
        final trunk = await directory.trunk(id);
        if (trunk == null || !trunk.enabled) {
          return const Reject(503, 'Service Unavailable');
        }
        return ToTrunk(trunk, number.value);
      }
      final group = config.ringGroups[route.target];
      if (group != null) return ToRingGroup(group);
      final target = await directory.extension(route.target!);
      if (target == null) return const Reject(404, 'Not Found');
      return target.enabled
          ? ToExtension(target, dialString: dialled)
          : const Reject(480, 'Temporarily Unavailable');
    }
    return await _pbxRoute(dialled, origin: origin) ??
        (origin.trunk.dialOut
            ? await _outbound(dialled, notVia: origin.trunk.id)
            : const Reject(404, 'Not Found'));
  }
}
