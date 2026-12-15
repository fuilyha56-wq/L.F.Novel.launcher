import 'package:flutter_test/flutter_test.dart';
import 'package:nai_launcher/core/lfn/tile_layout_v2.dart';

void main() {
  test('matches V2 on uneven rows, odd padding and fractional sampling', () {
    final plan = TileLayoutV2(832, 1216, 2);
    expect(plan.count, 6);
    final tile = plan.tileAt(3);
    expect((tile.row, tile.column), (1, 1));
    expect(tile.x, (
      sourceStart: 400,
      sourceLength: 432,
      sampleOffset: 0,
      inputStart: 80,
      inputLength: 864,
      coreStart: 832,
      coreLength: 832,
      cropStart: 112,
    ));
    expect(tile.y, (
      sourceStart: 389,
      sourceLength: 438,
      sampleOffset: 1,
      inputStart: 74,
      inputLength: 875,
      coreStart: 811,
      coreLength: 811,
      cropStart: 106,
    ));
  });

  test('complete axis coverage with bounded context and no shifted crop', () {
    for (final d in [1, 2, 6, 17, 511, 512, 513, 832, 1023, 1024, 1025, 4096]) {
      for (var s = 2; s <= 6; s++) {
        final plan = TileLayoutV2(d, 1, s);
        var next = 0;
        for (var i = 0; i < plan.columns; i++) {
          final x = plan.tileAt(i).x;
          final before = x.cropStart - x.inputStart;
          expect(x.coreStart, next);
          expect(x.coreLength, inInclusiveRange(1, 1024));
          expect(x.sourceStart, greaterThanOrEqualTo(0));
          expect(x.sourceStart + x.sourceLength, lessThanOrEqualTo(d));
          expect(x.inputStart, greaterThanOrEqualTo(0));
          expect(x.inputStart + x.inputLength, lessThanOrEqualTo(1024));
          expect(x.sampleOffset, inInclusiveRange(0, s - 1));
          expect(before, inInclusiveRange(0, 32));
          expect(x.inputLength - before - x.coreLength, inInclusiveRange(0, 32));
          expect(x.sourceStart * s + x.sampleOffset + before, next);
          next += x.coreLength;
        }
        expect(next, d * s);
      }
    }
  });

  test('no historical 64-tile cap, invalid ranges rejected', () {
    expect(TileLayoutV2(832, 1216, 6).count, 48);
    expect(TileLayoutV2(1024, 1024, 2).count, 4);
    expect(TileLayoutV2(1025, 1025, 2).count, 9);
    expect(TileLayoutV2(4096, 4096, 6).count, 576);
    expect(() => TileLayoutV2(0, 1, 2), throwsRangeError);
    expect(() => TileLayoutV2(1, 1, 7), throwsRangeError);
    expect(() => TileLayoutV2(1, 1, 2).tileAt(1), throwsRangeError);
    expect(() => TileLayoutV2(1 << 50, 1 << 50, 2), throwsRangeError);
  });
}
