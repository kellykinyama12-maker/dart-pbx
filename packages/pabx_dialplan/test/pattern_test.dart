import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:test/test.dart';

void main() {
  group('DialPattern', () {
    final cases = <String, (List<String>, List<String>)>{
      '100': (['100'], ['1000', '10', '101']),
      '_1XX': (['100', '199'], ['99', '1000', '200']),
      '_NXX': (['200', '999'], ['100', '099']),
      '_ZX': (['10', '99'], ['01', '1']),
      '_9[15-7]X': (['910', '950', '979'], ['920', '980', '9X0']),
      '_0Z.': (['012', '0211123456'], ['0', '01', '00211']),
      '_00!': (['00', '00260'], ['0', '01']),
      '_*7X': (['*70', '*79'], ['*7', '#70']),
      '_+.': (['+260211123456'], ['260211']),
      '_9nxx': (['9200'], ['9100']),
    };
    cases.forEach((source, examples) {
      final (yes, no) = examples;
      test('$source matches $yes and not $no', () {
        final p = DialPattern(source);
        for (final s in yes) {
          expect(p.matches(s), isTrue, reason: '$source should match $s');
        }
        for (final s in no) {
          expect(p.matches(s), isFalse, reason: '$source should not match $s');
        }
      });
    });

    test('rejects malformed patterns', () {
      for (final bad in ['', '_', '_9[1-', '_9[a]', '_9Q', 'abc', '1 0']) {
        expect(() => DialPattern(bad), throwsFormatException, reason: bad);
      }
    });
  });

  test('OutboundRule.rewrite strips then prepends', () {
    final rule = OutboundRule(
      pattern: DialPattern('_0Z.'),
      trunk: TrunkId('carrier'),
      strip: 1,
      prepend: '+260',
    );
    expect(rule.rewrite('0211123456'), '+260211123456');
    expect(
      OutboundRule(pattern: DialPattern('9'), trunk: TrunkId('t'), strip: 5)
          .rewrite('9'),
      '',
    );
  });

  test('DialplanConfig round-trips through JSON', () {
    final config = DialplanConfig(
      emergencyNumbers: {'112', '999'},
      emergencyTrunk: TrunkId('carrier'),
      outboundRules: [
        OutboundRule(
          pattern: DialPattern('_0Z.'),
          trunk: TrunkId('carrier'),
          strip: 1,
          prepend: '+260',
          name: 'national',
        ),
      ],
    );
    expect(DialplanConfig.fromJson(config.toJson()).toJson(), config.toJson());
  });
}
