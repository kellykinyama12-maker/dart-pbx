import 'package:pabx_media_engine/pabx_media_engine.dart';
import 'package:test/test.dart';

void main() {
  group('autoMediaWorkers', () {
    test('one core per worker but one, 1 to 8', () {
      expect([1, 2, 4, 8, 9, 32].map(autoMediaWorkers), [1, 1, 3, 7, 8, 8]);
    });
  });

  group('splitPortRange', () {
    test('whole even/odd pairs per worker, remainder to the last', () {
      expect(splitPortRange(10000, 20000, 1), [(10000, 19999)]);
      expect(
        splitPortRange(10000, 20000, 3),
        [(10000, 13331), (13332, 16663), (16664, 19999)],
      );
      expect(splitPortRange(10001, 10012, 2), [(10002, 10005), (10006, 10011)]);
    });

    test('slices never overlap and cover only the range', () {
      final s = splitPortRange(20000, 20100, 7);
      for (var i = 0; i < s.length; i++) {
        final (lo, hi) = s[i];
        expect(lo.isEven, isTrue);
        expect(hi.isOdd, isTrue);
        expect(lo, greaterThanOrEqualTo(20000));
        expect(hi, lessThanOrEqualTo(20100));
        if (i > 0) expect(lo, s[i - 1].$2 + 1);
      }
    });

    test('refuses slices of fewer than two pairs', () {
      expect(() => splitPortRange(10000, 10010, 3), throwsArgumentError);
      expect(() => splitPortRange(10000, 20000, 0), throwsArgumentError);
    });
  });
}
