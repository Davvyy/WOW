// @vitest-environment jsdom
// OP3 증거 패널: 어떤 검토 유형이든 소명·이의 본문을 보여 준다. 신고 카드는 신고(report)에만.
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { describe, expect, it } from 'vitest';
import type { ReviewItem, ReviewType } from '../data/types';
import { Evidence } from './OP3Reviews';

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

const item = (type: ReviewType, over: Partial<ReviewItem> = {}): ReviewItem => ({
  id: 'r1', shortId: 'R-1', type, label: type, participantId: 'p1', nickname: '하늘', localDate: '2026-11-10', dateLabel: '11.10',
  slot: null, status: 'appealed', verdict: null, reasonTemplate: null, slaDueAt: '2026-11-13T09:00:00+09:00', createdAt: '2026-11-10T09:00:00+09:00',
  appealText: '본문입니다', appealAt: '11.10 10:00', reportText: null, reportAt: null, warningCount: 0, evidence: {}, decidedAt: null, decidedBy: null, ...over,
});

async function render(r: ReviewItem) {
  const host = document.createElement('div');
  const root = createRoot(host);
  await act(async () => { root.render(<Evidence r={r} now="2026-11-10T12:00:00+09:00" rules={null} />); });
  const t = host.textContent ?? '';
  await act(async () => { root.unmount(); });
  return t;
}

describe('OP3 증거 패널', () => {
  it('이의는 "이의 내용"으로 본문을 보여 주고 신고 카드는 없다', async () => {
    const t = await render(item('objection'));
    expect(t).toContain('이의 내용');
    expect(t).toContain('본문입니다');
    expect(t).not.toContain('신고 내용');
  });

  it.each(['skip_abuse', 'source_unknown', 'steps_spike'] as const)('%s 도 소명 본문을 보여 준다', async (type) => {
    const t = await render(item(type));
    expect(t).toContain('소명');
    expect(t).toContain('본문입니다');
  });

  it('신고는 신고 카드와 소명을 함께 보여 준다', async () => {
    const t = await render(item('report', { reportText: '사진이 달라요', appealText: null }));
    expect(t).toContain('신고 내용');
    expect(t).toContain('사진이 달라요');
    expect(t).toContain('아직 소명이 없어요');
  });
});

describe('OP3 식사 사진', () => {
  async function mountPhoto(photoUrl: (id: string) => Promise<string | null>, mealId: string | null) {
    const { ConsoleProvider } = await import('../context');
    const { MealPhoto } = await import('./OP3Reviews');
    const api = { kind: 'mock', ops: async () => ({ today: '2026-11-10', nowIso: '2026-11-10T09:00:00+09:00' }), subscribe: () => () => {}, photoUrl } as never;
    const host = document.createElement('div');
    const root = createRoot(host);
    await act(async () => { root.render(<ConsoleProvider api={api}><MealPhoto mealId={mealId} hash="ab12" label="11.10 저녁" alt="식사 사진 11.10 저녁" /></ConsoleProvider>); });
    for (let i = 0; i < 4; i++) await act(async () => { await new Promise((r) => setTimeout(r, 20)); });
    return { host, done: () => act(async () => { root.unmount(); }) };
  }

  it('서명 URL 을 받으면 실제 사진을 보여 준다', async () => {
    const asked: string[] = [];
    const { host, done } = await mountPhoto(async (id) => { asked.push(id); return 'https://x.test/p.jpg'; }, 'm1');
    expect(asked).toEqual(['m1']);
    const img = host.querySelector('img')!;
    expect(img.getAttribute('src')).toBe('https://x.test/p.jpg');
    expect(img.getAttribute('alt')).toBe('식사 사진 11.10 저녁');
    await done();
  });

  it('받지 못하면 자리표시와 "볼 수 없어요"', async () => {
    const { host, done } = await mountPhoto(async () => null, 'm1');
    expect(host.querySelector('img')).toBeNull();
    expect(host.textContent).toContain('사진을 볼 수 없어요');
    await done();
  });
});
