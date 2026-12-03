// P5 정정 표시: 사유와 무관하게 '저녁 무효'로 쓰지 않는다. 무효 처리된 끼니가 있으면 그 끼니, 없으면 사유로.
import 'package:challory/core/engine/engine.dart';
import 'package:challory/data/models.dart';
import 'package:flutter_test/flutter_test.dart';

LedgerRow _row(String reason, List<MealInput> meals) => LedgerRow(
    d: 3, date: '10.12', steps: 0, bmr: 1500, a: 0, i: 0, dd: 0, s: 12.7, f: 0, floorApplied: false, substituted: const [],
    check: false, provisional: false, note: '', history: '', health: false, meals: meals, revisionReason: reason, sBefore: 41.2);

void main() {
  test('무효 처리된 끼니가 있으면 그 끼니 이름(점심 무효)', () {
    final r = revisionLabel(_row('dup_photo', const [MealInput(slot: MealSlot.lunch, status: MealStatus.voided)]));
    expect(r.voided, [MealSlot.lunch]);
    expect(r.chip, '정정됨 · 점심 무효');
  });

  test('걸음 급증 정정은 끼니 무효로 쓰지 않는다', () {
    final r = revisionLabel(_row('steps_spike', const [MealInput(slot: MealSlot.dinner, status: MealStatus.confirmed, kcal: 600)]));
    expect(r.voided, isEmpty);
    expect(r.chip, isNot(contains('무효')));
    expect(r.chip, '정정됨 · 걸음 확인');
  });

  test('M17 순위 밖 사유: 본인 조건(기록 모드)과 운영자 조치(순위 제외)를 나눈다', () {
    expect(rankOutLabel(rankEligible: false, warningCount: 0), '기록 모드');
    expect(rankOutLabel(rankEligible: true, warningCount: 3), '순위 제외');
    expect(rankOutLabel(rankEligible: false, warningCount: 3), '순위 제외');
    expect(rankOutLabel(rankEligible: true, warningCount: 0), '순위에는 들어가지 않아요');
  });
}
