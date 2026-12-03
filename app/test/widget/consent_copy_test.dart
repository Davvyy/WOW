// 동의 문구: 사진 보관은 D56(보관·취소 즉시, 아니면 종료일+30일) · P3 '철회는 설정에서'의 실제 경로가 P12 에 있다
import 'package:challory/router.dart';
import 'package:challory/state/session.dart';
import 'package:flutter_test/flutter_test.dart';

import 'screens_test.dart' show pumpApp;

void main() {
  tearDown(resetSession);

  testWidgets('P3: 사진 보관 문구는 종료 30일(D56) · 7일 아님', (tester) async {
    await pumpApp(tester, location: R.p3);
    expect(find.textContaining('7일 후 삭제'), findsNothing);
    expect(find.textContaining('30일'), findsWidgets);
  });

  testWidgets('P12: 사진 보관 30일 · 건강 정보 동의 철회 줄이 있다', (tester) async {
    await pumpApp(tester, location: R.settings);
    expect(find.textContaining('7일 후 삭제'), findsNothing);
    expect(find.textContaining('30일'), findsWidgets);
    expect(find.text('건강 정보 동의 철회'), findsOneWidget);
  });
}
