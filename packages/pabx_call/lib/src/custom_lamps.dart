import 'dart:async';

/// The state of a custom lamp, named as ARI device states.
enum LampState {
  notInUse('NOT_INUSE'),
  inUse('INUSE'),
  busy('BUSY'),
  ringing('RINGING'),
  onHold('ONHOLD'),
  unavailable('UNAVAILABLE');

  const LampState(this.wire);
  final String wire;

  static LampState? fromWire(String s) {
    for (final v in values) {
      if (v.wire == s) return v;
    }
    return null;
  }
}

/// Lamps that apps set (ARI `PUT /deviceStates/custom:<name>`) and
/// phones watch on busy lamp keys subscribed to `sip:<name>@<domain>`:
/// "night mode", "queue full", an agent's status.
///
/// Names start with a letter (so never an extension number or park
/// slot): letters, digits, `.`, `_` and `-`, at most 40.
final class CustomLamps {
  CustomLamps([Map<String, LampState> initial = const {}]) {
    initial.forEach(set);
  }

  static final _name = RegExp(r'^[A-Za-z][A-Za-z0-9_.-]{0,39}$');

  /// Whether [name] can name a lamp.
  static bool isValidName(String name) => _name.hasMatch(name);

  final Map<String, LampState> _lamps = {};
  final _changes = StreamController<String>.broadcast(sync: true);

  /// The lamps that are set, by name.
  Map<String, LampState> get all => Map.unmodifiable(_lamps);

  LampState? operator [](String name) => _lamps[name];

  /// Names of lamps as they change (set or removed).
  Stream<String> get changes => _changes.stream;

  /// Sets lamp [name]. Throws [ArgumentError] for a bad name.
  void set(String name, LampState state) {
    if (!isValidName(name)) {
      throw ArgumentError.value(name, 'name', 'not a lamp name');
    }
    if (_lamps[name] == state) return;
    _lamps[name] = state;
    _changes.add(name);
  }

  /// Removes lamp [name]; `false` when it wasn't set.
  bool remove(String name) {
    if (_lamps.remove(name) == null) return false;
    _changes.add(name);
    return true;
  }

  Future<void> close() => _changes.close();
}
