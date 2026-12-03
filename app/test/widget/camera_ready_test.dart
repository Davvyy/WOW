// 카메라가 준비되기 전에 셔터를 누르면 사진 없는 "분석 중" 끼니가 생긴다 → 준비 전에는 셔터를 끄고,
// 서버 모드에서 사진 없이 촬영 끼니를 더하지 않는다.
import 'package:challory/core/engine/engine.dart';
import 'package:challory/core/theme/theme.dart';
import 'package:challory/services/api/mock_api.dart';
import 'package:challory/services/auth/auth_service.dart';
import 'package:challory/state/app_state.dart';
import 'package:challory/state/session.dart';
import 'package:challory/ui/screens/p6_camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Remote extends MockChalloryApi {
  @override
  bool get isRemote => true;
}

void main() {
  tearDown(resetSession);

  testWidgets('카메라 준비 전에는 셔터가 꺼져 있다', (tester) async {
    await tester.pumpWidget(ProviderScope(child: MaterialApp(theme: buildTheme(Brightness.light), home: const CameraScreen())));
    final shutter = find.descendant(of: find.bySemanticsLabel('촬영'), matching: find.byType(GestureDetector));
    expect(tester.widget<GestureDetector>(shutter.first).onTap, isNull);
  });

  test('서버 모드: 사진 없이 capture 하면 끼니를 더하지 않고 안내 문구', () async {
    final c = ProviderContainer(overrides: [apiProvider.overrideWithValue(_Remote()), authServiceProvider.overrideWithValue(MockAuthService(true))]);
    addTearDown(c.dispose);
    final err = await c.read(mealsProvider.notifier).capture(MealSlot.lunch, '12:00');
    expect(err, isNotNull);
    expect(c.read(mealsProvider), isEmpty);
    expect(c.read(mealsProvider.notifier).lastCapturedKey, isNull);
  });
}
