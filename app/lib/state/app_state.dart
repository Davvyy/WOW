import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../core/config.dart';
import '../core/engine/engine.dart';
import '../data/mock/mock_data.dart';
import '../data/models.dart';
import '../services/health/health_models.dart';
import '../services/health/health_package_source.dart';
import '../services/health/health_source.dart';
import '../services/health/mock_health_source.dart';
import '../services/api/challory_api.dart';
import '../services/api/meal_wire.dart';
import '../services/api/mock_api.dart';
import '../services/api/supabase_api.dart';
import '../services/auth/auth_service.dart';
import '../services/photo/meal_uploader.dart';
import '../services/photo/server_photo_cache.dart';
import '../services/share/meal_share.dart';
import '../services/photo/photo_prep.dart';
import '../services/score_simulator.dart';
import 'session.dart';

/// 서버 호출 계층. SUPABASE_URL 이 있으면 Edge Functions, 없으면 같은 흐름의 모의 구현.
final apiProvider = Provider<ChalloryApi>((_) {
  if (AppConfig.hasSupabase) {
    try {
      return SupabaseChalloryApi(Supabase.instance.client);
    } catch (_) {}
  }
  return MockChalloryApi();
});

/// 로그인. 서버 모드는 Supabase Auth(Kakao·Apple), 모의 모드는 버튼만 누르면 로그인된 것으로 본다.
final authServiceProvider = Provider<AuthService>((_) {
  if (AppConfig.hasSupabase) {
    try {
      return SupabaseAuthService(Supabase.instance.client);
    } catch (_) {}
  }
  return MockAuthService();
});

/// 온보딩(P1 코드 → 로그인 → P2 프로필·건강 동의 → P3 약관·국외 AI 동의 → 참가) 입력을 모아 두는 초안
class OnboardingDraft {
  const OnboardingDraft({this.code = '', this.invite, this.nickname = '', this.sex = Sex.m, this.birthYear, this.heightCm, this.weightKg,
      this.pregnancy = false, this.eatingDisorder = false, this.sensitiveHealth = false, this.join, this.monthly = false});
  final String code;
  final InviteSummary? invite;
  final String nickname;
  final Sex sex;
  final int? birthYear;
  final double? heightCm;
  final double? weightKg;
  final bool pregnancy;
  final bool eatingDisorder;
  final bool sensitiveHealth;
  final JoinResult? join;

  /// 코드 없이 이번 달 챌린지로 참가(P1 기본 버튼)
  final bool monthly;

  bool get profileReady => nickname.trim().length >= 2 && birthYear != null && heightCm != null && weightKg != null && sensitiveHealth;

  OnboardingDraft copyWith({String? code, InviteSummary? invite, String? nickname, Sex? sex, int? birthYear, double? heightCm, double? weightKg,
          bool? pregnancy, bool? eatingDisorder, bool? sensitiveHealth, JoinResult? join, bool? monthly}) =>
      OnboardingDraft(
        code: code ?? this.code,
        invite: invite ?? this.invite,
        nickname: nickname ?? this.nickname,
        sex: sex ?? this.sex,
        birthYear: birthYear ?? this.birthYear,
        heightCm: heightCm ?? this.heightCm,
        weightKg: weightKg ?? this.weightKg,
        pregnancy: pregnancy ?? this.pregnancy,
        eatingDisorder: eatingDisorder ?? this.eatingDisorder,
        sensitiveHealth: sensitiveHealth ?? this.sensitiveHealth,
        join: join ?? this.join,
        monthly: monthly ?? this.monthly,
      );
}

class OnboardingNotifier extends Notifier<OnboardingDraft> {
  @override
  OnboardingDraft build() => const OnboardingDraft();

  void setInvite(String code, InviteSummary? invite, {String? nickname}) =>
      state = OnboardingDraft(code: code, invite: invite, nickname: nickname ?? state.nickname);

  void setNickname(String nickname) => state = state.copyWith(nickname: nickname);

  /// 코드 대신 이번 달 챌린지로 참가하기로 표시
  void chooseMonthly() => state = OnboardingDraft(monthly: true, nickname: state.nickname);

  void setProfile({required String nickname, required Sex sex, required int birthYear, required double heightCm, required double weightKg,
          required bool pregnancy, required bool eatingDisorder, required bool sensitiveHealth}) =>
      state = state.copyWith(nickname: nickname.trim(), sex: sex, birthYear: birthYear, heightCm: heightCm, weightKg: weightKg,
          pregnancy: pregnancy, eatingDisorder: eatingDisorder, sensitiveHealth: sensitiveHealth);

  /// P3 마지막 단계: 서버 join_challenge. 자격·기록 모드 판정은 서버가 한다. 성공 시 null, 아니면 안내 문구.
  Future<String?> join({required bool terms, required bool overseasAi}) async {
    final d = state;
    final api = ref.read(apiProvider);
    if (!d.profileReady) {
      if (!api.isRemote) return null; // 모의 모드에서 화면 목록으로 바로 P3 를 연 경우(검수용)
      return '기본 정보를 먼저 입력해 주세요';
    }
    try {
      String? challengeId;
      if (d.monthly) {
        final open = await api.fetchOpenChallenges();
        challengeId = open.where((o) => o.joinable && o.myStatus == null).firstOrNull?.challengeId;
        if (challengeId == null) return '지금 참가할 수 있는 이번 달 챌린지가 없어요';
      }
      final r = await api.joinChallenge(JoinRequest(
            code: d.monthly ? null : d.code, challengeId: challengeId, nickname: d.nickname, sex: d.sex, birthYear: d.birthYear!, heightCm: d.heightCm!, weightKg: d.weightKg!,
            pregnancy: d.pregnancy, eatingDisorder: d.eatingDisorder, terms: terms, sensitiveHealth: d.sensitiveHealth, overseasAi: overseasAi));
      if (ref.mounted) {
        state = state.copyWith(join: r);
        ref.invalidate(sessionsProvider); // 새 참가 정보로 세션 다시 읽기
        ref.invalidate(mySettingsProvider); // 참가 때 저장한 AI 동의 다시 읽기
      }
      return null;
    } catch (e) {
      return apiErrorText(e);
    }
  }
}

final onboardingProvider = NotifierProvider<OnboardingNotifier, OnboardingDraft>(OnboardingNotifier.new);

/// 리더보드(최신 스냅샷)·내 점수 장부. 서버 모드는 PostgREST, 모의 모드는 프로토타입 값.
final leaderboardProvider = FutureProvider<Leaderboard>((ref) async {
  await ref.watch(sessionProvider.future); // 선택한 챌린지가 바뀌면 다시 읽기
  return ref.watch(apiProvider).fetchLeaderboard();
});
final ledgerProvider = FutureProvider<List<LedgerRow>>((ref) async {
  await ref.watch(sessionProvider.future);
  return ref.watch(apiProvider).fetchLedger();
});

/// 화면용: 값이 아직 없으면 모의 모드는 프로토타입 값으로 바로 그리고, 서버 모드는 null(로딩·오류 표시).
/// 내 행 이름은 세션의 지금 닉네임: 닉네임을 바꾼 뒤 스냅샷(매시)이 다시 만들어지기 전에도 새 이름이 보인다(D81).
Leaderboard? watchLeaderboard(WidgetRef ref) {
  final lb = ref.watch(leaderboardProvider).value ?? (ref.read(apiProvider).isRemote ? null : mockLeaderboard);
  final nick = ref.watch(sessionProvider).value?.me.nickname;
  return nick == null || lb == null ? lb : lb.withMyName(nick);
}
List<LedgerRow>? watchLedger(WidgetRef ref) => ref.watch(ledgerProvider).value ?? (ref.read(apiProvider).isRemote ? null : mockLedger);

