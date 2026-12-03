// P1 '규칙 미리 보기': 참가 전(세션 없음)에도 셸 게이트의 '참가 중인 챌린지가 없어요' 대신 규칙을 보여 준다.
import 'package:challory/core/theme/theme.dart';
import 'package:challory/router.dart';
import 'package:challory/services/api/mock_api.dart';
import 'package:challory/services/auth/auth_service.dart';
import 'package:challory/state/app_state.dart';
import 'package:challory/state/session.dart';
import 'package:challory/ui/screens/p11_rules.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _NoSession extends MockChalloryApi {
  @override
  bool get isRemote => true;
}

void main() {
  tearDown(resetSession);

  testWidgets('로그인 전 미리 보기 경로는 게이트 없이 규칙 화면(뒤로 가기 있음)', (tester) async {
    tester.view.physicalSize = const Size(420, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final auth = MockAuthService();
    final router = buildRouter(initialLocation: R.p1, auth: auth);
    addTearDown(router.dispose);
    await tester.pumpWidget(ProviderScope(
      overrides: [authServiceProvider.overrideWithValue(auth), apiProvider.overrideWithValue(_NoSession())],
      child: MaterialApp.router(theme: buildTheme(Brightness.light), routerConfig: router),
    ));
    await tester.pumpAndSettle();
    router.push(R.rulesPreview);
    await tester.pumpAndSettle();
    expect(find.byType(RulesScreen), findsOneWidget);
    expect(find.text('참가 중인 챌린지가 없어요'), findsNothing);
    expect(find.byTooltip('뒤로'), findsOneWidget);
    await tester.tap(find.byTooltip('뒤로'));
    await tester.pumpAndSettle();
    expect(router.state.uri.path, R.p1);
  });
}
