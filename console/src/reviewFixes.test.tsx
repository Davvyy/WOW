// @vitest-environment jsdom
// 리뷰 지적(중복 제출·고정 문구·오류를 0 으로 보이기·로그아웃·참가 마감) 화면 회귀 테스트(모의 데이터).
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, describe, expect, it, vi } from 'vitest';
import App from './App';
import { getApi } from './data';

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

let root: Root | null = null;
let host: HTMLElement;

async function settle(n = 6) { for (let i = 0; i < n; i++) await act(async () => { await new Promise((r) => setTimeout(r, 30)); }); }
async function visit(path: string): Promise<string> {
  window.history.pushState({}, '', path);
  host = document.createElement('div');
  document.body.appendChild(host);
  root = createRoot(host);
  await act(async () => { root!.render(<App />); });
  await settle(8);
  return host.textContent ?? '';
}
const btn = (text: string) => Array.from(host.querySelectorAll('button')).find((b) => b.textContent?.includes(text)) as HTMLButtonElement | undefined;
async function click(el: Element | null | undefined) {
  if (!el) throw new Error('요소를 찾지 못했어요');
  await act(async () => { (el as HTMLElement).click(); });
  await settle(4);
}

afterEach(async () => {
  vi.restoreAllMocks();
  await act(async () => { root?.unmount(); });
  host?.remove(); root = null;
});

describe('OP4 공지', () => {
  it('보내기를 두 번 눌러도 한 번만 보낸다', async () => {
    getApi().mock!.setScenario('closing-clear');
    const spy = vi.spyOn(getApi(), 'sendAnnouncement').mockImplementation(() => new Promise((r) => setTimeout(() => r({ recipients: 42 }), 50)));
    await visit('/c/ch-autumn/results');
    await click(btn('미리보기'));
    const send = btn('보내기')!;
    await act(async () => { send.click(); send.click(); });
    await settle(6);
    expect(spy).toHaveBeenCalledTimes(1);
  });

  it('기본 문구는 챌린지 종료일에서 만들고 다른 챌린지 날짜를 넣지 않는다', async () => {
    const t = await visit('/c/ch-monthly/results');
    const title = (host.querySelector('#nTitle') as HTMLInputElement).value;
    const body = (host.querySelector('#nBody') as HTMLTextAreaElement).value;
    expect(title).toContain('12.1 09:00');
    expect(body).not.toContain('11.3 09:00');
    expect(body).not.toContain('(11.2)');
    expect(body).not.toContain('11.10');
    expect(t).toBeTruthy();
  });

  it('결과 확정 배너의 이의 건수는 실제 열린 이의 수다', async () => {
    getApi().mock!.setScenario('published');
    vi.spyOn(getApi(), 'openObjectionCount').mockResolvedValue(2);
    const t = await visit('/c/ch-autumn/results');
    expect(t).toContain('이의 2건');
    expect(btn('이의 검토')).toBeTruthy();
  });
});

describe('OP1', () => {
  it('취소 확인 문구는 서버가 보내지 않는 공지(N-03)를 약속하지 않는다', async () => {
    getApi().mock!.setScenario('recruiting');
    await visit('/c/ch-autumn/settings');
    expect(host.textContent).not.toContain('참가자에게 공지');
    await click(btn('취소'));
    const modal = host.querySelector('#mTrans')?.textContent ?? '';
    expect(modal).toContain('취소할까요');
    expect(modal).not.toContain('N-03');
    expect(modal).toContain('자동으로 가지 않아요');
  });

  it('상태 전환 확인 버튼을 두 번 눌러도 한 번만 바꾼다', async () => {
    getApi().mock!.setScenario('recruiting');
    const spy = vi.spyOn(getApi(), 'transition').mockImplementation(() => new Promise((r) => setTimeout(() => r(), 50)));
    await visit('/c/ch-autumn/settings');
    await click(btn('취소'));
    const ok = btn('취소하기')!;
    await act(async () => { ok.click(); ok.click(); });
    await settle(6);
    expect(spy).toHaveBeenCalledTimes(1);
  });

  it('미리보기는 앱 화면과 같다고 하지 않는다', async () => {
    getApi().mock!.setScenario('recruiting');
    const t = await visit('/c/ch-autumn/settings');
    expect(t).not.toContain('참가자가 보는 규칙 화면과 같아요');
    expect(t).toContain('요약 미리보기');
  });

  it('참가 마감 스위치: 끄면 서버에 보내고, 오류면 되돌린다', async () => {
    getApi().mock!.setScenario('running');
    await visit('/c/ch-autumn/settings');
    const sw = host.querySelector('[role="switch"]') as HTMLButtonElement;
    expect(sw.getAttribute('aria-checked')).toBe('true');
    const spy = vi.spyOn(getApi(), 'setJoinOpen').mockRejectedValueOnce(new Error('참가를 마감하지 못했어요: x'));
    await click(sw);
    expect(spy).toHaveBeenCalledWith('ch-autumn', false);
    expect((host.querySelector('[role="switch"]') as HTMLElement).getAttribute('aria-checked')).toBe('true');
    expect(host.textContent).toContain('참가를 마감하지 못했어요');
    spy.mockRestore();
    await click(host.querySelector('[role="switch"]'));
    expect((host.querySelector('[role="switch"]') as HTMLElement).getAttribute('aria-checked')).toBe('false');
    expect(host.textContent).toContain('새 참가를 받지 않아요');
    await click(host.querySelector('[role="switch"]')); // 다시 열어 둔다(다른 테스트에 남기지 않게)
  });

  it('참가 마감 스위치는 결과 확정 뒤에는 잠긴다', async () => {
    getApi().mock!.setScenario('published');
    await visit('/c/ch-autumn/settings');
    expect((host.querySelector('[role="switch"]') as HTMLButtonElement).disabled).toBe(true);
  });
});

describe('OP2', () => {
  it('보내지 않는 "P4 진단 안내" 버튼이 없다', async () => {
    getApi().mock!.setScenario('running');
    await visit('/c/ch-autumn/participants?filter=unsynced');
    expect(host.textContent).not.toContain('P4 진단 안내를 보낼 수 있어요');
    const row = Array.from(host.querySelectorAll('button.rowbtn'))[0];
    await click(row);
    expect(btn('P4 진단 안내')).toBeUndefined();
  });

  it('요약 수치를 확인하지 못하면 0 이 아니라 "확인 못 함"', async () => {
    getApi().mock!.setScenario('running');
    const s = await getApi().summary('ch-autumn');
    vi.spyOn(getApi(), 'summary').mockResolvedValue({ ...s, openReviews: null, unconfirmedMeals: null, todaySyncRate: null, syncRateFailed: true });
    const t = await visit('/c/ch-autumn/participants');
    expect(t).toContain('확인 못 함');
    expect(t).not.toContain('최종 확정 가능');
  });
});

describe('로그아웃', () => {
  it('signOut 이 있으면 메뉴에 로그아웃 버튼을 두고 누르면 부른다', async () => {
    const api = getApi() as { signOut?: () => Promise<void> };
    const fn = vi.fn(async () => {});
    api.signOut = fn;
    try {
      await visit('/');
      await click(btn('로그아웃'));
      expect(fn).toHaveBeenCalledTimes(1);
    } finally { delete api.signOut; }
  });
});