/// 공지 목록(N-03). 열면 [markAllRead] 로 읽음 처리(서버 read_at).
class NoticesNotifier extends AsyncNotifier<List<Notice>> {
  @override
  Future<List<Notice>> build() {
    ref.watch(authChangesProvider);
    return ref.watch(apiProvider).fetchNotices();
  }

  int get unread => (state.value ?? const []).where((n) => !n.read).length;

  Future<void> markRead(Iterable<String> ids) async {
    final list = state.value;
    if (list == null) return;
    final targets = {for (final n in list) if (!n.read && ids.contains(n.id)) n.id};
    if (targets.isEmpty) return;
    state = AsyncData([for (final n in list) targets.contains(n.id) ? n.markRead() : n]); // 화면 먼저
    try {
      await ref.read(apiProvider).markNoticesRead(targets.toList());
    } on ApiException {
      // 읽음 표시는 다음에 다시 시도해도 되는 부가 정보 — 화면 상태는 유지
    }
  }

  Future<void> markAllRead() => markRead([for (final n in state.value ?? const <Notice>[]) n.id]);
}

final noticesProvider = AsyncNotifierProvider<NoticesNotifier, List<Notice>>(NoticesNotifier.new);

/// 최종 결과(Published): 서버는 발표 때 만든 확정 누적 스냅샷(transition_challenge), 모의는 프로토타입 최종 순위
List<LeaderRow> watchFinalRows(WidgetRef ref) =>
    ref.read(apiProvider).isRemote ? (watchLeaderboard(ref)?.cumulative ?? const []) : mockFinal;

/// 최종 결과의 내 행(순위 제외면 null)
LeaderRow? myFinalRow(List<LeaderRow> rows) => rows.where((r) => r.me).firstOrNull;

/// 서버 장부 한 줄 → 화면용 결과(분해값은 서버 값 그대로, M_p 는 BMR 로 계산).
/// 끼니 수는 서버 값(breakdown), 없으면(옛 행) 그날 끼니 입력으로 센다 — 홈 링의 '끼니를 1개 이상' 안내가 이 값을 본다.
SimulateResult resultFromLedgerRow(LedgerRow r) => SimulateResult(
      bmr: r.bmr,
      bmrRaw: null,
      activity: ActivityResult(stepsOut: r.steps, stepsNetKcal: 0, sessionsNetKcal: 0, floorsKcal: 0, aRaw: r.a, aD: r.a, aCapped: false, sessionMets: const []),
      intake: IntakeResult(iD: r.i, mP: engine.m(r.bmr), mainMealCount: r.mainMealCount ?? engine.intake(bmr: r.bmr, meals: r.meals).mainMealCount, snackCount: 0, substituteSlots: r.substituted, draftSlots: const [],
          pendingSlots: const [], skipsToday: 0, skipOver: false, substituteValues: r.substituteValues),
      score: ScoreResult(fP: r.f, floorApplied: r.floorApplied, dD: r.dd, sD: r.s, ratio: r.dd / engine.rules.t),
    );

/// 장부에서 마지막으로 확정된 날(잠정 행 제외). 확정된 날이 없으면 null.
/// 서버 행은 local_date, 모의 행은 챌린지 시작일 + (D − 1).
DateTime? lastFinalDate(List<LedgerRow>? ledger, DateTime start) {
  DateTime? last;
  for (final r in ledger ?? const <LedgerRow>[]) {
    if (r.provisional) continue;
    final ld = r.localDate;
    final d = ld != null ? DateTime.parse(ld) : DateTime(start.year, start.month, start.day + r.d - 1);
    if (last == null || d.isAfter(last)) last = d;
  }
  return last;
}

/// 장부 확정분으로 계산한 주간 피드백(06 P9: 하드코딩 금지)
WeeklyFeedback? weeklyFrom(List<LedgerRow> ledger) {
  final rows = ledger.where((x) => !x.check && !x.provisional).toList();
  if (rows.isEmpty) return null;
  final avg = round1(rows.fold(0.0, (a, x) => a + x.s) / rows.length);
  return WeeklyFeedback(rows.length, avg, rows.where((x) => !x.substituted.contains(MealSlot.dinner)).length / rows.length);
}

/// 업로드 대기열. 서버 모드는 앱 전용 폴더에 저장(앱을 꺼도 유지), 모의 모드는 메모리.
final mealUploaderProvider = Provider<MealUploader>((ref) => MealUploader(
      ref.watch(apiProvider),
      prepare: preparePhoto,
      store: AppConfig.hasSupabase
          ? FilePendingStore(() async => Directory('${(await getApplicationSupportDirectory()).path}/upload_queue'))
          : MemoryPendingStore(),
      shareStore: ref.watch(sharePhotoStoreProvider),
      currentUser: () => ref.read(authServiceProvider).userId,
    ));

/// 로그아웃·계정 삭제 때 이 기기에 남은 사용자 자료를 지운다: 업로드 대기 사진, 공유용 사진, 서버 사진 캐시, 오늘 끼니 목록.
/// 남겨 두면 같은 폰에서 다음에 로그인한 사용자의 계정으로 대기 사진이 올라가고, 이전 사용자의 끼니가 보인다.
class LocalUserData {
  LocalUserData(this._ref);
  final Ref _ref;

  Future<void> clear() async {
    try {
      await _ref.read(mealUploaderProvider).clear();
    } catch (_) {}
    try {
      await _ref.read(sharePhotoStoreProvider).clear();
    } catch (_) {}
    _ref.read(serverPhotoCacheProvider).clear();
    _ref.invalidate(mealsProvider);
  }
}

final localUserDataProvider = Provider<LocalUserData>((ref) => LocalUserData(ref));

/// 공유 카드용 사진 7일 보관(서버 모드는 앱 전용 폴더, 모의 모드는 메모리)
final sharePhotoStoreProvider = Provider<SharePhotoStore>((ref) => AppConfig.hasSupabase
    ? FileSharePhotoStore(() async => Directory('${(await getApplicationSupportDirectory()).path}/share_photos'))
    : MemorySharePhotoStore());

/// 홈 끼니 카드 썸네일: 이 폰에 보관된 사진(서버 끼니 id 기준, 없으면 null → 아이콘 썸네일)
final mealPhotoProvider = FutureProvider.autoDispose.family<Uint8List?, String>((ref, serverId) async {
  try {
    return await ref.watch(sharePhotoStoreProvider).get(serverId);
  } catch (_) {
    return null; // 보관 사진을 못 읽어도 카드는 아이콘으로 보인다
  }
});

/// 서버에 있는 내 끼니 사진(Edge photo-url)의 세션 메모리 캐시. 모의 모드는 서버에 묻지 않는다.
final serverPhotoCacheProvider = Provider<ServerPhotoCache>((ref) {
  final api = ref.watch(apiProvider);
  return ServerPhotoCache(api.isRemote ? api.fetchMealPhoto : (_) async => null);
});

/// 서버 끼니 id 의 서버 사본(세션 메모리 캐시에서). 이 폰에 보관본이 없고 사진이 있는 끼니만 읽는다([watchMealPhoto]).
final serverMealPhotoProvider = FutureProvider.autoDispose.family<Uint8List?, String>(
    (ref, serverId) => ref.watch(serverPhotoCacheProvider).get(serverId));

/// 끼니 사진: 이 폰의 공유용 보관본, 없으면(사진이 있는 서버 끼니) 서버 사본. 없거나 읽는 중이면 null.
/// 사진 없이 기록한 끼니(photoless, 서버 photo_id 없음)는 서버에 묻지 않는다.
Uint8List? watchMealPhoto(WidgetRef ref, MealRecord m) {
  final id = m.serverId;
  if (id == null) return null;
  final local = ref.watch(mealPhotoProvider(id));
  if (!local.hasValue) return null; // 보관본을 읽는 중
  final bytes = local.value;
  if (bytes != null || m.photoless) return bytes;
  return ref.watch(serverMealPhotoProvider(id)).value;
}

