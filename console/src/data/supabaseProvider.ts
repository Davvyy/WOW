/**
 * Supabase provider. supabase/migrations 계약(테이블·RPC·Edge Function 이름)에 맞춰 호출한다.
 * 계약에 없거나 아직 없는 것은 이 파일 안에서만 처리하고(README "열린 이슈" 참고) 화면은 ConsoleApi만 본다.
 */
import type { ConsoleApi } from './api';
import { hasSupabaseEnv, supabase } from './supabaseClient';
import type {
  Announcement, AuditEntry, Challenge, ChallengeRules, ChallengeStatus, ChallengeSummary, CsvFile, CsvType, DayRow,
  FinalRanking, HealthAlert, OpsInfo, Participant, ParticipantAction, ParticipantState, PurgeResult, ReasonTemplate,
  ReviewEvidence, ReviewItem, ReviewType, SimInput, SimResult, Slot, Verdict, VerdictImpact,
} from './types';
import { addDays, mdDate, mdTime, median } from '../lib/format';
import { healthAlertText } from '../lib/healthText';
import { REASON_LABEL_BY_TYPE } from '../lib/verdictCopy';

export { hasSupabaseEnv };

type Row = Record<string, any>; // eslint 없음. 컬럼이 늘어도 화면이 깨지지 않게 느슨하게 받는다.

function fail(what: string, error: { message?: string } | null): never {
  throw new Error(`${what}: ${error?.message ?? '알 수 없는 오류'}`);
}

const SLOT_KO: Record<Slot, string> = { breakfast: '아침', lunch: '점심', dinner: '저녁', snack: '간식' };
const RECORD_REASON: Record<string, string> = {
  minor: '미성년 안전 체크 · 기록 모드', bmi: 'BMI 안전 체크 · 기록 모드', pregnancy: '임신·수유 안전 체크 · 기록 모드', eating_disorder: '섭식 관련 안전 체크 · 기록 모드',
};
function sourceLabel(origin: string | null | undefined): string {
  if (!origin) return '-';
  if (/shealth/i.test(origin)) return '삼성헬스';
  if (/apple/i.test(origin)) return 'Apple 건강';
  if (/garmin/i.test(origin)) return 'Garmin';
  if (/fitbit/i.test(origin)) return 'Fitbit';
  if (/google|healthdata/i.test(origin)) return 'Health Connect';
  return origin;
}
const kstToday = () => new Date(Date.now() + 9 * 3600e3).toISOString().slice(0, 10);
const num = (v: unknown, d = 0) => (v == null || Number.isNaN(Number(v)) ? d : Number(v));

function mapChallenge(r: Row, joined: number): Challenge {
  return {
    id: r.id, name: r.name, status: r.status, kind: r.kind === 'monthly' ? 'monthly' : 'operator', startDate: r.start_date, endDate: r.end_date, capacity: r.capacity == null ? null : num(r.capacity),
    inviteCode: r.invite_code ?? '', rulesMd: r.rules_md ?? '', photosPurgedAt: r.photos_purged_at ?? null, publishedAt: r.published_at ?? null, joined,
    joinOpen: r.join_open !== false,
  };
}

function mapRules(r: Row): ChallengeRules {
  return {
    t: num(r.t, 500), c: num(r.c, 1000), mMin: num(r.m_min, 700), mRatio: num(r.m_ratio, 0.45), fMin: num(r.f_min, 1200), fRatio: num(r.f_ratio, 0.8),
    snackKcal: num(r.snack_kcal, 0), stepsCap: num(r.steps_cap, 30000), floorsCap: num(r.floors_cap, 50), stepMet: num(r.step_met, 3.8),
    skipPerDay: num(r.skip_per_day, 2), skipPerWeek: num(r.skip_per_week, 3), checkDays: num(r.check_days, 3),
    nudgeMinM: num(r.nudge_min_m, 1500), nudgeMinF: num(r.nudge_min_f, 1200),
    stepsSpikeAbs: num(r.steps_spike_abs, 25000), stepsSpikeMin: num(r.steps_spike_min, 15000), stepsSpikeRatio: num(r.steps_spike_ratio, 2.5), lockedAt: r.locked_at ?? null,
  };
}

