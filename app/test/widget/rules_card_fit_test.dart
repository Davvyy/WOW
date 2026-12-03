// P11 규칙 카드: 폴드 바깥 화면처럼 좁은 폭 + 큰 글자에서도 본문이 넘치지 않는다(고정 높이 188 이었음)
import 'package:challory/router.dart';
import 'package:challory/state/session.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'screens_test.dart' show pumpApp;

void main() {
  tearDown(resetSession);

  testWidgets('344dp 폭 · 글자 1.3배: 규칙 카드에 넘침 오류가 없다', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpApp(tester, location: R.rules);
    tester.view.physicalSize = const Size(344, 2600);
    await tester.pumpAndSettle();
    for (var i = 0; i < 4; i++) {
      final e = tester.takeException();
      if (e is FlutterError) debugPrint(e.toStringDeep());
      expect(e, isNull, reason: '카드 ${i + 1}');
      await tester.tap(find.byTooltip('다음 규칙'), warnIfMissed: false);
      await tester.pumpAndSettle();
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('344dp 폭 · 글자 1.3배: 첫 카드 본문이 잘리지 않는다(카드 높이가 내용에 맞음)', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpApp(tester, location: R.rules);
    tester.view.physicalSize = const Size(344, 2600);
    await tester.pumpAndSettle();
    final body = tester.renderObject<RenderParagraph>(find.textContaining('세 끼를 찍고').first);
    expect(body.size.height, greaterThanOrEqualTo(body.getMaxIntrinsicHeight(body.size.width) - 0.5));
  });
}
