import 'package:PiliPlus/services/btr_proxy/range_planner.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('plans exact contiguous ranges including a short tail', () {
    final pieces = BtrRangePlanner.split(
      const BtrByteRange(10, 30),
      chunkSize: 8,
    );
    expect(
      pieces.map((e) => (e.start, e.end, e.length)),
      [(10, 17, 8), (18, 25, 8), (26, 30, 5)],
    );
  });

  test('parses seek, suffix, and clipped ranges', () {
    expect(BtrRangePlanner.parse('bytes=20-', 100)!.end, 99);
    expect(BtrRangePlanner.parse('bytes=-10', 100)!.start, 90);
    expect(BtrRangePlanner.parse('bytes=90-200', 100)!.end, 99);
    expect(BtrRangePlanner.parse('bytes=100-', 100), isNull);
  });
}
