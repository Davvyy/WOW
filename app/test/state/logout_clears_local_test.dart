// 로그아웃·계정 삭제·계정 전환: 이 기기에 남은 이전 사용자의 끼니 목록·업로드 대기 사진을 다음 사용자에게 넘기지 않는다.
import 'dart:typed_data';

import 'package:challory/core/engine/engine.dart';
import 'package:challory/data/models.dart';
import 'package:challory/services/api/challory_api.dart';
import 'package:challory/services/api/mock_api.dart';
import 'package:challory/services/auth/auth_service.dart';
import 'package:challory/services/photo/meal_uploader.dart';
import 'package:challory/state/app_state.dart';
import 'package:challory/state/session.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Remote extends MockChalloryApi {
  @override
  bool get isRemote => true;
}

PreparedPhoto _photo() => PreparedPhoto(bytes: Uint8List(8), sha256: 'a' * 64, width: 10, height: 10, capturedAt: DateTime.utc(2026, 10, 13, 3));

void main() {
  tearDown(resetSession);

  test('로그아웃하면 오늘 끼니 목록을 비운다', () async {
    final auth = MockAuthService(true);
    final c = ProviderContainer(overrides: [apiProvider.overrideWithValue(_Remote()), authServiceProvider.overrideWithValue(auth)]);
    addTearDown(c.dispose);
    c.listen(mealsProvider, (_, _) {});
    c.read(mealsProvider.notifier).reset([const MealRecord(slot: MealSlot.lunch, status: MealStatus.confirmed, kcal: 500, serverId: 'm1')]);
    await auth.signOut();
    await Future<void>.delayed(Duration.zero);
    expect(c.read(mealsProvider), isEmpty);
  });

  test('clearLocalUserData: 업로드 대기열·끼니 목록을 지운다', () async {
    final c = ProviderContainer(overrides: [
      apiProvider.overrideWithValue(_Remote()),
      authServiceProvider.overrideWithValue(MockAuthService(true)),
    ]);
    addTearDown(c.dispose);
    final up = c.read(mealUploaderProvider);
    final job = PendingCapture(_photo(), uploadKey: 'u', mealKey: 'm', localTag: 'lunch');
    up.pending.add(job);
    await up.store.save(job);
    c.read(mealsProvider.notifier).reset([const MealRecord(slot: MealSlot.lunch, status: MealStatus.captured, pendingUpload: true, localKey: 'u')]);
    await c.read(localUserDataProvider).clear();
    expect(up.pending, isEmpty);
    expect(await up.store.loadAll(), isEmpty);
    expect(c.read(mealsProvider), isEmpty);
  });
}
