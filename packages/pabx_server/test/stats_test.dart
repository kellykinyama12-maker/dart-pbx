import 'package:pabx_metrics/pabx_metrics.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:test/test.dart';

void main() {
  const lag =
      LatencySnapshot(count: 6000, p50: 200, p90: 400, p99: 1100, max: 6000);

  test('the stats line', () {
    expect(
      formatStats(
        loopLag: lag,
        activeCalls: 3,
        ringingCalls: 1,
        relayedCalls: 3,
        rssBytes: 18 * 1024 * 1024 + 300000,
      ),
      'loop lag p50 0.2 p90 0.4 p99 1.1 max 6.0 ms (n 6000), '
      'calls 3 active, 1 ringing, 3 relayed, rss 18 MB',
    );
  });

  test('without in-process media there is no relay count', () {
    expect(
      formatStats(
        loopLag: LatencySnapshot.empty,
        activeCalls: 0,
        ringingCalls: 0,
        rssBytes: 0,
      ),
      'loop lag p50 0.0 p90 0.0 p99 0.0 max 0.0 ms (n 0), '
      'calls 0 active, 0 ringing, rss 0 MB',
    );
  });
}
