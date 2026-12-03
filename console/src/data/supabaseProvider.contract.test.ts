// 실서버 경로(supabaseProvider)의 서버 계약·오류 표시를 작은 가짜 DB 로 확인한다.
// 가짜 DB 는 eq/neq/in/gte/lte/not/order/limit 만 흉내 낸다(서버 SQL 의미는 supabase/migrations 기준).
import { beforeEach, describe, expect, it, vi } from 'vitest';

type Row = Record<string, any>;
const db: Record<string, Row[]> = {};
const tableErrors: Record<string, string> = {};
const rpcCalls: { fn: string; args: Row }[] = [];
const rpcResults: Record<string, { data?: unknown; error?: string }> = {};
const fnResults: Record<string, { data?: unknown; error?: string }> = {};
let signedOut = 0;

function query(table: string) {
  const filters: ((r: Row) => boolean)[] = [];
  let head = false;
  let order: { col: string; asc: boolean } | null = null;
  let limit: number | null = null;
  const run = () => {
    if (tableErrors[table]) return { data: null, count: null, error: { message: tableErrors[table] } };
    let rows = (db[table] ?? []).filter((r) => filters.every((f) => f(r)));
    if (order) { const { col, asc } = order; rows = [...rows].sort((a, b) => (a[col] > b[col] ? 1 : a[col] < b[col] ? -1 : 0) * (asc ? 1 : -1)); }
    if (limit != null) rows = rows.slice(0, limit);
    return head ? { data: null, count: rows.length, error: null } : { data: rows, count: rows.length, error: null };
  };
  const q: Row = {
    select: (_c?: string, o?: { head?: boolean }) => { head = Boolean(o?.head); return q; },
    eq: (c: string, v: unknown) => { filters.push((r) => r[c] === v); return q; },
    neq: (c: string, v: unknown) => { filters.push((r) => r[c] !== v); return q; },
    in: (c: string, v: unknown[]) => { filters.push((r) => v.includes(r[c])); return q; },
    gte: (c: string, v: string) => { filters.push((r) => r[c] >= v); return q; },
    lte: (c: string, v: string) => { filters.push((r) => r[c] <= v); return q; },
    not: (c: string, op: string, v: unknown) => {
      if (op === 'is') filters.push((r) => r[c] != null);
      if (op === 'in') { const list = String(v).replace(/[()]/g, '').split(','); filters.push((r) => !list.includes(r[c])); }
      return q;
    },
    or: () => q,
    order: (c: string, o?: { ascending?: boolean }) => { order = { col: c, asc: o?.ascending !== false }; return q; },
    limit: (n: number) => { limit = n; return q; },
    single: async () => { const r = run(); return r.error ? r : { data: (r.data ?? [])[0] ?? null, error: (r.data ?? []).length ? null : { message: 'no rows' } }; },
    maybeSingle: async () => { const r = run(); return r.error ? r : { data: (r.data ?? [])[0] ?? null, error: null }; },
    update: () => q, upsert: async () => ({ error: null }),
    then: (res: (v: unknown) => unknown, rej?: (e: unknown) => unknown) => Promise.resolve(run()).then(res, rej),
  };
  return q;
}

const fakeSb = {
  from: query,
  rpc: async (fn: string, args: Row) => {
    rpcCalls.push({ fn, args });
    const r = rpcResults[fn];
    return r?.error ? { data: null, error: { message: r.error } } : { data: r?.data ?? null, error: null };
  },
  functions: {
    invoke: async (name: string) => {
      const key = name.split('?')[0];
      const r = fnResults[key];
      return r?.error ? { data: null, error: { message: r.error } } : { data: r?.data ?? null, error: null };
    },
  },
  auth: { getUser: async () => ({ data: { user: null } }), signOut: async () => { signedOut++; return { error: null }; } },
};
vi.mock('./supabaseClient', () => ({ hasSupabaseEnv: () => true, supabase: () => fakeSb }));

async function api() {
  const { createSupabaseApi } = await import('./supabaseProvider');
  return createSupabaseApi();
}