/// [watchMealPhoto] 를 한 번 읽는 판(P7 사진 칸)
Future<Uint8List?> readMealPhoto(WidgetRef ref, MealRecord m) async {
  final id = m.serverId;
  if (id == null) return null;
  Uint8List? bytes;
  try {
    bytes = await ref.read(sharePhotoStoreProvider).get(id);
  } catch (_) {}
  if (bytes != null || m.photoless) return bytes;
  return ref.read(serverPhotoCacheProvider).get(id);
}

/// 폰 기본 공유 창
final mealSharerProvider = Provider<MealSharer>((ref) => const SystemMealSharer());

/// 지금 시각(테스트에서 바꿔 끼운다). 화면의 시각 조건(예: 21시 이후 안내)에 쓴다.
final clockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

String todayKst() => kstDateString(toKstWall(DateTime.now()));

/// 서버 오류를 화면 문구로(수치심 없는 카피, 06 §6)
String apiErrorText(Object e) {
  if (e is ApiException) {
    switch (e.status) {
      case 0:
        // 자동으로 다시 보내는 것은 사진 업로드 대기열뿐이다 — 여기서는 약속하지 않는다
        return '연결이 불안정해요. 연결을 확인하고 다시 해 주세요';
      case 412:
        return '다른 기기에서 먼저 바뀌었어요. 새로 불러온 뒤 다시 확정해 주세요';
      case 429:
        return e.message.isNotEmpty ? e.message : '잠시 뒤에 다시 해 주세요';
      default:
        return e.message.isNotEmpty ? e.message : '요청을 처리하지 못했어요';
    }
  }
  return '요청을 처리하지 못했어요';
}

final healthSourceProvider = Provider<HealthSource>((_) => createHealthSource());

final scoreSimulatorProvider = Provider<ScoreSimulator>((_) {
  if (AppConfig.hasSupabase) {
    try {
      return SupabaseScoreSimulator(Supabase.instance.client, challengeId: () => curChallengeId);
    } catch (_) {
      // Supabase.initialize 전이면 로컬 계산
    }
  }
  return const LocalScoreSimulator();
});

/// 챌린지 생명주기(03 §7). 서버 모드는 challenges.status 에서, 모의 모드는 진행 중(검수 화면에서 바꿀 수 있음).
enum ChallengePhase { recruiting, active, closing, published }

ChallengePhase phaseOfStatus(String status) => switch (status) {
      'draft' || 'recruiting' => ChallengePhase.recruiting,
      'closing' => ChallengePhase.closing,
      'published' || 'archived' => ChallengePhase.published,
      _ => ChallengePhase.active, // checking · running (cancelled 은 참가자에게 보이지 않음)
    };

/// 로그인 상태 변화(로그인·로그아웃마다 세션을 다시 읽는다)
final authChangesProvider = StreamProvider<bool>((ref) => ref.watch(authServiceProvider).changes);

/// 참가 중인 챌린지 세션 목록(최근 참가 순). 서버 모드는 my_challenges + challenge_session, 모의 모드는 월간 + 운영자 2개.
class SessionsNotifier extends AsyncNotifier<List<ChallengeSession>> {
  @override
  Future<List<ChallengeSession>> build() async {
    ref.watch(authChangesProvider);
    final api = ref.watch(apiProvider);
    if (api.isRemote && !ref.read(authServiceProvider).isSignedIn) return const [];
    return api.fetchSessions();
  }

  /// 닉네임을 바꾼 뒤(D81): 다시 읽지 않고 모든 세션의 내 닉네임만 바꾼다. 서버도 진행 중 챌린지의 참가 행을 모두 바꿨다.
  void renameMe(String nickname) {
    final list = state.value;
    if (list == null) {
      ref.invalidateSelf(); // 아직 못 읽었으면(읽는 중·오류) 서버 값을 새로 읽는다
      return;
    }
    state = AsyncData([for (final s in list) s.withNickname(nickname)]);
  }
}

final sessionsProvider = AsyncNotifierProvider<SessionsNotifier, List<ChallengeSession>>(SessionsNotifier.new);

/// 지금 보고 있는 챌린지(null = 가장 최근 참가)
class SelectedChallengeNotifier extends Notifier<String?> {
  @override
  String? build() => null;
  void select(String? challengeId) => state = challengeId;
}

final selectedChallengeProvider = NotifierProvider<SelectedChallengeNotifier, String?>(SelectedChallengeNotifier.new);

/// 현재(선택한) 챌린지 세션. 값을 정하면 [applySession] 으로 curChallenge·curMe·engine 접근자를 바꾼다.
final sessionProvider = FutureProvider<ChallengeSession?>((ref) async {
  final list = await ref.watch(sessionsProvider.future);
  final id = ref.watch(selectedChallengeProvider);
  final s = list.where((x) => x.challengeId == id).firstOrNull ?? list.firstOrNull;
  if (s == null) {
    resetSession();
    return null;
  }
  applySession(s);
  return s;
});

/// 코드 없이 참가할 수 있는 월간 챌린지(홈 카드·P1)
final openChallengesProvider = FutureProvider<List<OpenChallenge>>((ref) async {
  ref.watch(sessionsProvider);
  final api = ref.watch(apiProvider);
  if (api.isRemote && !ref.read(authServiceProvider).isSignedIn) return const [];
  return api.fetchOpenChallenges();
});

/// 참가·나가기. 성공하면 목록을 다시 읽고 선택을 맞춘다. 성공 null, 아니면 안내 문구.
class ChallengesActions {
  ChallengesActions(this._ref);
  final Ref _ref;

  Future<String?> join(JoinRequest req) async {
    try {
      final r = await _ref.read(apiProvider).joinChallenge(req);
      _ref.invalidate(sessionsProvider);
      _ref.read(selectedChallengeProvider.notifier).select(r.challengeId);
      return null;
    } catch (e) {
      return apiErrorText(e);
    }
  }

  /// 닉네임 바꾸기(D81). 성공하면 세션(홈·순위·설정이 읽는 내 닉네임)을 바로 바꾼다. 성공 null, 아니면 서버 문구.
  Future<String?> setNickname(String nickname) async {
    try {
      final saved = await _ref.read(apiProvider).setNickname(nickname.trim());
      _ref.read(sessionsProvider.notifier).renameMe(saved);
      return null;
    } catch (e) {
      return apiErrorText(e);
    }
  }

  Future<String?> leave(String challengeId) async {
    try {
      await _ref.read(apiProvider).leaveChallenge(challengeId);
      _ref.invalidate(sessionsProvider);
      _ref.read(selectedChallengeProvider.notifier).select(null);
      return null;
    } catch (e) {
      return apiErrorText(e);
    }
  }
}

final challengesActionsProvider = Provider<ChallengesActions>((ref) => ChallengesActions(ref));

class PhaseNotifier extends Notifier<ChallengePhase> {
  @override
  ChallengePhase build() {
    final s = ref.watch(sessionProvider).value;
    return s == null ? ChallengePhase.active : phaseOfStatus(s.status);
  }
  void set(ChallengePhase p) => state = p;
}

final phaseProvider = NotifierProvider<PhaseNotifier, ChallengePhase>(PhaseNotifier.new);

/// 종료(archived)된 챌린지: 결과 화면은 발표(published)와 같지만 이의 기간이 끝나 열람만 할 수 있다(06 '종료된 챌린지 · 열람만 가능해요')
final archivedProvider = Provider<bool>((ref) => ref.watch(sessionProvider).value?.status == 'archived');

// ---------- 활동 ----------
class ActivityNotifier extends Notifier<TodayActivity> {
  /// 지금 값이 누구의 걸음인지(로그인 사용자). 바뀌면 비운다.
  String? _userId;

