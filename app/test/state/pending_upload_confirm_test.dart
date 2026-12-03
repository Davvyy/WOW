// 사진이 아직 서버에 올라가지 않은 촬영 끼니(업로드 대기)는 확정할 수 없다.
// 확정을 허용하면 사진 없는 직접 입력 끼니가 따로 생기고, 대기열이 나중에 성공해 사진 끼니가 하나 더 생겨 섭취가 두 번 들어간다.
import 'package:challory/data/models.dart';
import 'package:challory/core/engine/engine.dart';
import 'package:challory/services/api/challory_api.dart';
import 'package:challory/services/api/mock_api.dart';
import 'package:challory/services/auth/auth_service.dart';
import 'package:challory/state/app_state.dart';
import 'package:challory/state/session.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Api extends MockChalloryApi {
  int manual = 0;
  @override
  bool get isRemote => true;
  @override
  Future<ConfirmResult> createManualMeal(MealSlot slot, List<Map<String, dynamic>> items, {String? localDate, required String idempotencyKey}) {
    manual++;
    return super.createManualMeal(slot, items, localDate: localDate, idempotencyKey: idempotencyKey);
  }
}

void main() {
  tearDown(resetSession);

  test('업로드 대기 끼니를 확정하면 거절하고 서버에 새 끼니를 만들지 않는다', () async {
    final api = _Api();
    final c = ProviderContainer(overrides: [
      apiProvider.overrideWithValue(api),
      authServiceProvider.overrideWithValue(MockAuthService(true)),
    ]);
    addTearDown(c.dispose);
    final meals = c.read(mealsProvider.notifier);
    meals.reset([const MealRecord(slot: MealSlot.lunch, status: MealStatus.captured, pendingUpload: true, localKey: 'job-1')]);
    const item = MealItem(id: 'k', candidates: ['김치찌개'], candKcal: [450], portion: '1인분', kind: ItemKind.side);
    final err = await meals.confirm(MealSlot.lunch, const [item], 450, key: 'job-1');
    expect(err, isNotNull);
    expect(api.manual, 0);
    final m = meals.byKey('job-1')!;
    expect(m.status, MealStatus.captured, reason: '화면 상태도 그대로');
    expect(c.read(mealsProvider).length, 1);
  });
}