const CH = { id: 'c1', name: '가을', status: 'running', kind: 'operator', start_date: '2026-10-01', end_date: '2026-10-28', capacity: 60, invite_code: 'K7Q2MD', rules_md: '', join_open: true, published_at: null };

beforeEach(() => {
  for (const k of Object.keys(db)) delete db[k];
  for (const k of Object.keys(tableErrors)) delete tableErrors[k];
  for (const k of Object.keys(rpcResults)) delete rpcResults[k];
  for (const k of Object.keys(fnResults)) delete fnResults[k];
  rpcCalls.length = 0; signedOut = 0;
  db.challenges = [{ ...CH }];
});

describe('기록 모드는 순위 제외와 다르다(M2)', () => {
  it('rank_eligible=false 인 기록 모드 참가자는 "기록 모드"로 보인다', async () => {
    db.challenges = [{ ...CH, status: 'recruiting' }];
    db.participants = [
      { id: 'p1', challenge_id: 'c1', user_id: 'u1', nickname: '하늘', status: 'record_mode', rank_eligible: false },
      { id: 'p2', challenge_id: 'c1', user_id: 'u2', nickname: '바다', status: 'excluded', rank_eligible: false },
    ];
    const ps = await (await api()).listParticipants('c1');
    expect(ps.find((p) => p.id === 'p1')?.state).toBe('record');
    expect(ps.find((p) => p.id === 'p2')?.state).toBe('excluded');
  });

  it('OP4 "순위 제외 N명"은 운영자가 제외한 사람만 센다', async () => {
    db.participants = [
      { id: 'p1', challenge_id: 'c1', status: 'record_mode', rank_eligible: false },
      { id: 'p2', challenge_id: 'c1', status: 'excluded', rank_eligible: false },
      { id: 'p3', challenge_id: 'c1', status: 'left', rank_eligible: false },
    ];
    const r = await (await api()).finalRanking('c1');
    expect(r.hiddenExcluded).toBe(1);
  });
});

describe('최종 순위 스냅샷(M3)', () => {
  const snap = (as_of: string, is_final: boolean, score: number) => ({
    challenge_id: 'c1', scope: 'cumulative', as_of, is_final, rows: [{ participant_id: 'p1', nickname: '하늘', rank: 1, score }],
  });

  it('결과 확정 전에는 09:00 확정 배치 스냅샷이 있어도 가장 최근 스냅샷을 잠정으로 쓴다', async () => {
    db.challenges = [{ ...CH, status: 'closing' }];
    db.leaderboard_snapshots = [snap('2026-10-29T00:00:00Z', true, 10), snap('2026-10-29T03:00:00Z', false, 12)];
    const r = await (await api()).finalRanking('c1');
    expect(r.isFinal).toBe(false);
    expect(r.rows[0].score).toBe(12);
    expect(r.asOf).toBe('2026-10-29T03:00:00Z');
  });

  it('결과 확정 뒤에는 확정 시각 이후의 확정 스냅샷을 쓴다', async () => {
    db.challenges = [{ ...CH, status: 'published', published_at: '2026-10-29T05:00:00Z' }];
    db.leaderboard_snapshots = [snap('2026-10-29T00:00:00Z', true, 10), snap('2026-10-29T04:00:00Z', false, 12), snap('2026-10-29T05:00:00Z', true, 13)];
    const r = await (await api()).finalRanking('c1');
    expect(r.isFinal).toBe(true);
    expect(r.rows[0].score).toBe(13);
  });

  it('결과 확정 뒤 확정 스냅샷이 없으면 "확정"이라고 하지 않는다', async () => {
    db.challenges = [{ ...CH, status: 'published', published_at: '2026-10-29T05:00:00Z' }];
    db.leaderboard_snapshots = [snap('2026-10-29T00:00:00Z', true, 10)];
    const r = await (await api()).finalRanking('c1');
    expect(r.isFinal).toBe(false);
  });
});