  /// 서버 모드는 '아직 못 읽음'으로 시작한다(프로토타입 9,000보를 보이거나 점수에 쓰지 않게). 모의 모드는 프로토타입 활동.
  TodayActivity get _startValue => ref.read(apiProvider).isRemote ? noTodayActivity : mockTodayActivity;

  @override
  TodayActivity build() {
    _userId = ref.read(authServiceProvider).userId;
    // 로그아웃·계정 전환: 이전 계정의 걸음을 남기지 않는다
    ref.listen(authChangesProvider, (_, _) {
      final uid = ref.read(authServiceProvider).userId;
      if (uid == _userId) return;
      _userId = uid;
      state = _startValue;
    });
    return _startValue;
  }

  void set(TodayActivity a) => state = a;

  /// 3일 재조회(앱 실행·포그라운드 복귀·당겨서 새로고침·N-02 동기화 리마인드). 모의 원천은 덮어쓰지 않는다.
  /// 서버에 올렸으면 true. 못 읽으면(권한 없음·Health Connect 없음·읽은 날 없음) 서버 모드는 '못 읽음'으로 둔다
  /// (어제 읽은 값이 오늘 걸음으로 남지 않게).
  Future<bool> refresh() async {
    final src = ref.read(healthSourceProvider);
    if (src is MockHealthSource) return false;
    final who = _userId;
    List<HealthDay> days;
    try {
      days = await src.fetchDays();
    } catch (_) {
      days = const [];
    }
    if (!ref.mounted || who != _userId) return false; // 그새 로그아웃·계정 전환
    if (days.isEmpty) {
      if (ref.read(apiProvider).isRemote) state = noTodayActivity;
      return false;
    }
    // 서버 업로드(05 API #6): 보내지 못해도 화면 값은 갱신하고 다음 새로고침 때 다시 보낸다
    var synced = false;
    try {
      await ref.read(apiProvider).syncActivity(buildSyncBatch(days));
      synced = true;
    } on ApiException catch (_) {}
    if (!ref.mounted || who != _userId) return synced;
    // 오늘을 못 읽었으면(지난 날만 읽힘) 지난 날 값을 오늘 걸음으로 보이지 않는다
    final d = days.where((x) => x.localDate == todayKst()).firstOrNull;
    if (d == null) {
      if (ref.read(apiProvider).isRemote) state = noTodayActivity;
      return synced;
    }
    final wall = toKstWall(DateTime.now());
    String two(int n) => n.toString().padLeft(2, '0');
    state = TodayActivity(
      stepsTotal: d.stepsVerified,
      stepsRecorded: d.stepsTotal,
      stepsManual: d.stepsManual ?? 0,
      floors: d.floors,
      sessions: [
        for (final s in d.sessions)
          SessionInput(
            type: switch (s.type) {
              'running' => SessionType.running,
              'stair' => SessionType.stair,
              _ => SessionType.walking,
            },
            minutes: s.end.difference(s.start).inSeconds / 60,
            distanceM: s.distanceM,
            stepsInRange: s.stepsInRange,
            manual: s.method == RecordMethod.manual,
          ),
      ],
      platformActiveKcal: d.platformActiveKcal,
      hasManualSource: d.hasManualSource,
      source: todaySourceLabel(d, platform: src.platformLabel),
      syncTime: '${two(wall.hour)}:${two(wall.minute)}',
    );
    return synced;
  }
}

final activityProvider = NotifierProvider<ActivityNotifier, TodayActivity>(ActivityNotifier.new);

/// 오늘 걸음의 출처 이름(D77): 수동 입력이 아닌 출처 중 걸음이 가장 많은 것의 앱 이름, 모르면 플랫폼 이름
String todaySourceLabel(HealthDay d, {required String platform}) {
  HealthOrigin? best;
  for (final o in d.sources) {
    if (o.method == RecordMethod.manual || o.origin == 'manual') continue;
    if (best == null || (o.steps ?? 0) > (best.steps ?? 0)) best = o;
  }
  return sourceLabelFor(best?.origin, platform: platform);
}

// ---------- 끼니 ----------
/// 이번 주(오늘 전 날짜) 인정된 건너뜀 수. 오늘 건너뜀은 오늘 끼니 목록으로 따로 센다.
/// 서버 모드는 내 장부의 건너뜀 끼니로 센다([skipsUsedThisWeek]). 장부를 아직 못 읽었거나 못 읽으면 0 에서 시작하고,
/// 한도를 넘었는지는 건너뜀 응답(over_limit)이 알려 준다. 모의 모드는 프로토타입 시나리오(이번 주 1회 사용, 남은 2회).
class SkipsNotifier extends Notifier<int> {
  @override
  int build() {
    if (!ref.read(apiProvider).isRemote) return 1;
    // 서버가 세션에 준 값(점수 계산과 같은 skips_used_before)이 있으면 그대로. 이전 서버는 장부로 센다
    final fromServer = ref.watch(sessionProvider).value?.skipsUsedThisWeek;
    if (fromServer != null) return fromServer;
    final rows = ref.watch(ledgerProvider).value;
    return rows == null ? 0 : skipsUsedThisWeek(rows, today: curChallenge.today, rules: engine.rules);
  }

  void set(int v) => state = v;
}

/// 서버 skips_used_before 와 같은 규칙(D3): 같은 주(월~일, KST)에서 [today] 전 날짜의 건너뜀(간식 제외)을
/// 하루 최대 skip_per_day 까지 세고, 합은 skip_per_week 를 넘지 않는다. 날짜가 없는 행(모의 장부)은 건너뛴다.
int skipsUsedThisWeek(Iterable<LedgerRow> rows, {required DateTime today, required EngineRules rules}) {
  final day = DateTime(today.year, today.month, today.day);
  final monday = day.subtract(Duration(days: day.weekday - DateTime.monday));
  var used = 0;
  for (final r in rows) {
    final d = DateTime.tryParse(r.localDate ?? '');
    if (d == null || d.isBefore(monday) || !d.isBefore(day)) continue;
    final n = r.meals.where((m) => m.status == MealStatus.skipped && m.slot != MealSlot.snack).length;
    used += min(n, rules.skipPerDay);
  }
  return min(used, rules.skipPerWeek);
}

final skipsUsedProvider = NotifierProvider<SkipsNotifier, int>(SkipsNotifier.new);

/// 오늘 끼니 목록. 한 슬롯에 끼니가 여러 개일 수 있고(촬영 시각 순), 기록이 없는 슬롯은 행이 없다.
/// 끼니 하나는 [MealRecord.key](이 폰의 로컬 키 또는 서버 id)로 가리킨다. 확정·건너뜀·지우기·분석 갱신은 모두 그 끼니만 바꾼다.
class MealsNotifier extends Notifier<List<MealRecord>> {
  MealsNotifier([List<MealRecord>? initial]) : _initial = initial;
  final List<MealRecord>? _initial;

  /// 마지막 [capture] 로 서버 끼니가 만들어진 슬롯(고른 끼니, D58). 대기열로 갔거나 오류면 null.
  MealSlot? lastCapturedSlot;

  /// 마지막 [capture] 가 더한 끼니의 키(오류로 빠졌으면 null). '지금 확정'은 이 끼니의 P7 을 열어 분석을 기다린다.
  String? lastCapturedKey;

  /// 지금 목록이 누구의 끼니인지(로그인 사용자). 바뀌면 비운다.
  String? _userId;

  @override
  List<MealRecord> build() {
    _userId = ref.read(authServiceProvider).userId;
    // 로그아웃·계정 전환: 이전 계정의 끼니를 남기지 않는다(새 계정은 loadToday 로 채운다)
    ref.listen(authChangesProvider, (_, _) {
      final uid = ref.read(authServiceProvider).userId;
      if (uid == _userId) return;
      _userId = uid;
      lastCapturedKey = null;
      lastCapturedSlot = null;
      state = ref.read(apiProvider).isRemote ? const [] : _keyed(buildTodayMeals());
    });
    if (_initial != null) return _keyed(_initial);
    // 서버 연결 시 빈 목록으로 시작하고 loadToday() 로 채운다. 모의 모드는 프로토타입 시드.
    if (ref.read(apiProvider).isRemote) return const [];
    return _keyed(buildTodayMeals());
  }

