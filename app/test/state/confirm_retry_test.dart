// 확정·직접 입력·건너뜀이 연결 오류로 실패하면 다시 보내 주지 않는다(대기열은 사진 업로드뿐).
// 그래서 문구는 "다시 확정해 주세요"로 알리고, 같은 내용으로 다시 보낼 때는 같은 Idempotency-Key 를 써서
// 응답만 잃은 경우(서버는 처리함) 끼니가 둘 생기지 않게 한다.
import 'package:challory/core/engine/engine.dart';
import 'package:challory/data/models.dart';
import 'package:challory/services/api/challory_api.dart';
import 'package:challory/services/api/mock_api.dart';
import 'package:challory/services/auth/auth_service.dart';
import 'package:challory/state/app_state.dart';
import 'package:challory/state/session.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Api extends MockChalloryApi {
  final keys = <String>[];
  final skipKeys = <String>[];
  int offlineNext = 0;
  @override
  bool get isRemote => true;
  @override
  Future<ConfirmResult> createManualMeal(MealSlot slot, List<Map<String, dynamic>> items, {String? localDate, required String idempotencyKey}) {
    keys.add(idempotencyKey);
    if (offlineNext > 0) {
      offlineNext--;
      throw const ApiException(0, 'offline');
    }
    return super.createManualMeal(slot, items, localDate: localDate, idempotencyKey: idempotencyKey);
  }

  @override
  Future<SkipResult> skipMeal(String localDate, MealSlot slot, {required String idempotencyKey}) {
    skipKeys.add(idempotencyKey);
    if (offlineNext > 0) {
      offlineNext--;
      throw const ApiException(0, 'offline');
    }
    return super.skipMeal(localDate, slot, idempotencyKey: idempotencyKey);
  }
}

const _item = MealItem(id: 'k', candidates: ['김치찌개'], candKcal: [450], portion: '1인분', kind: ItemKind.side);

void main() {
  tearDown(resetSession);

  ProviderContainer make(_Api api) {
    final c = ProviderContainer(overrides: [apiProvider.overrideWithValue(api), authServiceProvider.overrideWithValue(MockAuthService(true))]);
    addTearDown(c.dispose);
    return c;
  }

  test('연결 오류 문구는 다시 보내 준다고 약속하지 않는다', () {
    final t = apiErrorText(const ApiException(0, ''));
    expect(t, isNot(contains('보낼게요')));
    expect(t, contains('다시'));
  });

  test('직접 입력 확정이 연결 오류로 실패하면 "다시 확정해 주세요" · 같은 내용으로 다시 보내면 같은 멱등 키', () async {
    final api = _Api()..offlineNext = 1;
    final meals = make(api).read(mealsProvider.notifier);
    final err = await meals.confirm(MealSlot.lunch, const [_item], 450, key: null);
    expect(err, contains('확정하지 못했어요'));
    expect(err, isNot(contains('보낼게요')));
    expect(await meals.confirm(MealSlot.lunch, const [_item], 450, key: null), isNull);
    expect(api.keys, hasLength(2));
    expect(api.keys[1], api.keys[0], reason: '응답만 잃은 경우 서버가 같은 끼니로 돌려준다');
  });

  test('성공한 뒤 같은 내용을 또 기록하면 새 멱등 키(두 번째 끼니)', () async {
    final api = _Api();
    final meals = make(api).read(mealsProvider.notifier);
    await meals.confirm(MealSlot.snack, const [_item], 450, key: null);
    await meals.confirm(MealSlot.snack, const [_item], 450, key: null);
    expect(api.keys.toSet(), hasLength(2));
  });

  test('건너뜀도 연결 오류 뒤 다시 누르면 같은 멱등 키', () async {
    final api = _Api()..offlineNext = 1;
    final meals = make(api).read(mealsProvider.notifier);
    expect(await meals.skip(MealSlot.breakfast), isNotNull);
    await meals.skip(MealSlot.breakfast);
    expect(api.skipKeys, hasLength(2));
    expect(api.skipKeys[1], api.skipKeys[0]);
  });
}
