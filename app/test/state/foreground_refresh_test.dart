// 포그라운드 복귀(05 §5 "앱 실행·포그라운드 복귀·새로고침 시 3일 재조회"): 걸음·오늘 끼니를 다시 읽고,
// KST 날짜가 바뀌었으면 세션(today·dayIndex·주간 건너뜀)도 다시 읽는다.
import 'package:challory/services/api/mock_api.dart';
import 'package:challory/services/auth/auth_service.dart';
import 'package:challory/services/health/health_models.dart';
import 'package:challory/services/health/health_source.dart';
import 'package:challory/state/app_state.dart';
import 'package:challory/state/session.dart';
import 'package:challory/services/api/challory_api.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Api extends MockChalloryApi {
  int sessionReads = 0;
  final mealDays = <String>[];
  @override
  bool get isRemote => true;
  @override
  Future<List<ChallengeSession>> fetchSessions() {
    sessionReads++;
    return super.fetchSessions();
  }

  @override
  Future<List<ServerMeal>> fetchMealsOn(String localDate) async {
    mealDays.add(localDate);
    return const [];
  }
}

class _Health implements HealthSource {
  int reads = 0;
  @override
  String get platformLabel => 'Health Connect';
  @override
  Future<HealthAvailability> availability() async => HealthAvailability.ready;
  @override
  Future<PermissionResult> requestPermissions() async => PermissionResult.granted;
  @override
  Future<PermissionResult> permissionStatus() async => PermissionResult.granted;
  @override
  Future<List<HealthDay>> fetchDays({DateTime? now}) async {
    reads++;
    return const [];
  }
}

void main() {
  tearDown(resetSession);

  test('복귀하면 걸음과 오늘 끼니를 다시 읽고, 같은 날이면 세션은 그대로', () async {
    final api = _Api();
    final health = _Health();
    var today = '2026-11-10';
    final c = ProviderContainer(overrides: [
      apiProvider.overrideWithValue(api),
      authServiceProvider.overrideWithValue(MockAuthService(true)),
      healthSourceProvider.overrideWithValue(health),
      foregroundRefreshProvider.overrideWith((ref) => ForegroundRefresher(ref, today: () => today)),
    ]);
    addTearDown(c.dispose);
    await c.read(sessionsProvider.future);
    expect(api.sessionReads, 1);

    await c.read(foregroundRefreshProvider).run();
    expect(health.reads, 1);
    expect(api.mealDays, isNotEmpty);
    await c.read(sessionsProvider.future);
    expect(api.sessionReads, 1, reason: '날짜가 같으면 세션을 다시 읽지 않는다');

    today = '2026-11-11';
    await c.read(foregroundRefreshProvider).run();
    await c.read(sessionsProvider.future);
    expect(api.sessionReads, 2, reason: '자정을 넘기면 today·dayIndex·주간 건너뜀을 다시 읽는다');
    expect(health.reads, 2);
  });
}