  /// 빈 칸 표시용 행(status empty)은 버리고, 키가 없는 끼니에 키를 붙인다.
  /// 서버 끼니는 서버 id, 모의 시드는 'mock-<슬롯>'(같은 슬롯 둘째부터 'mock-<슬롯>-2' …).
  static List<MealRecord> _keyed(List<MealRecord> meals) {
    final seen = <MealSlot, int>{};
    String seedKey(MealSlot s) {
      final n = seen[s] = (seen[s] ?? 0) + 1;
      return n == 1 ? 'mock-${s.name}' : 'mock-${s.name}-$n';
    }

    return [
      for (final m in meals)
        if (m.status != MealStatus.empty) m.localKey != null ? m : m.copyWith(localKey: m.serverId ?? seedKey(m.slot)),
    ];
  }

  static String _newKey() => 'local-${newUuidV4()}';

  /// 연결 오류로 끝난 요청의 멱등 키(요청 내용 → 키). 같은 내용으로 다시 보내면 같은 키를 써서,
  /// 응답만 잃은 경우(서버는 처리함) 서버가 처음 결과를 돌려주게 한다. 성공·다른 오류면 지운다.
  /// 내용이 다르면 새 키(같은 키에 다른 본문은 서버가 409 로 거절).
  final _retryKeys = <String, String>{};

  String _idemKey(String request) => _retryKeys[request] ??= newUuidV4();

  void _settleKey(String request, Object? error) {
    if (error is ApiException && error.status == 0) return; // 같은 내용으로 다시 보낼 때 그대로
    _retryKeys.remove(request);
  }

  /// 확정·직접 입력이 안 됐을 때 문구: 연결 오류는 다시 보내 주지 않으니 다시 확정하라고 알린다
  static String _confirmErrorText(Object e) =>
      e is ApiException && e.status == 0 ? '연결이 불안정해 확정하지 못했어요. 연결을 확인하고 다시 확정해 주세요' : apiErrorText(e);

  /// [key](로컬 키 또는 서버 id)의 끼니. 없으면 null.
  MealRecord? byKey(String key) => state.where((m) => m.matches(key)).firstOrNull;

  /// [slot] 의 끼니(촬영 시각 순)
  List<MealRecord> inSlot(MealSlot slot) => mealsIn(state, slot);

  /// [slot] 에서 확정을 기다리는 끼니 중 가장 이른 것(N-02 확정 대기 알림이 여는 끼니). 없으면 null.
  MealRecord? earliestUnconfirmedIn(MealSlot slot) =>
      inSlot(slot).where((m) => m.status == MealStatus.captured || m.status == MealStatus.draft || m.status == MealStatus.failed).firstOrNull;

  void _put(MealRecord m) => state = [for (final x in state) x.localKey == m.localKey ? m : x];
  void _add(MealRecord m) => state = [...state, m];
  void _drop(String localKey) => state = [for (final x in state) if (x.localKey != localKey) x];

  void reset(List<MealRecord> meals) => state = _keyed(meals);

  /// 오늘(KST) 본인 끼니를 서버에서 읽어 모두 반영(촬영 시각 순). 아직 서버에 없는 이 폰의 촬영(업로드 중·대기)은 남긴다.
  Future<String?> loadToday() async {
    final api = ref.read(apiProvider);
    if (!api.isRemote) return null;
    try {
      final rows = await api.fetchMealsOn(todayKst());
      if (!ref.mounted) return null;
      final knownKeys = {for (final m in state) if (m.serverId != null) m.serverId!: m.localKey};
      final next = mealRecordsFromServer(rows, knownKeys: knownKeys);
      next.addAll(state.where((m) => m.serverId == null && m.status == MealStatus.captured));
      state = next;
      for (final r in next) {
        if (r.status == MealStatus.captured && !r.noAnalysis && r.serverId != null) _pollDraft(r.serverId!);
      }
      return null;
    } catch (e) {
      return apiErrorText(e);
    }
  }

  /// 확정(P7). [key] 의 끼니를 확정하고, 그 끼니가 없으면(빈 슬롯·검색으로 기록) [slot] 에 새 끼니로 더한다.
  /// 이미 확정된 끼니를 고치면 corrected(정정). 다른 끼니는 건드리지 않는다.
  /// 화면은 바로 바꾸고(낙관적), 서버 끼니면 meal-confirm(If-Match: version), 사진 없는 확정이면 meal-manual 을 부른다.
  /// 서버가 거절하면 이전 상태로 되돌리고 오류 문구를 돌려준다(성공 시 null).
  Future<String?> confirm(MealSlot slot, List<MealItem> items, double total, {required String? key, double? aiKcal}) async {
    final found = key == null ? null : byKey(key);
    // 사진이 아직 서버에 없는 촬영 끼니는 확정하지 않는다: 직접 입력 끼니가 따로 생기고 대기열이 성공하면 사진 끼니가 하나 더 생긴다
    if (found != null && found.pendingUpload && found.serverId == null && ref.read(apiProvider).isRemote) {
      return uploadPendingText;
    }
    // 목록에 없는 끼니를 확정하면(사진 없이 기록·검색·직접 입력) 사진 없는 새 기록
    final prev = found ?? MealRecord(slot: slot, localKey: key ?? _newKey(), photoless: true);
    final local = prev.localKey!;
    final wasConfirmed = isCountedStatus(prev.status);
    final names = items.where((i) => i.checked).map((i) => i.name).take(2).join(' · ');
    final next = prev.copyWith(
      status: wasConfirmed ? MealStatus.corrected : MealStatus.confirmed,
      kcal: total,
      aiKcal: aiKcal ?? prev.aiKcal,
      items: items,
      title: names.isEmpty ? prev.title : names,
      corrected: wasConfirmed,
      noAnalysis: false,
    );
    found == null ? _add(next) : _put(next);
    final api = ref.read(apiProvider);
    final wire = [for (final it in items) mealItemToWire(it)];
    final date = todayKst();
    final request = prev.serverId != null
        ? 'confirm|${prev.serverId}|${prev.version}|${jsonEncode(wire)}'
        : 'manual|${prev.slot.name}|$date|${jsonEncode(wire)}';
    try {
      final ConfirmResult r;
      if (prev.serverId != null) {
        r = await api.confirmMeal(prev.serverId!, prev.version, wire, idempotencyKey: _idemKey(request));
      } else if (api.isRemote || prev.status == MealStatus.empty || prev.noAnalysis || prev.status == MealStatus.skipped) {
        r = await api.createManualMeal(prev.slot, wire, localDate: date, idempotencyKey: _idemKey(request));
      } else {
        return null; // 모의 시드 끼니(서버 행 없음)
      }
      _settleKey(request, null);
      if (!ref.mounted) return null;
      final cur = byKey(local);
      if (cur != null) _put(cur.copyWith(serverId: r.mealId, version: r.version, kcal: r.confirmedKcal));
      if (api.isRemote) ref.invalidate(ledgerProvider); // 서버가 잠정 점수를 다시 계산함
      return null;
    } catch (e) {
      _settleKey(request, e);
      if (ref.mounted) found == null ? _drop(local) : _put(prev);
      return _confirmErrorText(e);
    }
  }

