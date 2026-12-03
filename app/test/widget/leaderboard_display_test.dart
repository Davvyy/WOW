// P9 표시: 잠정 행이 있으면 '확정된 점수가 없어요' 빈 화면 대신 한 줄 안내 · '더 보기' 문구 없음 · 잠정 안내 문장
import 'package:challory/data/mock/mock_data.dart';
import 'package:challory/data/models.dart';
import 'package:challory/router.dart';
import 'package:challory/services/api/mock_api.dart';
import 'package:challory/state/app_state.dart';
import 'package:challory/state/session.dart';
import 'package:flutter_test/flutter_test.dart';

import 'screens_test.dart' show pumpApp;

/// 점검 기간: 오늘 잠정 행은 나 하나, 확정 누적은 아직 없음, 장부도 비어 있음
class _CheckingApi extends MockChalloryApi {
  @override
  Future<Leaderboard> fetchLeaderboard() async =>
      const Leaderboard(total: 1, today: [LeaderRow(rank: 1, name: '지수', score: 150, me: true, participantId: 'p-1')], cumulative: []);

  @override
  Future<List<LedgerRow>> fetchLedger() async => const [];
}

const _note = '확정 순위는 점검 기간이 끝난 다음 날 09:00부터 보여요';

void main() {
  tearDown(resetSession);

  testWidgets('A8 오늘(잠정) 탭: 내 잠정 행 아래 빈 화면 대신 한 줄 안내, 누적 탭에만 빈 화면', (tester) async {
    await pumpApp(tester, location: R.rank, overrides: [apiProvider.overrideWithValue(_CheckingApi())]);
    expect(find.textContaining('지수(나)'), findsOneWidget);
    expect(find.text('아직 확정된 점수가 없어요'), findsNothing);
    expect(find.text(_note), findsOneWidget);
    expect(find.textContaining('20명씩 더 보기'), findsNothing, reason: '전체 1명 = 보이는 1명');
    expect(find.text('전체 1명'), findsOneWidget);

    await tester.tap(find.text('누적'));
    await tester.pumpAndSettle();
    expect(find.text('아직 확정된 점수가 없어요'), findsOneWidget);
    expect(find.text(_note), findsNothing);
  });

  testWidgets('A8 보이는 행보다 더 있어도 "더 보기" 문구는 없다(버튼이 없음, 전수 점검 #14)', (tester) async {
    await pumpApp(tester, location: R.rank);
    expect(find.text('전체 42명'), findsOneWidget, reason: '모의 전체 42명');
    expect(find.textContaining('더 보기'), findsNothing);
  });

  testWidgets('B3 잠정 안내는 한 문장씩', (tester) async {
    await pumpApp(tester, location: R.rank);
    expect(find.text('잠정 순위예요. 매시간 바뀌고 내일 09:00에 확정돼요.'), findsOneWidget);
    expect(find.textContaining('잠정 · 매시간 갱신'), findsNothing);
  });

  testWidgets('M1 내가 2위면 포디움은 1·2·3위(나 포함)이고 4위는 아래 목록에 한 번만', (tester) async {
    await pumpApp(tester, location: R.rank, overrides: [apiProvider.overrideWithValue(_PodiumApi())]);
    expect(find.bySemanticsLabel(RegExp(r'^2위 지수 ')), findsOneWidget, reason: '포디움 2위 자리에 나');
    expect(find.bySemanticsLabel(RegExp(r'^4위 라온')), findsOneWidget, reason: '4위는 포디움에 오르지 않고 목록에만');
    expect(find.text('라온'), findsOneWidget, reason: '4위는 목록에 한 번');
  });
}

class _PodiumApi extends MockChalloryApi {
  static const _rows = [
    LeaderRow(rank: 1, name: '하늘', score: 140, participantId: 'p1', fill: 4),
    LeaderRow(rank: 2, name: '지수', score: 130, me: true, participantId: 'p2', fill: 4),
    LeaderRow(rank: 3, name: '바다', score: 120, participantId: 'p3', fill: 4),
    LeaderRow(rank: 4, name: '라온', score: 110, participantId: 'p4', fill: 4),
    LeaderRow(rank: 5, name: '보라', score: 100, participantId: 'p5', fill: 4),
  ];
  @override
  Future<Leaderboard> fetchLeaderboard() async => const Leaderboard(total: 5, today: _rows, cumulative: _rows);
}
