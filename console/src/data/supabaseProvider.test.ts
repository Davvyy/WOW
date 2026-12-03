// 실서버 계약: 콘솔(authenticated)이 participants 에서 고칠 수 있는 열은 서버가 열어 둔 것뿐이다
// (supabase/migrations/20261001000400_rls.sql 의 grant update (...) on participants). 다른 열을 보내면 42501.
import { beforeEach, describe, expect, it, vi } from 'vitest';

const updates: Record<string, unknown>[] = [];

function builder(table: string) {
  const b: Record<string, unknown> = {};
  const chain = () => b;
  Object.assign(b, {
    select: chain, eq: chain, in: chain, neq: chain, or: chain, limit: chain, order: chain,
    single: async () => ({ data: table === 'participants' ? { challenge_id: 'c1' } : null, error: null }),
    maybeSingle: async () => ({ data: null, error: null }),
    update: (patch: Record<string, unknown>) => { if (table === 'participants') updates.push(patch); return b; },
    then: (res: (v: unknown) => unknown) => res({ data: null, error: null }),
  });
  return b;
}
const fakeSb = { from: builder, rpc: async () => ({ data: null, error: null }), functions: { invoke: async () => ({ data: null, error: null }) } };
vi.mock('./supabaseClient', () => ({ hasSupabaseEnv: () => true, supabase: () => fakeSb }));

const GRANTED = new Set(['nickname', 'leaderboard_visible', 'grade_badge_public', 'status', 'block_rejoin']);

describe('참가자 조치는 서버가 열어 둔 열만 고친다', () => {
  beforeEach(() => { updates.length = 0; });

  it.each(['exclude', 'kick', 'block'] as const)('%s', async (action) => {
    const { createSupabaseApi } = await import('./supabaseProvider');
    await createSupabaseApi().participantAction('p1', action, '사유');
    expect(updates).toHaveLength(1);
    for (const k of Object.keys(updates[0])) expect(GRANTED.has(k), `열 ${k}`).toBe(true);
  });
});