  /// 건너뜀: 끼니를 채운 기록이 없는 슬롯(비었거나 간식 수준 기록뿐)에 건너뜀 끼니를 더한다. 간식은 건너뛸 수 없다.
  Future<String?> skip(MealSlot slot) async {
    if (slot == MealSlot.snack) return '간식은 건너뛸 수 없어요';
    if (!canSkipSlot(state, slot, snackKcal: engine.rules.snackKcal)) return '이미 기록이 있는 끼니는 건너뛸 수 없어요';
    final rec = MealRecord(slot: slot, status: MealStatus.skipped, localKey: _newKey());
    _add(rec);
    final date = todayKst();
    final request = 'skip|$date|${slot.name}';
    try {
      final api = ref.read(apiProvider);
      final r = await api.skipMeal(date, slot, idempotencyKey: _idemKey(request));
      _settleKey(request, null);
      if (api.isRemote && ref.mounted) ref.invalidate(ledgerProvider);
      if (r.overLimit && ref.mounted) return '이번 주 건너뜀 한도를 넘어 대체값으로 계산돼요';
      return null;
    } catch (e) {
      _settleKey(request, e);
      if (ref.mounted) _drop(rec.localKey!);
      return apiErrorText(e);
    }
  }

  /// 끼니 지우기(P7). 화면에서 먼저 빼고 서버 meal-delete 를 부른다. 서버가 거절하면 제자리에 되돌리고 안내 문구를 돌려준다.
  /// 서버 끼니만 지울 수 있다(서버 id 가 없으면 아무것도 하지 않음).
  Future<String?> delete(String key) async {
    final i = state.indexWhere((m) => m.matches(key));
    if (i < 0) return null;
    final prev = state[i];
    final id = prev.serverId;
    if (id == null) return '아직 서버에 올라가지 않은 기록이에요';
    state = [...state]..removeAt(i);
    final api = ref.read(apiProvider);
    void deleted() {
      if (api.isRemote) ref.invalidate(ledgerProvider); // 서버가 그날 점수를 다시 계산함
      unawaited(_forgetPhoto(id));
    }

    try {
      await api.deleteMeal(id, idempotencyKey: newUuidV4());
      if (ref.mounted) deleted();
      return null;
    } on ApiException catch (e) {
      // 404: 이미 지워진 끼니(첫 응답을 못 받고 다시 누른 경우 등) → 지운 것으로 본다
      if (e.status == 404) {
        if (ref.mounted) deleted();
        return null;
      }
      _restoreAfterDelete(i, prev);
      return e.status == 0 ? '연결이 불안정해요. 잠시 뒤 다시 지워 주세요' : apiErrorText(e);
    } catch (e) {
      _restoreAfterDelete(i, prev);
      return apiErrorText(e);
    }
  }

  /// 서버가 지우기를 거절함: 제자리에 되돌린다. 그새 새로고침이 같은 끼니를 다시 가져왔으면 두 번 넣지 않는다.
  void _restoreAfterDelete(int i, MealRecord prev) {
    if (!ref.mounted) return;
    if (state.any((m) => m.localKey == prev.localKey || m.serverId == prev.serverId)) return;
    state = [...state]..insert(i.clamp(0, state.length), prev);
  }

  Future<void> _forgetPhoto(String mealId) => forgetMealPhoto(ref, mealId);

  /// P6 촬영 직후: 새 끼니를 더한다(같은 슬롯의 다른 끼니는 그대로). 분석 중(captured) → AI 초안(draft).
  /// 국외 AI 미동의면 분석 없이 저장. [photo] 가 있으면 업로드 파이프라인(리사이즈·EXIF 제거·SHA-256 → 서버 끼니 생성)을 탄다.
  /// 서버는 고른 끼니로 저장하지만(D58), 응답 슬롯이 다르면 그 슬롯으로 옮긴다.
  Future<String?> capture(MealSlot slot, String time, {bool aiConsent = true, Uint8List? photo, DateTime? capturedAt}) async {
    lastCapturedSlot = null;
    lastCapturedKey = null;
    // 서버 모드에서 사진 없이는 촬영 끼니를 만들지 않는다: 사진도 서버 끼니도 없는 "분석 중" 줄만 남는다
    if (photo == null && ref.read(apiProvider).isRemote) return '사진을 찍지 못했어요. 카메라가 준비되면 다시 찍어 주세요';
    final key = _newKey();
    lastCapturedKey = key;
    _add(MealRecord(slot: slot, localKey: key, time: time, status: MealStatus.captured, noAnalysis: !aiConsent, pendingUpload: photo != null));
    if (photo == null) {
      if (!aiConsent) return null;
      // 사진 없는 모의 경로(테스트·카메라 없는 환경): 2초 뒤 모의 초안
      Future.delayed(const Duration(seconds: 2), () {
        if (!ref.mounted) return;
        final cur = byKey(key);
        if (cur == null || cur.status != MealStatus.captured || cur.noAnalysis) return;
        final items = mockDraftItems(cur.slot);
        _put(cur.copyWith(status: MealStatus.draft, items: items, aiKcal: mockAiTotal(cur.slot), title: items.map((i) => i.name).take(2).join(' · ')));
      });
      return null;
    }
    try {
      final meal = await ref.read(mealUploaderProvider).submitRaw(photo, capturedAt ?? DateTime.now(), localTag: slot.name, id: key);
      if (!ref.mounted) return null;
      if (meal == null) return '연결이 불안정해요. 연결되면 사진을 다시 보낼게요'; // 재시도 큐(같은 키로 이어서 보냄)
      return _applyCreated(key, meal);
    } catch (e) {
      if (ref.mounted) {
        _drop(key);
        if (lastCapturedKey == key) lastCapturedKey = null;
      }
      return apiErrorText(e);
    }
  }

  /// 업로드로 서버 끼니가 생김: [localKey] 의 끼니에 서버 id 를 채우고 서버가 정한 슬롯으로 옮긴다.
  /// 그 끼니가 목록에 없으면(앱 재시작 뒤 등) 새로 더한다.
  String? _applyCreated(String localKey, CreatedMeal meal) {
    lastCapturedSlot = meal.slot;
    ref.invalidate(mealPhotoProvider(meal.mealId)); // 업로드 직후 보관된 사진을 카드가 다시 읽는다
    // loadToday 가 그새 같은 서버 끼니를 읽어 왔으면 그 행은 빼고 이 촬영 행 하나로 둔다
    state = [for (final x in state) if (x.serverId != meal.mealId || x.localKey == localKey) x];
    final cur = byKey(localKey);
    final next = (cur ?? MealRecord(slot: meal.slot, localKey: localKey)).copyWith(slot: meal.slot, status: MealStatus.captured,
        serverId: meal.mealId, version: 1, noAnalysis: !meal.analyze, lateUpload: meal.lateUpload, pendingUpload: false, items: const [], kcal: 0);
    cur == null ? _add(next) : _put(next);
    if (meal.analyze) _pollDraft(meal.mealId);
    if (!meal.counted) return '이미 확정된 날의 사진이라 기록으로만 남아요';
    if (meal.dupPhoto) return '같은 사진이 이미 있어 확인 중이에요';
    return null;
  }

  /// 분석 완료(N-04)를 기다리는 대신 짧게 확인(최대 약 15초). 푸시가 오면 [refreshMeal] 로도 갱신된다.
  Future<void> _pollDraft(String mealId, {int tries = 10}) async {
    for (var i = 0; i < tries; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      if (!ref.mounted) return;
      if (await refreshMeal(mealId)) return;
    }
  }

  /// 분석 완료 푸시(N-04): 그 끼니가 지금 목록에 있으면 다시 읽고, 없으면(앱이 꺼져 있었음) 오늘 끼니를 통째로 읽는다.
  /// 반영된 끼니의 슬롯을 돌려준다(못 찾으면 [hint], 그것도 없으면 null).
  Future<MealSlot?> applyAnalysisPush(String mealId, {MealSlot? hint}) async {
    var slot = byKey(mealId)?.slot;
    if (slot == null) {
      await loadToday();
      if (!ref.mounted) return null;
      slot = byKey(mealId)?.slot;
      return slot ?? hint;
    }
    await refreshMeal(mealId);
    return slot;
  }

