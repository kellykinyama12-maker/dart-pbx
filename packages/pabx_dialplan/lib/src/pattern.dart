/// Asterisk-style dial patterns.
///
/// A pattern starting with `_` is matched character by character:
///
/// | Token | Matches |
/// |---|---|
/// | `X` | any digit 0-9 |
/// | `Z` | 1-9 |
/// | `N` | 2-9 |
/// | `[15-7]` | one of the listed digits or ranges |
/// | `.` | one or more of anything |
/// | `!` | zero or more of anything |
/// | `0-9 * # +` | itself |
///
/// Anything else is a literal string that must match exactly. Letters
/// are case-insensitive (`_9nxx` equals `_9NXX`).
final class DialPattern {
  factory DialPattern(String source) {
    if (source.startsWith('_')) {
      return DialPattern._(source, _compile(source.substring(1), source));
    }
    if (!_literalRe.hasMatch(source)) {
      throw FormatException('invalid dial pattern', source);
    }
    return DialPattern._(source, null);
  }

  DialPattern._(this.source, this._regex);

  final String source;
  final RegExp? _regex;

  static final _literalRe = RegExp(r'^[0-9*#+]+$');
  static const _any = r'[0-9*#+]';

  bool matches(String dialled) =>
      _regex?.hasMatch(dialled) ?? dialled == source;

  static RegExp _compile(String body, String source) {
    if (body.isEmpty) throw FormatException('empty dial pattern', source);
    final out = StringBuffer('^');
    var i = 0;
    while (i < body.length) {
      final c = body[i];
      switch (c.toUpperCase()) {
        case 'X':
          out.write('[0-9]');
        case 'Z':
          out.write('[1-9]');
        case 'N':
          out.write('[2-9]');
        case '.':
          out.write('$_any+');
        case '!':
          out.write('$_any*');
        case '[':
          final end = body.indexOf(']', i);
          if (end < 0) throw FormatException('unclosed [ in pattern', source);
          final cls = body.substring(i + 1, end);
          if (!RegExp(r'^([0-9](-[0-9])?)+$').hasMatch(cls)) {
            throw FormatException('invalid character class [$cls]', source);
          }
          out.write('[$cls]');
          i = end;
        case '0' || '1' || '2' || '3' || '4' || '5' || '6' || '7' || '8' || '9':
          out.write(c);
        case '*' || '#' || '+':
          out.write('\\$c');
        default:
          throw FormatException('unexpected "$c" in dial pattern', source);
      }
      i++;
    }
    out.write(r'$');
    return RegExp(out.toString());
  }

  @override
  String toString() => source;
}