/** 건수 조회. 실패하면 0 이 아니라 오류를 던진다(요약은 호출한 쪽에서 "확인 못 함"으로 바꾼다). */
async function count(table: string, filter: (q: any) => any, what = '건수를 불러오지 못했어요'): Promise<number> {
  const { count: n, error } = await filter(supabase().from(table).select('id', { count: 'exact', head: true }));
  if (error) fail(what, error);
  return n ?? 0;
}
/** 참가 인원: 서버 정원 검사·공지 대상과 같이 나간·강퇴된 사람은 뺀다. */
const joinedCount = (id: string) => count('participants', (q) => q.eq('challenge_id', id).not('status', 'in', '(kicked,left)'), '참가 인원을 불러오지 못했어요');
const orNull = <T,>(p: Promise<T>): Promise<T | null> => p.catch(() => null);

export function createSupabaseApi(): ConsoleApi {
  const sb = supabase();
  const listeners = new Set<() => void>();
  const notify = () => listeners.forEach((f) => f());

  async function audit(challengeId: string, action: string, target: Record<string, unknown>) {
    // audit_logs는 append-only라 직접 쓰지 않고 log_operator_action RPC(actor = 본인 고정)로 남긴다.
    try {
      const { error } = await sb.rpc('log_operator_action', { p_challenge_id: challengeId, p_action: action, p_target: target });
      return !error;
    } catch { return false; } // 기록 실패는 화면 조치를 막지 않는다
  }

  async function challengeOfParticipant(pid: string) {
    const { data, error } = await sb.from('participants').select('challenge_id').eq('id', pid).single();
    if (error) fail('참가자를 불러오지 못했어요', error);
    return data.challenge_id as string;
  }

  async function summarize(r: Row): Promise<ChallengeSummary> {
    const today = kstToday();
    const live = ['checking', 'running', 'closing'].includes(r.status);
    // 실패한 항목은 0 이 아니라 null(화면 "확인 못 함")로 내린다. 참가 인원은 카드의 기본 값이라 실패하면 그대로 오류.
    const [joined, synced, open, unconfirmed] = await Promise.all([
      joinedCount(r.id),
      orNull(count('participants', (q) => q.eq('challenge_id', r.id).not('status', 'in', '(kicked,left)').gte('last_synced_at', `${today}T00:00:00+09:00`))),
      orNull(api.openReviewCount(r.id)),
      live ? orNull(count('meals', (q) => q.eq('challenge_id', r.id).in('status', ['captured', 'draft']))) : Promise.resolve(0),
    ]);
    const rateKnown = joined > 0 && live;
    return {
      challenge: mapChallenge(r, joined), openReviews: open, unconfirmedMeals: unconfirmed,
      todaySyncRate: rateKnown && synced != null ? Math.round(synced / joined * 100) : null, syncRateFailed: rateKnown && synced == null,
    };
  }

  const api: ConsoleApi = {
    kind: 'supabase',
    subscribe(fn) { listeners.add(fn); return () => { listeners.delete(fn); }; },

    async ops(): Promise<OpsInfo> {
      const { data } = await sb.auth.getUser();
      const now = new Date();
      return {
        today: kstToday(), nowIso: now.toISOString(), syncedLabel: mdTime(now.toISOString()),
        operatorName: (data.user?.user_metadata?.name as string | undefined) ?? data.user?.email ?? '운영자',
      };
    },

    async listChallenges(): Promise<ChallengeSummary[]> {
      const { data, error } = await sb.from('challenges').select('*').order('start_date', { ascending: false });
      if (error) fail('챌린지 목록을 불러오지 못했어요', error);
      return Promise.all((data as Row[]).map((r) => summarize(r)));
    },
    async summary(id) {
      const { data, error } = await sb.from('challenges').select('*').eq('id', id).single();
      if (error) fail('챌린지를 불러오지 못했어요', error);
      return summarize(data);
    },
    async getChallenge(id) {
      const { data, error } = await sb.from('challenges').select('*').eq('id', id).single();
      if (error) fail('챌린지를 불러오지 못했어요', error);
      return mapChallenge(data, await joinedCount(id));
    },
    async getRules(challengeId): Promise<ChallengeRules> {
      const { data, error } = await sb.from('challenge_rules').select('*').eq('challenge_id', challengeId).single();
      if (error) fail('규칙 상수를 불러오지 못했어요', error);
      return mapRules(data);
    },
    async createChallenge(input) {
      const { data, error } = await sb.rpc('create_challenge', {
        p: { name: input.name, start_date: input.startDate, end_date: input.endDate, capacity: input.capacity },
      });
      if (error) fail('챌린지를 만들지 못했어요', error);
      notify();
      return api.getChallenge((data as { id: string }).id);
    },
    async updateChallenge(id, patch) {
      const body: Row = {};
      if (patch.name !== undefined) body.name = patch.name;
      if (patch.startDate !== undefined) body.start_date = patch.startDate;
      if (patch.endDate !== undefined) body.end_date = patch.endDate;
      if (patch.capacity !== undefined) body.capacity = patch.capacity;
      const { error } = await sb.from('challenges').update(body).eq('id', id);
      if (error) fail('설정을 저장하지 못했어요', error);
      await audit(id, 'challenge_update', body); // 직접 update 에는 서버 감사 트리거가 없다
      notify();
      return api.getChallenge(id);
    },
    async saveRulesMd(id, md) {
      const { error } = await sb.from('challenges').update({ rules_md: md }).eq('id', id);
      if (error) fail('규칙을 게시하지 못했어요', error);
      await audit(id, 'rules_md_publish', { length: md.length });
      notify();
    },
    async transition(id, to: ChallengeStatus) {
      // actor 는 서버가 auth.uid() 로 고정한다(transition_challenge_rpc)
      const { error } = await sb.rpc('transition_challenge_rpc', { p_challenge_id: id, p_to: to });
      if (error) {
        const m = /미결\s*(\d+)\s*건/.exec(error.message);
        if (m) throw new Error(`미결 ${m[1]}건이 있어 최종 확정을 할 수 없어요`);
        fail('상태를 바꾸지 못했어요', error);
      }
      notify();
    },
    openObjectionCount: (id) => count('reviews', (q) => q.eq('challenge_id', id).eq('type', 'objection').in('status', ['open', 'appealed']), '이의 건수를 불러오지 못했어요'),
    async setJoinOpen(id, open) {
      // 운영자 검사·감사 로그는 서버 RPC 가 한다(D47).
      const { data, error } = await sb.rpc('set_join_open', { p_challenge_id: id, p_open: open });
      if (error) fail(open ? '참가를 다시 열지 못했어요' : '참가를 마감하지 못했어요', error);
      notify();
      const v = (data as Row | null)?.join_open;
      return typeof v === 'boolean' ? v : open;
    },
    async signOut() {
      const { error } = await sb.auth.signOut();
      if (error) fail('로그아웃하지 못했어요', error);
    },
    async openReviewCount(id) {
      const { data, error } = await sb.rpc('challenge_open_review_count', { p_challenge_id: id });
      if (error) fail('미결 건수를 불러오지 못했어요', error);
      return num(data);
    },

    async simulate(input: SimInput): Promise<SimResult> {
      const { data, error } = await sb.rpc('score_simulate_from_inputs', { p: input });
      if (error) fail('시뮬레이션을 계산하지 못했어요', error);
      return data as SimResult;
    },

    async listParticipants(challengeId): Promise<Participant[]> {
      const [{ data, error }, { data: chRow, error: chErr }] = await Promise.all([
        sb.from('participants').select('*, participant_notes(operator_note)').eq('challenge_id', challengeId).neq('status', 'left').order('nickname'),
        sb.from('challenges').select('status').eq('id', challengeId).single(),
      ]);
      if (error) fail('참가자를 불러오지 못했어요', error);
      if (chErr) fail('챌린지를 불러오지 못했어요', chErr);
      const rows = data as Row[];
      const ids = rows.map((p) => p.id);
      const userIds = rows.map((p) => p.user_id).filter(Boolean);
      const today = kstToday();
      const live = ['checking', 'running', 'closing'].includes(chRow?.status);
      const aux = await Promise.all([
        sb.from('reviews').select('participant_id, type, status').eq('challenge_id', challengeId).in('status', ['open', 'appealed']),
        sb.from('daily_activity').select('participant_id, steps_total, sources').eq('local_date', today).in('participant_id', ids),
        sb.from('daily_scores').select('participant_id, main_meal_count').eq('local_date', today).in('participant_id', ids),
        sb.from('devices').select('user_id, platform').in('user_id', userIds),
        // 기록 모드 사유는 profiles에 있고 운영자만 볼 수 있다(RLS). 표·CSV에는 쓰지 않는다.
        sb.from('profiles').select('user_id, record_mode_reason').in('user_id', userIds).not('record_mode_reason', 'is', null),
      ]);
      // 보조 조회 실패를 빈 값(걸음 0·끼니 0)으로 보이면 "걸음 0 문의"에 틀린 답을 하게 된다 — 그대로 오류로 알린다.
      const auxWhat = ['열린 검토', '오늘 걸음', '오늘 끼니', '기기', '기록 모드 사유'];
      aux.forEach((r, i) => { if (r.error) fail(`참가자 ${auxWhat[i]}를 불러오지 못했어요`, r.error); });
      const [{ data: openRows }, { data: acts }, { data: scores }, { data: devs }, { data: profs }] = aux;
      const opens = (openRows ?? []) as Row[];
      const actBy = new Map<string, Row>(((acts ?? []) as Row[]).map((a) => [a.participant_id, a]));
      const scBy = new Map<string, Row>(((scores ?? []) as Row[]).map((a) => [a.participant_id, a]));
      const devBy = new Map<string, string>(((devs ?? []) as Row[]).map((d) => [d.user_id, d.platform]));
      const reasonBy = new Map<string, string>(((profs ?? []) as Row[]).map((d) => [d.user_id, d.record_mode_reason]));
      return rows.map((p): Participant => {
        const flagged = opens.some((o) => o.participant_id === p.id && o.type !== 'report');
        const synced = p.last_synced_at ? Date.parse(p.last_synced_at) >= Date.parse(`${today}T00:00:00+09:00`) : false;
        const kicked = p.status === 'kicked';
        // 서버는 기록 모드 참가자도 rank_eligible=false 로 둔다. "순위 제외"는 운영자 조치(status)로만 판단한다.
        const excluded = p.status === 'excluded';
        const state: ParticipantState = kicked ? 'kicked' : excluded ? 'excluded' : live && !synced ? 'unsynced' : flagged ? 'review' : p.status === 'record_mode' ? 'record' : 'normal';
        const act = actBy.get(p.id) ?? {};
        const platform = devBy.get(p.user_id);
        const note = Array.isArray(p.participant_notes) ? p.participant_notes[0] : p.participant_notes;
        return {
          id: p.id, nickname: p.nickname, sex: p.sex, birthYear: p.birth_year ?? null, heightCm: num(p.height_cm), weightKg: num(p.weight_locked), bmr: num(p.bmr_locked),
          state, rankEligible: p.rank_eligible !== false, warningCount: num(p.warning_count), blockRejoin: Boolean(p.block_rejoin), operatorNote: note?.operator_note ?? '',
          lastSyncedAt: p.last_synced_at ? mdTime(p.last_synced_at) : null, syncedToday: synced,
          source: sourceLabel(p.last_sync_source), device: platform === 'ios' ? 'iPhone' : platform === 'android' ? 'Android' : '-',
          platform: platform === 'ios' ? 'HealthKit' : platform === 'android' ? 'Health Connect' : '-',
          watch: /watch/i.test(JSON.stringify(act.sources ?? [])),
          todaySteps: num(act.steps_total), mealsToday: num(scBy.get(p.id)?.main_meal_count), flagged,
          recordModeReason: reasonBy.has(p.user_id) ? RECORD_REASON[reasonBy.get(p.user_id)!] ?? reasonBy.get(p.user_id)! : null,
        };
      });
    },
    async participantDays(pid): Promise<DayRow[]> {
      const [{ data: sc, error }, { data: acts }] = await Promise.all([
        sb.from('daily_scores').select('*').eq('participant_id', pid).order('local_date'),
        sb.from('daily_activity').select('local_date, steps_total').eq('participant_id', pid),
      ]);
      if (error) fail('일별 장부를 불러오지 못했어요', error);
      const scores = sc as Row[];
      const { data: revs } = scores.length
        ? await sb.from('score_revisions').select('daily_score_id, prev_s_d, reason, created_at').in('daily_score_id', scores.map((r) => r.id)).eq('reason', 'verdict').order('created_at')
        : { data: [] };
      const prevBy = new Map<string, number>();
      for (const r of (revs ?? []) as Row[]) if (!prevBy.has(r.daily_score_id)) prevBy.set(r.daily_score_id, num(r.prev_s_d)); // 가장 처음 값
      const stepsBy = new Map<string, number>(((acts ?? []) as Row[]).map((a) => [a.local_date, num(a.steps_total)]));
      return scores.map((r): DayRow => ({
        date: r.local_date, label: mdDate(r.local_date), steps: stepsBy.get(r.local_date) ?? 0,
        a: num(r.a_d), i: num(r.i_d), d: num(r.d_d), s: num(r.s_d), sBefore: prevBy.get(r.id) ?? null,
        check: !r.is_counted, provisional: !r.is_final, revised: prevBy.has(r.id),
        floorApplied: r.i_d != null && r.f_p != null && Number(r.i_d) < Number(r.f_p), underReview: Boolean(r.under_review),
      }));
    },
    async participantAction(pid, action: ParticipantAction, memo) {
      const cid = await challengeOfParticipant(pid);
      if (action === 'memo') {
        const { error } = await sb.from('participant_notes').upsert({ participant_id: pid, challenge_id: cid, operator_note: memo });
        if (error) fail('메모를 저장하지 못했어요', error);
      } else {
        const patch: Row =
          // rank_eligible 은 열 권한이 없고 participants_update_guard 트리거가 status 에서 맞춘다.
          action === 'exclude' ? { status: 'excluded' }
          : action === 'kick' ? { status: 'kicked', block_rejoin: true }
          : { block_rejoin: true };
        const { error } = await sb.from('participants').update(patch).eq('id', pid);
        if (error) fail('조치를 저장하지 못했어요', error);
      }
      await audit(cid, `participant_${action}`, { participant_id: pid, memo: action === 'memo' ? undefined : memo });
      notify();
    },
    async listHealthAlerts(challengeId): Promise<HealthAlert[]> {
      const { data, error } = await sb.from('health_alerts').select('*, participants(nickname)').eq('challenge_id', challengeId).order('local_date', { ascending: false });
      if (error) fail('건강 알림을 불러오지 못했어요', error);
      return (data as Row[]).map((h) => ({
        id: h.id ?? `${h.participant_id}-${h.type}-${h.local_date}`, participantId: h.participant_id, nickname: h.participants?.nickname ?? '-',
        type: h.type, localDate: h.local_date, text: healthAlertText(h.type, h.local_date),
        nudge: h.type === 'weight_drop' ? '운영자만 확인 · 푸시 없음' : '넛지 발송됨 (N-07)',
      }));
    },

    async listReviews(challengeId): Promise<ReviewItem[]> {
      const { data, error } = await sb.from('reviews')
        .select('*, participants(nickname, warning_count, baseline_median_steps, last_sync_source), appeals(text, created_at), review_reporters(reason)')
        .eq('challenge_id', challengeId).order('sla_due_at', { ascending: true, nullsFirst: false });
      if (error) fail('검토 큐를 불러오지 못했어요', error);
      const rows = data as Row[];
      const mealIds = rows.map((r) => r.target?.meal_id).filter(Boolean) as string[];
      const meals = new Map<string, Row>();
      if (mealIds.length) {
        const { data: ms } = await sb.from('meals').select('id, slot, local_date, title, ai_kcal, confirmed_kcal, photo_id').in('id', mealIds);
        for (const m of (ms ?? []) as Row[]) meals.set(m.id, m);
      }
      return Promise.all(rows.map(async (r): Promise<ReviewItem> => {
        const target = (r.target ?? {}) as Row;
        const meal = target.meal_id ? meals.get(target.meal_id) : undefined;
        const localDate: string = r.local_date ?? meal?.local_date ?? String(r.created_at).slice(0, 10);
        const appeal = Array.isArray(r.appeals) ? r.appeals[0] : r.appeals;
        const reporter = Array.isArray(r.review_reporters) ? r.review_reporters[0] : r.review_reporters;
        const type = r.type as ReviewType;
        const due = r.sla_due_at ?? new Date(Date.parse(r.created_at) + 72 * 3600e3).toISOString();
        return {
          id: r.id, shortId: `R-${String(r.id).slice(0, 4).toUpperCase()}`, type, label: REASON_LABEL_BY_TYPE[type] ?? type,
          participantId: r.participant_id, nickname: r.participants?.nickname ?? '-', localDate, dateLabel: mdDate(localDate),
          slot: (meal?.slot as Slot | undefined) ?? (target.slot as Slot | undefined) ?? null, status: r.status, verdict: r.verdict ?? null, reasonTemplate: (r.reason_template as ReasonTemplate | null) ?? null,
          slaDueAt: due, createdAt: r.created_at, appealText: appeal?.text ?? null, appealAt: appeal?.created_at ? mdTime(appeal.created_at) : null,
          reportText: type === 'report' ? (reporter?.reason ?? target.report_reason ?? null) : null, reportAt: type === 'report' ? mdTime(r.created_at) : null,
          warningCount: num(r.participants?.warning_count), evidence: await evidenceFor(r, meal),
          decidedAt: r.decided_at ? mdTime(r.decided_at) : null, decidedBy: r.decided_by ? '운영자' : null,
        };
      }));
    },
    async verdict(reviewId, verdict: Verdict, reason: ReasonTemplate | null, dryRun): Promise<VerdictImpact> {
      // apply_verdict_rpc 가 운영자 검사·점수 재계산·알림(N-06)·감사 로그까지 한 번에 처리한다(actor = 본인 고정).
      const { data, error } = await sb.rpc('apply_verdict_rpc', {
        p_review_id: reviewId, p_verdict: verdict, p_dry_run: dryRun, p_reason_template: reason,
      });
      if (error) fail(dryRun ? '점수 영향을 미리 계산하지 못했어요' : '판정을 저장하지 못했어요', error);
      const d = data as Row;
      if (!dryRun) notify();
      return {
        local_date: d.local_date, s_before: num(d.s_before), s_after: num(d.s_after), cumulative_before: num(d.cumulative_before), cumulative_after: num(d.cumulative_after),
        m_p: d.m_p != null ? num(d.m_p) : null, substitution: d.substitution ?? null, warning_count: num(d.warning_count),
        is_final: d.provisional === undefined ? undefined : !d.provisional,
      };
    },
    async auditLog(challengeId): Promise<AuditEntry[]> {
      const { data, error } = await sb.from('audit_logs').select('*').eq('challenge_id', challengeId).order('created_at', { ascending: false }).limit(30);
      if (error) fail('감사 로그를 불러오지 못했어요', error);
      return (data as Row[]).map((a) => ({
        at: mdTime(a.created_at), by: a.actor_role === 'system' ? '시스템' : '운영자',
        text: `${a.action}${a.target && Object.keys(a.target).length ? ` · ${JSON.stringify(a.target)}` : ''}`,
      }));
    },
    completedReviewCount: (id) => count('reviews', (q) => q.eq('challenge_id', id).eq('status', 'decided'), '완료 건수를 불러오지 못했어요'),

    async finalRanking(challengeId): Promise<FinalRanking> {
      // 서버는 매일 09:00 확정 배치에서도 is_final=true 누적 스냅샷을 만들고(finalize_chain), 결과 확정(published) 때
      // as_of=published_at 인 is_final 스냅샷을 만든다(transition_challenge). 그래서 "확정 순위"는 결과 확정 뒤,
      // 확정 시각 이후의 is_final 스냅샷만이다. 그 전에는 가장 최근 스냅샷을 잠정으로 보여 준다.
      const { data: chRow, error: chErr } = await sb.from('challenges').select('status, published_at').eq('id', challengeId).single();
      if (chErr) fail('최종 순위를 불러오지 못했어요', chErr);
      const settled = ['published', 'archived'].includes(chRow.status) && Boolean(chRow.published_at);
      const snapQuery = (finalOnly: boolean) => {
        let q = sb.from('leaderboard_snapshots').select('*').eq('challenge_id', challengeId).eq('scope', 'cumulative');
        if (finalOnly) q = q.eq('is_final', true).gte('as_of', chRow.published_at);
        return q.order('as_of', { ascending: false }).limit(1);
      };
      let snap: Row | undefined;
      let isFinal = false;
      if (settled) {
        const { data, error } = await snapQuery(true);
        if (error) fail('최종 순위를 불러오지 못했어요', error);
        snap = ((data ?? []) as Row[])[0];
        isFinal = Boolean(snap);
      }
      if (!snap) {
        const { data, error } = await snapQuery(false);
        if (error) fail('최종 순위를 불러오지 못했어요', error);
        snap = ((data ?? []) as Row[])[0];
      }
      // 스냅샷 rows에는 확정 끼니 수가 없어 daily_scores에서 합산한다. 검토 중 행(aggregating)은 명단에서 뺀다.
      const all = ((snap?.rows ?? []) as Row[]).filter((r) => !r.aggregating && r.participant_id);
      const top = all.slice(0, 5);
      const meals = new Map<string, number>();
      let counted = 0;
      if (top.length) {
        const { data: sc } = await sb.from('daily_scores').select('participant_id, main_meal_count, local_date').in('participant_id', top.map((r) => r.participant_id)).eq('is_counted', true).eq('is_final', true);
        const days = new Set<string>();
        for (const r of (sc ?? []) as Row[]) { meals.set(r.participant_id, (meals.get(r.participant_id) ?? 0) + num(r.main_meal_count)); days.add(r.local_date); }
        counted = days.size;
      }
      // 운영자가 순위 제외한 사람만(기록 모드·나감은 다른 이유로 순위에 없다).
      const excluded = await count('participants', (q) => q.eq('challenge_id', challengeId).eq('status', 'excluded'), '순위 제외 인원을 불러오지 못했어요');
      return {
        rows: top.map((r, i) => {
          const m = meals.get(r.participant_id) ?? 0, total = Math.max(1, counted * 3);
          return { rank: num(r.rank, i + 1), nickname: r.nickname, score: num(r.score), confirmedMeals: m, mealsTotal: total, fill: Math.round(m / total * 4) };
        }),
        total: all.length, hiddenExcluded: excluded, isFinal, asOf: snap?.as_of ?? null,
      };
    },
    async sendAnnouncement(challengeId, a: Announcement) {
      const { data, error } = await sb.functions.invoke('announce', { body: { challenge_id: challengeId, title: a.title, body: a.body } });
      if (error) fail('공지를 보내지 못했어요(Edge Function announce)', error);
      notify();
      return { recipients: num((data as Row)?.recipients ?? (data as Row)?.sent) };
    },
    async exportCsv(challengeId, type: CsvType): Promise<CsvFile> {
      // 서버 export 만 쓴다. 예전의 브라우저 대체 생성은 상위 5명·1,000행에서 잘리고 감사 로그도 없어,
      // 실패를 성공처럼 보이게 했다. 실패하면 그대로 알린다.
      const ch = await api.getChallenge(challengeId);
      const fn = await sb.functions.invoke(`export?type=${type}&challenge_id=${challengeId}`, { method: 'GET' });
      if (fn.error) fail('CSV를 만들지 못했어요(Edge Function export)', fn.error);
      if (typeof fn.data !== 'string') fail('CSV를 만들지 못했어요', { message: '서버 응답이 CSV가 아니에요' });
      const text = fn.data as string;
      const lines = text.split(/\r?\n/).filter((l) => l.length > 0);
      return { filename: `${type}_${ch.inviteCode || challengeId.slice(0, 8)}.csv`, text, rowCount: Math.max(0, lines.length - 1) };
    },
    photoCount: (id) => count('photos', (q) => q.eq('challenge_id', id), '사진 수를 불러오지 못했어요'),
    async photoUrl(mealId) {
      const { data, error } = await sb.functions.invoke('photo-url', { body: { meal_id: mealId } });
      if (error) return null; // 404(파기·없음)와 오류는 화면에서 같은 "볼 수 없어요"로 보인다.
      return (data as Row | null)?.signed_url ?? null;
    },
    async purgePhotos(challengeId): Promise<PurgeResult> {
      const { data, error } = await sb.functions.invoke('purge-photos', { body: { challenge_id: challengeId } });
      if (error) fail('사진을 파기하지 못했어요(Edge Function purge-photos)', error);
      notify();
      return { count: num((data as Row)?.count), purgedAt: (data as Row)?.purged_at ?? new Date().toISOString() };
    },
  };

  async function evidenceFor(r: Row, meal: Row | undefined): Promise<ReviewEvidence> {
    const ev: ReviewEvidence = {};
    const pid: string = r.participant_id;
    const localDate: string = r.local_date ?? meal?.local_date;
    try {
      if (r.type === 'steps_spike' && localDate) {
        const { data } = await sb.from('daily_activity').select('local_date, steps_total, steps_manual, sources').eq('participant_id', pid).gte('local_date', addDays(localDate, -6)).lte('local_date', localDate).order('local_date');
        const rows = (data ?? []) as Row[];
        ev.steps7 = rows.map((x) => ({ label: mdDate(x.local_date), steps: num(x.steps_total) }));
        const own = r.participants?.baseline_median_steps;
        ev.baselineFromWindow = own == null && rows.length > 0;
        ev.stepsBaseline = own ?? (rows.length ? median(rows.slice(0, 3).map((x) => num(x.steps_total))) : undefined);
        const day = rows.find((x) => x.local_date === localDate);
        ev.manualSteps = day && day.steps_manual != null ? num(day.steps_manual) : null;
        ev.stepsSource = sourceLabel(r.participants?.last_sync_source);
        const { count: sess } = await sb.from('activity_sessions').select('id', { count: 'exact', head: true }).eq('participant_id', pid).eq('local_date', localDate);
        ev.sessionNote = sess ? `세션 ${sess}건` : '없음 · 걸음만 동기화';
      }
      if (meal) {
        const { data: dsRow } = await sb.from('daily_scores').select('m_p').eq('participant_id', pid).eq('local_date', meal.local_date).maybeSingle();
        ev.ai = { title: meal.title ?? '', aiKcal: meal.ai_kcal != null ? num(meal.ai_kcal) : null, confirmedKcal: meal.confirmed_kcal != null ? num(meal.confirmed_kcal) : null, substituteKcal: dsRow?.m_p != null ? Math.ceil(num(dsRow.m_p)) : null };
        if (meal.photo_id) {
          const { data: ph } = await sb.from('photos').select('id, sha256, sha256_server').eq('id', meal.photo_id).maybeSingle();
          const hash = (ph?.sha256_server ?? ph?.sha256 ?? '') as string;
          const short = hash ? `${hash.slice(0, 4)} ${hash.slice(4, 8)} … ${hash.slice(-4)}` : '';
          if (r.type === 'dup_photo' && hash) {
            const { data: twin } = await sb.from('photos').select('id').or(`sha256.eq.${hash},sha256_server.eq.${hash}`).neq('id', meal.photo_id).limit(1);
            const twinMeal = twin?.[0] ? (await sb.from('meals').select('id, local_date, slot').eq('photo_id', twin[0].id).maybeSingle()).data : null;
            const lab = (m: Row | null, same: string) => (m ? `${mdDate(m.local_date)} ${SLOT_KO[m.slot as Slot]} · ${same}` : same);
            ev.photoPair = { hash: short, labelA: lab(twinMeal, '원본'), labelB: lab(meal, '같은 사진'), mealIdA: twinMeal?.id ?? null, mealIdB: meal.id ?? null };
          } else if (hash) {
            ev.photo = { hash: short, label: `${mdDate(meal.local_date)} ${SLOT_KO[meal.slot as Slot]}`, mealId: meal.id ?? null };
          }
        }
      }
    } catch { /* 증거 일부만 보여도 판정 화면은 열린다 */ }
    return ev;
  }

  return api;
}