  /// 서버 끼니 [mealId] 를 다시 읽어 초안·분석 불가 상태를 그 끼니에만 반영. 분석이 끝났으면 true.
  Future<bool> refreshMeal(String mealId) async {
    final ServerMeal? m;
    try {
      m = await ref.read(apiProvider).fetchMeal(mealId);
    } on ApiException {
      return false;
    }
    if (m == null || !ref.mounted) return false;
    final cur = byKey(mealId);
    if (cur == null) return true; // 그새 지워짐
    if (m.status == MealStatus.draft) {
      final items = [for (var i = 0; i < m.items.length; i++) mealItemFromServer(m.items[i], i)];
      _put(cur.copyWith(status: MealStatus.draft, items: items, aiKcal: m.aiKcal, version: m.version,
          title: items.map((i) => i.name).take(2).join(' · ')));
      return true;
    }
    if (m.status == MealStatus.failed) {
      _put(cur.copyWith(status: MealStatus.failed, version: m.version, noAnalysis: true));
      return true;
    }
    return m.status != MealStatus.captured;
  }

  /// 저장된 업로드 대기열을 불러와 대기 중인 사진마다 "업로드 대기" 끼니를 더한다(앱 재시작 뒤).
  /// 대기열 작업 id 가 그 끼니의 로컬 키라 이미 목록에 있으면 다시 더하지 않는다.
  Future<int> restorePendingUploads() async {
    final jobs = await ref.read(mealUploaderProvider).restore();
    if (!ref.mounted) return 0;
    for (final job in jobs) {
      final slot = MealSlot.values.where((s) => s.name == job.localTag).firstOrNull;
      if (slot == null || byKey(job.id) != null) continue;
      final k = job.photo.capturedAt.toUtc().add(const Duration(hours: 9));
      String two(int v) => v.toString().padLeft(2, '0');
      _add(MealRecord(slot: slot, localKey: job.id, status: MealStatus.captured, pendingUpload: true, time: '${two(k.hour)}:${two(k.minute)}'));
    }
    return jobs.length;
  }

  /// 업로드 대기열 재시도(앱 시작·복귀·당겨서 새로고침). [force] 는 재시도 상한을 넘은 것도 다시 보낸다.
  Future<int> retryPendingUploads({bool force = false}) async {
    final uploader = ref.read(mealUploaderProvider);
    final done = await uploader.retryPending(force: force);
    if (!ref.mounted) return 0;
    for (final (_, meal, jobId) in done) {
      _applyCreated(jobId, meal);
    }
    if (done.isNotEmpty && ref.read(apiProvider).isRemote) ref.invalidate(ledgerProvider);
    return uploader.pending.length;
  }
}

/// 업로드 대기 끼니를 확정하려 할 때의 안내(P7 대기 화면과 같은 말)
const uploadPendingText = '사진을 아직 올리지 못했어요. 올라가고 분석이 끝나면 확정할 수 있어요';

final mealsProvider = NotifierProvider<MealsNotifier, List<MealRecord>>(MealsNotifier.new);

/// 서버 끼니 → 화면 끼니(촬영 시각 순, 같으면 서버 순서 그대로). 슬롯이 없는 행은 뺀다.
/// [knownKeys] 는 서버 id → 이 폰의 로컬 키(촬영으로 만든 끼니는 그 키를 유지한다).
List<MealRecord> mealRecordsFromServer(List<ServerMeal> rows, {Map<String, String?> knownKeys = const {}}) {
  final order = [for (var i = 0; i < rows.length; i++) (i, rows[i])]..sort((a, b) {
      final ta = a.$2.capturedAt, tb = b.$2.capturedAt;
      final c = ta == null || tb == null ? 0 : ta.compareTo(tb);
      return c != 0 ? c : a.$1.compareTo(b.$1);
    });
  String two(int v) => v.toString().padLeft(2, '0');
  final next = <MealRecord>[];
  for (final (_, m) in order) {
    final slot = m.slot;
    if (slot == null) continue;
    final items = [for (var i = 0; i < m.items.length; i++) mealItemFromServer(m.items[i], i)];
    final t = m.capturedAt == null ? null : toKstWall(m.capturedAt!);
    next.add(MealRecord(
      slot: slot,
      status: m.status,
      kcal: m.confirmedKcal ?? 0,
      aiKcal: m.aiKcal,
      items: items,
      title: items.map((i) => i.name).take(2).join(' · '),
      time: t == null ? '' : '${two(t.hour)}:${two(t.minute)}',
      serverId: m.id,
      localKey: knownKeys[m.id] ?? m.id,
      version: m.version,
      noAnalysis: m.engine == 'none',
      lateUpload: m.lateUpload,
      corrected: m.status == MealStatus.corrected,
      photoless: m.hasPhoto == false,
    ));
  }
  return next;
}

/// 지운 끼니의 공유용 사진(이 폰 7일 보관본)과 서버 사본(메모리)도 지운다
Future<void> forgetMealPhoto(Ref ref, String mealId) async {
  // 서버 사본(메모리)은 잊기만 한다: 그 끼니 줄은 이미 목록에서 빠졌다(다시 읽게 invalidate 하면 지운 끼니를 또 묻는다)
  ref.read(serverPhotoCacheProvider).forget(mealId);
  try {
    await ref.read(sharePhotoStoreProvider).remove(mealId);
  } catch (_) {}
  if (ref.mounted) ref.invalidate(mealPhotoProvider(mealId));
}

// ---------- 오늘 계산(엔진) ----------
final todayResultProvider = Provider<SimulateResult>((ref) {
  final meals = ref.watch(mealsProvider);
  final act = ref.watch(activityProvider);
  final skips = ref.watch(skipsUsedProvider);
  ref.watch(sessionProvider); // 규칙·잠긴 BMR 이 바뀌면 다시 계산
  // 빈 칸 대체값 = max(M_p, 전날 같은 칸 등록 kcal)(D61). 어제 장부 행을 아직 못 읽었으면 M_p 그대로.
  final yesterday = ref.watch(ledgerProvider).value?.where((r) => r.d == curChallenge.dayIndex - 1).firstOrNull;
  return engine.simulate(SimulateInput(
    bmr: curMe.bmr, // 서버가 잠근 BMR(시작 후 프로필 변경 없음)
    weightKg: curMe.weightKg,
    stepsTotal: act.stepsTotal,
    sessions: act.sessions,
    floors: act.floors,
    meals: [for (final m in meals) m.toInput()],
    skipsUsedThisWeek: skips,
    prevSlots: yesterday == null ? const {} : prevSlotKcal(yesterday.meals),
  ));
});

// ---------- 날짜 선택(1~8, 8=오늘) ----------
class DayNotifier extends Notifier<int> {
  /// 선택한 챌린지(또는 그 챌린지의 오늘)가 바뀌면 그 챌린지의 오늘로 돌아간다.
  /// 같은 챌린지를 다시 읽는 것(참가·판정 푸시)으로는 고른 날짜를 바꾸지 않는다.
  @override
  int build() {
    ref.watch(sessionProvider.select((s) => (s.value?.challengeId, s.value?.challenge.dayIndex)));
    return curChallenge.dayIndex;
  }

  void set(int d) => state = d.clamp(firstSelectableDay, curChallenge.dayIndex);
}

/// 고를 수 있는 첫 날(1~). 참가자의 점검 시작일 이전은 기록이 없으므로 고르지 않는다.
int get firstSelectableDay {
  final cs = currentSession.checkStart;
  if (cs == null) return 1;
  final s = curChallenge.start;
  final days = DateTime(cs.year, cs.month, cs.day).difference(DateTime(s.year, s.month, s.day)).inDays;
  return max(1, days + 1);
}

/// 내 누적에 처음 반영되는 날(점검 시작 + check_days). 서버가 점검 시작일을 주지 않으면 null
DateTime? get firstCountedDay {
  final cs = currentSession.checkStart;
  return cs == null ? null : DateTime(cs.year, cs.month, cs.day + engine.rules.checkDays);
}

