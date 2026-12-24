import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jasmine/basic/comment_seal.dart';
import 'package:jasmine/screens/components/reader_wheel.dart';

void main() {
  test('comment filters match visible text across inline markup', () {
    addTearDown(() => updateCommentSealWords([]));
    updateCommentSealWords(['屏蔽', '']);
    expect(matchCommentSealed('屏<em>蔽</em>'), isTrue);
    expect(matchCommentSealed('<a title="屏蔽">正文</a>'), isFalse);
  });

  testWidgets(
    'wheel coalesces a frame and ignores pending input after disposal',
    (tester) async {
      final pages = <int>[];
      final wheel = ReaderWheel(
        turnPage: (sign) async => pages.add(sign),
        readOffset: () => 0,
        jumpOffset: (_) => fail('unexpected distance scroll'),
        viewport: () => 480,
        limits: () => const ReaderWheelRange(0, 1920),
        pageMode: () => true,
        eventsPerPage: () => 2,
        stepFraction: () => 0.5,
        noAnimation: () => true,
      );
      const event = PointerScrollEvent(scrollDelta: Offset(0, 60));
      wheel.onScroll(event);
      wheel.onScroll(event);
      await tester.pump();
      expect(pages, isEmpty);
      wheel.onScroll(event);
      await tester.pump();
      expect(pages, [1]);
      wheel.onScroll(event);
      await tester.pump();
      wheel.onScroll(event);
      wheel.dispose();
      await tester.pump();
      expect(pages, [1]);
    },
  );
}