describe('CSV(M4)', () => {
  it('서버 export 가 오류를 내면 조용히 대체하지 않고 오류를 낸다', async () => {
    fnResults.export = { error: 'Edge Function returned a non-2xx status code' };
    await expect((await api()).exportCsv('c1', 'ranking')).rejects.toThrow('CSV');
  });

  it('행 수는 머리줄과 끝 줄바꿈을 빼고 센다', async () => {
    fnResults.export = { data: 'rank,nickname\r\n1,하늘\r\n2,바다\r\n' };
    const f = await (await api()).exportCsv('c1', 'ranking');
    expect(f.rowCount).toBe(2);
    expect(f.filename).toBe('ranking_K7Q2MD.csv');
  });
});

describe('요약 수치는 오류를 0 으로 바꾸지 않는다(M9)', () => {
  it('미결 건수·미확정 끼니 조회 오류면 null', async () => {
    db.participants = [{ id: 'p1', challenge_id: 'c1', status: 'active' }];
    rpcResults.challenge_open_review_count = { error: 'timeout' };
    tableErrors.meals = 'timeout';
    const s = await (await api()).summary('c1');
    expect(s.openReviews).toBeNull();
    expect(s.unconfirmedMeals).toBeNull();
    expect(s.challenge.joined).toBe(1);
  });

  it('참가자 보조 조회(오늘 걸음)에 오류가 나면 목록도 오류로 알린다', async () => {
    db.participants = [{ id: 'p1', challenge_id: 'c1', user_id: 'u1', nickname: '하늘', status: 'active', rank_eligible: true }];
    tableErrors.daily_activity = 'timeout';
    await expect((await api()).listParticipants('c1')).rejects.toThrow('timeout');
  });

  it('사진 수·완료 건수·감사 로그 오류는 그대로 던진다', async () => {
    tableErrors.photos = 'x'; tableErrors.reviews = 'x'; tableErrors.audit_logs = 'x';
    const a = await api();
    await expect(a.photoCount('c1')).rejects.toThrow();
    await expect(a.completedReviewCount('c1')).rejects.toThrow();
    await expect(a.auditLog('c1')).rejects.toThrow();
  });

  it('참가 인원은 나간·강퇴된 사람을 빼고 센다(L1)', async () => {
    db.participants = [
      { id: 'p1', challenge_id: 'c1', status: 'active' }, { id: 'p2', challenge_id: 'c1', status: 'left' }, { id: 'p3', challenge_id: 'c1', status: 'kicked' },
    ];
    expect((await (await api()).getChallenge('c1')).joined).toBe(1);
  });
});

describe('이의 건수(M24)', () => {
  it('열린 이의(objection)만 센다', async () => {
    db.reviews = [
      { challenge_id: 'c1', type: 'objection', status: 'open' }, { challenge_id: 'c1', type: 'objection', status: 'decided' },
      { challenge_id: 'c1', type: 'report', status: 'open' },
    ];
    expect(await (await api()).openObjectionCount('c1')).toBe(1);
  });
});

describe('참가 마감(D47)', () => {
  it('join_open 을 읽는다', async () => {
    db.challenges = [{ ...CH, join_open: false }];
    expect((await (await api()).getChallenge('c1')).joinOpen).toBe(false);
  });

  it('set_join_open RPC 로 바꾸고 서버 값을 돌려준다', async () => {
    rpcResults.set_join_open = { data: { challenge_id: 'c1', join_open: false } };
    const v = await (await api()).setJoinOpen('c1', false);
    expect(v).toBe(false);
    expect(rpcCalls.at(-1)).toEqual({ fn: 'set_join_open', args: { p_challenge_id: 'c1', p_open: false } });
  });

  it('서버 오류는 그대로 알린다', async () => {
    rpcResults.set_join_open = { error: 'operator only' };
    await expect((await api()).setJoinOpen('c1', false)).rejects.toThrow('operator only');
  });
});

describe('로그아웃(M8)', () => {
  it('supabase auth 세션을 끝낸다', async () => {
    await (await api()).signOut!();
    expect(signedOut).toBe(1);
  });
});