/// 오늘이 내 점검 기간인지(오늘 < 점검 시작 + check_days). 홈 누적 줄·순위 누적 탭이 같이 쓴다
bool get inCheckPeriod {
  final first = firstCountedDay;
  final t = curChallenge.today;
  return first != null && DateTime(t.year, t.month, t.day).isBefore(first);
}

final selectedDayProvider = NotifierProvider<DayNotifier, int>(DayNotifier.new);

// ---------- 포그라운드 복귀·새로고침 ----------
/// 앱으로 돌아올 때(05 §5 "앱 실행·포그라운드 복귀·새로고침 시 3일 재조회") 걸음·오늘 끼니·장부·순위를 다시 읽는다.
/// KST 날짜가 바뀌었으면 세션(today·dayIndex·주간 건너뜀)도 다시 읽는다 — 그대로 두면 어제 끼니·어제 걸음이 오늘로 보인다.
class ForegroundRefresher {
  ForegroundRefresher(this.ref, {String Function()? today}) : _today = today ?? todayKst {
    _day = _today();
  }

  final Ref ref;
  final String Function() _today;
  late String _day;
  Future<void>? _running;

  /// 겹쳐 부르면(복귀 직후 당겨서 새로고침 등) 진행 중인 것을 기다린다.
  Future<void> run({bool forceUploads = false}) => _running ??= _run(forceUploads).whenComplete(() => _running = null);

  Future<void> _run(bool forceUploads) async {
    final today = _today();
    if (today != _day) {
      _day = today;
      ref.invalidate(sessionsProvider);
    }
    final meals = ref.read(mealsProvider.notifier);
    await Future.wait([ref.read(activityProvider.notifier).refresh(), meals.retryPendingUploads(force: forceUploads)]);
    await meals.loadToday();
    ref.invalidate(ledgerProvider);
    ref.invalidate(leaderboardProvider);
  }
}

final foregroundRefreshProvider = Provider<ForegroundRefresher>((ref) => ForegroundRefresher(ref));

// ---------- 응원(하루 1회) ----------
/// 오늘 응원한 대상(participant_id, 모의 행은 닉네임). 보내는 사람 기준 하루 1회(cheers UNIQUE(from, local_date)).
class HeartNotifier extends Notifier<String?> {
  int _gen = 0;

  /// 응원은 챌린지마다 하루 1회: 선택한 챌린지가 바뀌면 비우고 그 챌린지에서 오늘 보낸 응원을 읽는다.
  @override
  String? build() {
    final id = ref.watch(sessionProvider.select((s) => s.value?.challengeId));
    final gen = ++_gen;
    if (id != null) Future.microtask(() => _load(gen));
    return null;
  }

  /// 서버에서 오늘 보낸 응원을 읽어 온다(앱 재실행·다른 기기)
  Future<void> _load(int gen) async {
    if (!ref.mounted || gen != _gen) return;
    try {
      final to = await ref.read(apiProvider).cheeredToday();
      // 그새 다른 챌린지로 바뀌었으면 버린다
      if (ref.mounted && gen == _gen && to != null) state = to;
    } on ApiException {
      // 표시용 — 못 읽으면 보낼 때 서버가 409 로 막는다
    }
  }

  /// 응원 보내기. 성공 null, 아니면 안내 문구. 모의 행(participant_id 없음)은 화면 안에서만.
  Future<String?> send(LeaderRow row) async {
    if (state != null) return '내일 다시 응원할 수 있어요';
    final key = row.participantId ?? row.name;
    state = key; // 화면 먼저
    if (row.participantId == null) return null;
    try {
      await ref.read(apiProvider).sendCheer(row.participantId!);
      return null;
    } on ApiException catch (e) {
      if (e.status == 409) return '내일 다시 응원할 수 있어요'; // 다른 기기에서 이미 보냄 → 표시는 유지
      if (ref.mounted) state = null;
      return apiErrorText(e);
    }
  }
}

/// 내 검토(사유·SLA·판정 문장·소명). 서버 모드 P10 검토 카드·판정 배너.
final myReviewsProvider = FutureProvider<List<MyReview>>((ref) async {
  ref.watch(sessionProvider);
  return ref.watch(apiProvider).fetchMyReviews();
});

final heartedTodayProvider = NotifierProvider<HeartNotifier, String?>(HeartNotifier.new);

/// 첫 촬영 뒤 알림 프리퍼미션 카드를 이미 보여줬는지
class NotifAskNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void done() => state = true;
}

final notifAskedProvider = NotifierProvider<NotifAskNotifier, bool>(NotifAskNotifier.new);

/// 설정 화면 토글(서버 my_settings, D75). 로그인 사용자가 바뀌면 다시 읽는다. 못 읽으면 기본값으로 그린다.
class MySettingsNotifier extends AsyncNotifier<MySettings> {
  @override
  Future<MySettings> build() {
    ref.watch(authChangesProvider);
    return ref.watch(apiProvider).fetchSettings();
  }

  /// 토글 하나 바꾸기: 화면 먼저 바꾸고 서버에 저장한다. 저장하지 못하면 되돌리고 안내 문구, 성공하면 null.
  Future<String?> change(SettingKey key, bool value) async {
    final prev = state.value ?? const MySettings();
    state = AsyncData(prev.withValue(key, value));
    try {
      final saved = await ref.read(apiProvider).updateSettings(prev.withValue(key, value), keys: {key});
      if (ref.mounted) state = AsyncData(saved);
      return null;
    } catch (e) {
      if (ref.mounted) state = AsyncData(prev);
      return apiErrorText(e);
    }
  }
}

final mySettingsProvider = AsyncNotifierProvider<MySettingsNotifier, MySettings>(MySettingsNotifier.new);

/// 국외 AI 분석 동의(P3 선택, P12 철회·재동의). 서버 동의 기록(my_settings.ai_consent)을 따른다.
/// 아직 못 읽었으면 켬으로 본다(서버가 끼니마다 동의를 다시 확인해 분석 여부를 정한다).
class AiConsentNotifier extends Notifier<bool> {
  @override
  bool build() => ref.watch(mySettingsProvider).value?.aiConsent ?? true;

  /// 화면 안에서만 바꾼다(P3 참가 직전). 서버 저장은 참가 요청·[MySettingsNotifier.change] 가 한다.
  void set(bool v) => state = v;
}

final aiConsentProvider = NotifierProvider<AiConsentNotifier, bool>(AiConsentNotifier.new);

/// 다음 달 월간 챌린지 자동 참가(profiles.auto_continue, D51)
class AutoContinueNotifier extends AsyncNotifier<bool> {
  @override
  Future<bool> build() {
    ref.watch(authChangesProvider);
    return ref.watch(apiProvider).fetchAutoContinue();
  }

  Future<String?> set(bool on) async {
    final prev = state.value ?? true;
    state = AsyncData(on);
    try {
      await ref.read(apiProvider).setAutoContinue(on);
      return null;
    } catch (e) {
      state = AsyncData(prev);
      return apiErrorText(e);
    }
  }
}

final autoContinueProvider = AsyncNotifierProvider<AutoContinueNotifier, bool>(AutoContinueNotifier.new);

/// P12 "순위에 내 행 보이기" (끄면 내 행만 보인다). 서버 my_settings.leaderboard_visible 을 따른다.
class RankVisibleNotifier extends Notifier<bool> {
  @override
  bool build() => ref.watch(mySettingsProvider).value?.leaderboardVisible ?? true;

  /// 화면 안에서만 바꾼다. 서버 저장은 [MySettingsNotifier.change].
  void set(bool v) => state = v;
}

final rankVisibleProvider = NotifierProvider<RankVisibleNotifier, bool>(RankVisibleNotifier.new);
