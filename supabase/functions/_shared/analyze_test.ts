import { assertEquals, assertRejects, assertThrows } from '@std/assert';
import { analyzeMeal, draftItemRows, type AnalyzeDeps, type FoodMatch } from './analyze.ts';
import { MOCK_LUNCH, MockAdapter } from './ai/mock.ts';
import { MEAL_PROMPT, MEAL_SCHEMA, parseMealAnalysis, SchemaError } from './ai/types.ts';
import { selectAdapter } from './ai/select.ts';
import { ClaudeAdapter } from './ai/claude.ts';
import { GeminiAdapter } from './ai/gemini.ts';

// 시드 음식 DB와 같은 값(1인분 kcal)
const DB: Record<string, [string, number]> = {
  흰쌀밥: ['D000001', 310], 김치찌개: ['D000010', 260], 계란말이: ['D000020', 90], 멸치볶음: ['D000030', 20], 배추김치: ['D000040', 10], 김: ['D000050', 70],
  곰탕: ['D000060', 330],
};
const mapFood = (cands: string[]): Promise<FoodMatch> => {
  const hit = cands.find((c) => DB[c]);
  if (!hit) return Promise.resolve({ match: 'none', food_code: null, kcal: null, score: 0.1, chips: [] });
  const [code, kcal] = DB[hit];
  return Promise.resolve({ match: 'auto', food_code: code, kcal, score: 0.9, chips: [{ food_code: code, name: hit, kcal, score: 0.9 }] });
};

function deps(adapter: MockAdapter, saved: unknown[] = [], notified: string[] = []): AnalyzeDeps {
  return {
    adapter,
    loadImage: () => Promise.resolve({ bytes: new Uint8Array([1, 2, 3]), mimeType: 'image/jpeg' }),
    mapFood,
    saveDraft: (_id, r) => { saved.push(r); return Promise.resolve(); },
    notify: (_id, k) => { notified.push(k); return Promise.resolve(); },
    timeoutMs: 50,
  };
}

Deno.test('P7 점심 초안: 6항목 합계 850 (김 포함)', async () => {
  const saved: unknown[] = [], notified: string[] = [];
  const out = await analyzeMeal('m1', deps(new MockAdapter(), saved, notified));
  assertEquals(out.status, 'draft');
  if (out.status === 'draft') {
    assertEquals(out.ai_kcal, 850);
    assertEquals(out.items.length, 6);
    assertEquals(out.items.find((i) => i.chosen_name === '계란말이')?.ai_kcal, 180);
    assertEquals(out.items.find((i) => i.chosen_name === '김치찌개')?.has_broth, true);
    const rice = out.items[0];
    assertEquals(rice.candidates[0], '흰쌀밥'); // 선택 이름이 첫 칩
    assertEquals(rice.candidate_kcal.length, rice.candidates.length);
  }
  assertEquals(notified, ['done']);
});

Deno.test('재시도 1회: 첫 호출 실패 → 두 번째 성공', async () => {
  const a = new MockAdapter(MOCK_LUNCH, 1);
  const out = await analyzeMeal('m1', deps(a));
  assertEquals(out.status, 'draft');
  assertEquals(a.calls, 2);
});

Deno.test('타임아웃·오류 2회 → failed + 실패 알림', async () => {
  const notified: string[] = [];
  const out = await analyzeMeal('m1', deps(new MockAdapter(MOCK_LUNCH, 0, 200), [], notified));
  assertEquals(out, { status: 'failed', reason: 'timeout_or_error', attempts: 2 });
  assertEquals(notified, ['failed']);
});

Deno.test('is_food=false → failed(not_food) → P6 검색 폴백', async () => {
  const out = await analyzeMeal('m1', deps(new MockAdapter({ is_food: false, items: [] })));
  assertEquals(out.status === 'failed' && out.reason, 'not_food');
});

Deno.test('분량 구간·개수·미매칭 임시값', async () => {
  const out = await analyzeMeal('m1', deps(new MockAdapter({
    is_food: true,
    items: [
      { name_candidates: ['흰쌀밥'], count: 1, portion_bucket: 'large', has_broth: false, confidence: 'high' },
      { name_candidates: ['정체불명 요리'], count: 1, portion_bucket: 'one', has_broth: false, confidence: 'low' },
    ],
  })));
  if (out.status !== 'draft') throw new Error('expected draft');
  assertEquals(out.items[0].ai_kcal, 465); // 곱빼기 ×1.5
  assertEquals(out.items[1].needs_check, true);
  assertEquals(out.items[1].food_code, null);
});

Deno.test('스키마: kcal 숫자 출력은 거부, 8항목 초과는 자름, 코드펜스 허용', () => {
  assertThrows(() => parseMealAnalysis({ is_food: true, items: [{ name_candidates: ['밥 300kcal'], count: 1, portion_bucket: 'one', has_broth: false, confidence: 'high' }] }), SchemaError);
  assertThrows(() => parseMealAnalysis({ items: [] }), SchemaError);
  const many = { is_food: true, items: Array.from({ length: 10 }, () => MOCK_LUNCH.items[0]) };
  assertEquals(parseMealAnalysis(many).items.length, 8);
  assertEquals(parseMealAnalysis('```json\n{"is_food":false,"items":[]}\n```').is_food, false);
});

Deno.test('어댑터 선택: 키 없으면 mock, 키 있으면 해당 엔진', () => {
  assertEquals(selectAdapter(() => undefined).engine, 'mock');
  assertEquals(selectAdapter((k) => ({ GEMINI_API_KEY: 'x' } as Record<string, string>)[k]).engine, 'gemini');
  assertEquals(selectAdapter((k) => ({ AI_ENGINE: 'claude', ANTHROPIC_API_KEY: 'x' } as Record<string, string>)[k]).engine, 'claude');
});

Deno.test('Claude 어댑터: tool_use 입력을 그대로 반환(요청 형식 확인)', async () => {
  let sent: Record<string, unknown> = {};
  const fake: typeof fetch = (_u, init) => {
    sent = JSON.parse(String(init?.body));
    return Promise.resolve(new Response(JSON.stringify({ content: [{ type: 'tool_use', name: 'report_meal', input: MOCK_LUNCH }] })));
  };
  const a = new ClaudeAdapter({ apiKey: 'k', fetchImpl: fake });
  const raw = await a.analyze({ bytes: new Uint8Array([1]), mimeType: 'image/jpeg' }, { signal: new AbortController().signal });
  assertEquals(parseMealAnalysis(raw).items.length, 6);
  assertEquals((sent.tool_choice as { name: string }).name, 'report_meal');
});

Deno.test('Gemini 어댑터: responseSchema 요청·텍스트 JSON 파싱', async () => {
  let url = '';
  const fake: typeof fetch = (u, init) => {
    url = String(u);
    const b = JSON.parse(String(init?.body));
    assertEquals(b.generationConfig.responseMimeType, 'application/json');
    return Promise.resolve(new Response(JSON.stringify({ candidates: [{ content: { parts: [{ text: JSON.stringify(MOCK_LUNCH) }] } }] })));
  };
  const a = new GeminiAdapter({ vertex: { project: 'p', location: 'asia-northeast3', accessToken: 't' }, fetchImpl: fake });
  const raw = await a.analyze({ bytes: new Uint8Array([1]), mimeType: 'image/jpeg' }, { signal: new AbortController().signal });
  assertEquals(parseMealAnalysis(raw).items.length, 6);
  assertEquals(url.startsWith('https://asia-northeast3-aiplatform.googleapis.com/'), true);
  await assertRejects(() => new GeminiAdapter({ apiKey: 'k', fetchImpl: () => Promise.resolve(new Response('', { status: 503 })) })
    .analyze({ bytes: new Uint8Array([1]), mimeType: 'image/jpeg' }, { signal: new AbortController().signal }));
});

Deno.test('Gemini 어댑터: 기본 모델은 새 키로도 쓸 수 있는 gemini-3.5-flash-lite, GEMINI_MODEL 로 바꿀 수 있다', () => {
  assertEquals(
    new GeminiAdapter({ apiKey: 'k' }).url(),
    'https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent',
  );
  assertEquals(new GeminiAdapter({ apiKey: 'k', model: 'gemini-3.8-flash' }).url().includes('/models/gemini-3.8-flash:'), true);
});

Deno.test('AI 인분 예측(servings, 0.1 단위): 배수·ai_kcal 에 쓰고, 범위 밖은 0.1~3.0 으로, 없으면 분량 구간으로', async () => {
  const out = await analyzeMeal('m1', deps(new MockAdapter({
    is_food: true,
    items: [
      { name_candidates: ['흰쌀밥'], count: 1, servings: 1.2, has_broth: false, confidence: 'high' },
      { name_candidates: ['김치찌개'], count: 1, servings: 0.04, has_broth: true, confidence: 'high' },
      { name_candidates: ['곰탕'], count: 1, servings: 7, has_broth: true, confidence: 'high' },
      { name_candidates: ['계란말이'], count: 1, servings: 1.26, has_broth: false, confidence: 'high' },
      { name_candidates: ['김'], count: 1, portion_bucket: 'large', has_broth: false, confidence: 'high' },
    ],
  })));
  if (out.status !== 'draft') throw new Error('expected draft');
  assertEquals(out.items.map((i) => i.portion_multiplier), [1.2, 0.1, 3, 1.3, 1.5]);
  assertEquals(out.items[0].ai_kcal, 372); // 310 × 1.2
  assertEquals(out.items.map((i) => i.portion_bucket), ['one', 'half', 'large', 'large', 'large']);
});

Deno.test('스키마·프롬프트: servings 를 요구한다', () => {
  const item = MEAL_SCHEMA.properties.items.items;
  assertEquals((item.required as readonly string[]).includes('servings'), true);
  assertEquals(MEAL_PROMPT.includes('servings'), true);
});

// 가공식품(D63): 포장 상품은 상품 행(1개 kcal)으로, 일반 음식 매칭에는 상품이 섞이지 않는다
const PRODUCTS: Record<string, [string, number]> = { 칙촉: ['P101-103000100-5334', 150.3], '롯데 칙촉': ['P101-103000100-5334', 150.3] };
function productDeps(adapter: MockAdapter, calls: [string[], boolean][]): AnalyzeDeps {
  return {
    ...deps(adapter),
    mapFood: (cands: string[], packaged = false): Promise<FoodMatch> => {
      calls.push([cands, packaged]);
      const hit = packaged ? cands.find((c) => PRODUCTS[c]) : undefined;
      if (!hit) return mapFood(cands);
      const [code, kcal] = PRODUCTS[hit];
      return Promise.resolve({ match: 'auto', food_code: code, kcal, score: 1, chips: [{ food_code: code, name: '칙촉', kcal, score: 1 }] });
    },
  };
}

Deno.test('포장 상품: 칙촉 2개 → 상품 행, ai_kcal = 1개 kcal × 개수(servings)', async () => {
  const calls: [string[], boolean][] = [];
  const out = await analyzeMeal('m1', productDeps(new MockAdapter({
    is_food: true,
    items: [{ name_candidates: ['롯데 칙촉', '칙촉', '초코칩쿠키'], count: 1, servings: 2, has_broth: false, confidence: 'high', packaged: true }],
  }), calls));
  if (out.status !== 'draft') throw new Error('expected draft');
  const it = out.items[0];
  assertEquals([it.food_code, it.chosen_name, it.serving_kcal, it.portion_multiplier, it.ai_kcal], ['P101-103000100-5334', '칙촉', 150.3, 2, 300.6]);
  assertEquals(calls.every(([, p]) => p), true, '포장 상품 항목은 모든 매핑을 상품 먼저로');
});

Deno.test('포장 상품이 아니면 상품으로 매핑하지 않는다(packaged 기본 false)', async () => {
  const calls: [string[], boolean][] = [];
  const out = await analyzeMeal('m1', productDeps(new MockAdapter({
    is_food: true,
    items: [{ name_candidates: ['칙촉'], count: 1, servings: 1, has_broth: false, confidence: 'high' }],
  }), calls));
  if (out.status !== 'draft') throw new Error('expected draft');
  assertEquals(out.items[0].food_code, null);
  assertEquals(calls.some(([, p]) => p), false);
});

Deno.test('스키마·프롬프트: 항목별 packaged(포장 상품), 없으면 false', () => {
  const item = MEAL_SCHEMA.properties.items.items;
  assertEquals(item.properties.packaged, { type: 'boolean' });
  assertEquals((item.required as readonly string[]).includes('packaged'), true);
  assertEquals(MEAL_PROMPT.includes('packaged'), true);
  const base = { name_candidates: ['칙촉'], count: 1, servings: 1, has_broth: false, confidence: 'high' };
  const parsed = parseMealAnalysis({ is_food: true, items: [{ ...base, packaged: true }, base, { ...base, packaged: 'yes' }] });
  assertEquals(parsed.items.map((i) => i.packaged), [true, false, false]);
});

Deno.test('스키마: 포장 상품 이름의 용량·중량은 떼어 내고, kcal 숫자는 거부', () => {
  const item = (names: string[]) => ({ is_food: true, items: [{ name_candidates: names, count: 1, servings: 1, has_broth: false, confidence: 'high' }] });
  assertEquals(parseMealAnalysis(item(['새우깡 90g', '농심 새우깡(90g)'])).items[0].name_candidates, ['새우깡', '농심 새우깡']);
  assertEquals(parseMealAnalysis(item(['콜라 1.5L'])).items[0].name_candidates, ['콜라']);
  assertEquals(parseMealAnalysis(item(['새우깡 90g', '새우깡'])).items[0].name_candidates, ['새우깡'], '떼고 같아진 이름은 하나로');
  assertEquals(parseMealAnalysis(item(['1등급 한우', '2인분 피자'])).items[0].name_candidates, ['1등급 한우', '2인분 피자'], '단위 아닌 숫자는 그대로');
  assertEquals(parseMealAnalysis(item(['3겹살 구이', '홍삼 진액 10ml 스틱'])).items[0].name_candidates, ['3겹살 구이', '홍삼 진액 스틱']);
  assertThrows(() => parseMealAnalysis(item(['90g'])), SchemaError);
  assertThrows(() => parseMealAnalysis(item(['밥 300kcal'])), SchemaError);
  assertThrows(() => parseMealAnalysis(item(['밥 300 칼로리'])), SchemaError);
});

// '몇 개입'(D64): 끼니 주인이 개입 수를 넣은 상품이면 1개 kcal(piece_kcal) × servings, 없으면 그대로
const CHIC = 'P101-103000100-5334';
const chicItem = (servings: number, packaged = true) => ({
  is_food: true,
  items: [
    { name_candidates: ['롯데 칙촉', '칙촉'], count: 1, servings, has_broth: false, confidence: 'high', packaged },
    { name_candidates: ['흰쌀밥'], count: 1, servings: 1, has_broth: false, confidence: 'high', packaged: false },
  ],
});

Deno.test('개입 수가 있는 포장 상품: 1개 kcal × servings', async () => {
  const asked: string[][] = [];
  const d: AnalyzeDeps = {
    ...productDeps(new MockAdapter(chicItem(3)), []),
    productPieces: (codes) => {
      asked.push(codes);
      return Promise.resolve({ [CHIC]: { pieces: 24, piece_g: 7.5, piece_kcal: 37.6 } });
    },
  };
  const out = await analyzeMeal('m1', d);
  if (out.status !== 'draft') throw new Error('expected draft');
  const [chic, rice] = out.items;
  assertEquals([chic.food_code, chic.serving_kcal, chic.portion_multiplier, chic.ai_kcal], [CHIC, 37.6, 3, 112.8]);
  assertEquals(chic.candidate_kcal, [37.6], '후보 칩 kcal 도 1개 단위');
  assertEquals([rice.food_code, rice.serving_kcal, rice.ai_kcal], ['D000001', 310, 310], '음식 항목은 그대로');
  assertEquals(out.ai_kcal, 422.8);
  assertEquals(asked, [[CHIC]], '포장 상품 항목의 코드만 한 번에 묻는다');
});

Deno.test('개입 수가 없으면 1회분 그대로, 포장 상품이 없으면 묻지 않는다', async () => {
  let calls = 0;
  const pieces = () => { calls++; return Promise.resolve({}); };
  const out = await analyzeMeal('m1', { ...productDeps(new MockAdapter(chicItem(2)), []), productPieces: pieces });
  if (out.status !== 'draft') throw new Error('expected draft');
  assertEquals([out.items[0].serving_kcal, out.items[0].ai_kcal, out.ai_kcal], [150.3, 300.6, 610.6]);
  assertEquals(calls, 1);
  const dish = await analyzeMeal('m1', { ...productDeps(new MockAdapter(chicItem(2, false)), []), productPieces: pieces });
  if (dish.status !== 'draft') throw new Error('expected draft');
  assertEquals(dish.items[0].food_code, null, '포장 상품이 아니면 상품 매칭 없음');
  assertEquals(calls, 1, '포장 상품 코드가 없으면 조회하지 않음');
});

Deno.test('프롬프트: 포장 상품 이름은 포장에 적힌 맛·종류까지(홈런볼 초코, 칙촉 오리지널)', () => {
  assertEquals(MEAL_PROMPT.includes('맛·종류'), true);
  assertEquals(MEAL_PROMPT.includes('"홈런볼 초코"'), true);
  assertEquals(MEAL_PROMPT.includes('"칙촉 오리지널"'), true);
});

Deno.test('프롬프트: 포장 상품은 count = 따로 보이는 봉지·포장 수, servings = 한 포장당 양(보통 1.0)', () => {
  assertEquals(MEAL_PROMPT.includes('포장 상품의 count 는 따로 보이는 봉지·포장 수'), true);
  assertEquals(MEAL_PROMPT.includes('servings 는 그 상품 단위 대비 한 포장당 양(보통 1.0'), true);
  assertEquals(MEAL_PROMPT.includes('count 는 1 로 두고'), false);
});

Deno.test('개입 수 조회가 안 되면 1회분 초안 그대로(분석은 계속)', async () => {
  const d: AnalyzeDeps = {
    ...productDeps(new MockAdapter(chicItem(2)), []),
    productPieces: () => Promise.reject(new Error('db down')),
  };
  const out = await analyzeMeal('m1', d);
  if (out.status !== 'draft') throw new Error('expected draft');
  assertEquals([out.items[0].serving_kcal, out.items[0].ai_kcal, out.items[0].candidate_kcal], [150.3, 300.6, [150.3]]);
});

Deno.test('개입 수는 고른 후보에만: 다른 상품 후보의 칩 kcal 은 1회분 그대로', async () => {
  const OTHER = 'P900-000000000-0002';
  const d: AnalyzeDeps = {
    ...deps(new MockAdapter({
      is_food: true,
      items: [{ name_candidates: ['칙촉', '칙촉 브라우니'], count: 1, servings: 1, has_broth: false, confidence: 'high', packaged: true }],
    })),
    mapFood: (cands: string[]): Promise<FoodMatch> => {
      const [code, kcal, name] = cands[0] === '칙촉 브라우니' ? [OTHER, 190, '칙촉 브라우니'] : [CHIC, 150.3, '칙촉'];
      return Promise.resolve({ match: 'auto', food_code: code, kcal, score: 1, chips: [{ food_code: code, name, kcal, score: 1 }] });
    },
    productPieces: () => Promise.resolve({ [CHIC]: { pieces: 24, piece_g: 7.5, piece_kcal: 37.6 }, [OTHER]: { pieces: 10, piece_g: 4, piece_kcal: 19 } }),
  };
  const out = await analyzeMeal('m1', d);
  if (out.status !== 'draft') throw new Error('expected draft');
  assertEquals(out.items[0].candidate_food_codes, [CHIC, OTHER]);
  assertEquals([out.items[0].serving_kcal, out.items[0].candidate_kcal], [37.6, [37.6, 190]]);
});

// 낱개 포장 한 개(D67): 포장 상품이 큰 상자에서 꺼낸 낱개 봉지 하나로 보이면 single_piece=true → 초안 항목에 저장(앱이 '몇 개입' 배너)
Deno.test('스키마·프롬프트: 항목별 single_piece(낱개 포장 한 개), 없으면 false, 포장 상품만', () => {
  const item = MEAL_SCHEMA.properties.items.items;
  assertEquals(item.properties.single_piece, { type: 'boolean' });
  assertEquals((item.required as readonly string[]).includes('single_piece'), true);
  assertEquals(MEAL_PROMPT.includes('single_piece'), true);
  assertEquals(MEAL_PROMPT.includes('낱개 포장'), true);
  const base = { name_candidates: ['칙촉'], count: 1, servings: 1, has_broth: false, confidence: 'high', packaged: true };
  const parsed = parseMealAnalysis({
    is_food: true,
    items: [{ ...base, single_piece: true }, base, { ...base, single_piece: 'yes' }, { ...base, packaged: false, single_piece: true }],
  });
  assertEquals(parsed.items.map((i) => i.single_piece), [true, false, false, false]);
});

Deno.test('낱개 포장 한 개로 본 포장 상품: 초안 항목에 single_piece 저장, 그 밖은 false', async () => {
  const saved: { items: { single_piece: boolean }[] }[] = [];
  const d: AnalyzeDeps = {
    ...productDeps(new MockAdapter({
      is_food: true,
      items: [
        { name_candidates: ['롯데 칙촉', '칙촉'], count: 1, servings: 1, has_broth: false, confidence: 'high', packaged: true, single_piece: true },
        { name_candidates: ['흰쌀밥'], count: 1, servings: 1, has_broth: false, confidence: 'high', packaged: false },
      ],
    }), []),
    saveDraft: (_id, r) => { saved.push(r); return Promise.resolve(); },
  };
  const out = await analyzeMeal('m1', d);
  if (out.status !== 'draft') throw new Error('expected draft');
  assertEquals(out.items.map((i) => i.single_piece), [true, false]);
  assertEquals(saved[0].items.map((i) => i.single_piece), [true, false]);
  assertEquals([out.items[0].serving_kcal, out.items[0].ai_kcal], [150.3, 150.3], 'kcal 은 그대로(1회분) — 앱이 묻는다');
});

// 조각 음식(D73): count 는 따로 담겨 나온 그릇·접시 수. 초밥 12점은 count 11 이 아니라 count 1 · servings 1.2(실제 사례: 1인분 × 11 = 4,983 kcal)
Deno.test('프롬프트: 음식의 count 는 그릇·접시 수(보통 1), 조각 음식은 count=1 · 양은 servings 로', () => {
  assertEquals(MEAL_PROMPT.includes('포장 상품이 아닌 음식의 count 는 따로 담겨 나온 그릇·접시·공기 수(보통 1)'), true);
  assertEquals(MEAL_PROMPT.includes('조각 수를 count 에 넣지 말고 count=1'), true);
  for (const food of ['초밥', '김밥', '만두', '떡', '전', '쿠키', '치킨']) assertEquals(MEAL_PROMPT.includes(food), true, food);
  assertEquals(MEAL_PROMPT.includes('초밥 12점 → count 1, servings 1.2'), true);
  assertEquals(MEAL_PROMPT.includes('만두 20개 한 접시 → count 1, servings 2.0'), true);
  assertEquals(MEAL_PROMPT.includes('김밥 3줄 → count 1, servings 3.0'), true);
});

Deno.test('프롬프트: 달걀·과일·빵처럼 1개 단위로 세는 음식은 개수를 count 에(예 2~3개)', () => {
  assertEquals(MEAL_PROMPT.includes('1개 단위로 세는 음식은 개수를 count 에 그대로'), true);
  assertEquals(MEAL_PROMPT.includes('삶은 달걀 3개 → count 3'), true);
  assertEquals(MEAL_PROMPT.includes('사과 2개 → count 2'), true);
  assertEquals(MEAL_PROMPT.includes('찐빵 2개 → count 2'), true);
  // 포장 상품 규칙(D63·D67)은 그대로
  assertEquals(MEAL_PROMPT.includes('포장 상품의 count 는 따로 보이는 봉지·포장 수'), true);
});

// 조각 수 가드(D73): 음식 항목인데 count ≥ 3 이고 항목 kcal 이 1,500 을 넘으면 조각 수를 그릇 수로 낸 것으로 보고
// count 1 · 배수 = count × 배수 ÷ 10(1인분 ≈ 10조각, 0.1~3.0, 0.1 단위)로 바꾸고 확인 필요 + piece_guard
// [food_code, 1인분 kcal, 1인분 g, 분류] — 가드는 접시 크기(1인분 ≥ 200 g)이거나 이름·분류가 조각 음식일 때만
const PIECE_DB: Record<string, [string, number, number, string]> = {
  초밥_광어: ['D000700', 453, 300, '밥류'], 삶은달걀: ['D000710', 80, 50, '난류'], 갈비찜: ['D000720', 900, 400, '찜류'],
  찐빵: ['D000730', 300, 90, '빵 및 과자류'], 만두_고기: ['D000740', 350, 120, '만두류'], 송편: ['D000750', 400, 100, '떡류'],
};
function pieceDeps(items: unknown[], saved: { items: Record<string, unknown>[] }[] = []): AnalyzeDeps {
  return {
    ...deps(new MockAdapter({ is_food: true, items })),
    mapFood: (cands: string[]): Promise<FoodMatch> => {
      const hit = cands.find((c) => PIECE_DB[c]);
      if (!hit) return mapFood(cands);
      const [code, kcal, serving_g, category] = PIECE_DB[hit];
      return Promise.resolve({ match: 'auto', food_code: code, kcal, serving_g, category, score: 0.9,
        chips: [{ food_code: code, name: hit, kcal, score: 0.9, serving_g, category }] });
    },
    saveDraft: (_id, r) => { saved.push(r as unknown as { items: Record<string, unknown>[] }); return Promise.resolve(); },
  };
}
const dish = (name: string, count: number, extra: Record<string, unknown> = {}) =>
  ({ name_candidates: [name], count, servings: 1, has_broth: false, confidence: 'high', packaged: false, single_piece: false, ...extra });

Deno.test('조각 수 가드: 모둠초밥 count 11 × 453 → count 1 · 1.1인분 498.3, 확인 필요, piece_guard', async () => {
  const saved: { items: Record<string, unknown>[] }[] = [];
  const out = await analyzeMeal('m1', pieceDeps([dish('초밥_광어', 11)], saved));
  if (out.status !== 'draft') throw new Error('expected draft');
  const it = out.items[0];
  assertEquals([it.count, it.portion_multiplier, it.ai_kcal, it.needs_check, it.piece_guard], [1, 1.1, 498.3, true, true]);
  assertEquals(it.portion_bucket, 'one');
  assertEquals(out.ai_kcal, 498.3, '끼니 AI 합계도 바뀐 값');
  assertEquals(saved[0].items[0].piece_guard, true, '초안 저장에 함께');
});

Deno.test('조각 수 가드: 달걀 3개(80) · 큰 음식 2접시(900)는 그대로, piece_guard false', async () => {
  const out = await analyzeMeal('m1', pieceDeps([dish('삶은달걀', 3), dish('갈비찜', 2)]));
  if (out.status !== 'draft') throw new Error('expected draft');
  assertEquals(out.items.map((i) => [i.count, i.portion_multiplier, i.ai_kcal, i.needs_check, i.piece_guard]), [
    [3, 1, 240, false, false],
    [2, 1, 1800, false, false],
  ]);
});

Deno.test('조각 수 가드: 배수는 0.1~3.0 으로(40조각 → 3.0), 포장 상품은 건드리지 않는다', async () => {
  const out = await analyzeMeal('m1', pieceDeps([dish('초밥_광어', 40), dish('초밥_광어', 5, { packaged: true })]));
  if (out.status !== 'draft') throw new Error('expected draft');
  assertEquals(out.items.map((i) => [i.count, i.portion_multiplier, i.ai_kcal, i.piece_guard]), [[1, 3, 1359, true], [5, 1, 2265, false]]);
});

Deno.test('조각 수 가드는 접시 크기·조각 음식만: 찐빵 6개(300 kcal, 90 g)는 그대로', async () => {
  const out = await analyzeMeal('m1', pieceDeps([dish('찐빵', 6)]));
  if (out.status !== 'draft') throw new Error('expected draft');
  assertEquals([out.items[0].count, out.items[0].portion_multiplier, out.items[0].ai_kcal, out.items[0].piece_guard], [6, 1, 1800, false]);
});

Deno.test('조각 수 가드: 만두는 1인분이 작아도(120 g) 이름으로, 송편은 분류(떡류)로, 큰 접시(갈비찜 400 g)는 무게로', async () => {
  const out = await analyzeMeal('m1', pieceDeps([dish('만두_고기', 5), dish('송편', 4), dish('갈비찜', 3)]));
  if (out.status !== 'draft') throw new Error('expected draft');
  assertEquals(out.items.map((i) => [i.count, i.portion_multiplier, i.ai_kcal, i.piece_guard]), [
    [1, 0.5, 175, true],
    [1, 0.4, 160, true],
    [1, 0.3, 270, true],
  ]);
});

Deno.test('조각 수 가드: 후보 칩으로 고른 음식도 그 칩의 무게·분류로 본다(작은 1인분 · 조각 아님 → 그대로)', async () => {
  const d: AnalyzeDeps = {
    ...pieceDeps([dish('호빵', 6)]),
    mapFood: () => Promise.resolve({ match: 'chips', food_code: null, kcal: null, score: 0.3,
      chips: [{ food_code: 'D000730', name: '찐빵', kcal: 300, score: 0.3, serving_g: 90, category: '빵 및 과자류' }] }),
  };
  const out = await analyzeMeal('m1', d);
  if (out.status !== 'draft') throw new Error('expected draft');
  assertEquals([out.items[0].count, out.items[0].ai_kcal, out.items[0].piece_guard], [6, 1800, false]);
});

// 리뷰 M-4: AI 호출 중 사용자가 직접 확정하면 save_meal_draft 가 false — 알림을 보내지 않고 superseded 로 끝낸다
Deno.test('분석 중 끼니가 바뀌면(saveDraft=false) 알림 없이 superseded', async () => {
  const notified: string[] = [];
  const d = { ...deps(new MockAdapter(), [], notified), saveDraft: () => Promise.resolve(false) };
  const out = await analyzeMeal('m1', d);
  assertEquals(out.superseded, true);
  assertEquals(notified, []);
});

Deno.test('저장되면(saveDraft=true) 알림 · superseded 없음', async () => {
  const notified: string[] = [];
  const d = { ...deps(new MockAdapter(), [], notified), saveDraft: () => Promise.resolve(true) };
  const out = await analyzeMeal('m1', d);
  assertEquals(out.superseded, undefined);
  assertEquals(notified, ['done']);
});

Deno.test('draftItemRows: meal_items 칸 이름으로(낱개·조각 가드 포함)', async () => {
  const saved: { items: Parameters<typeof draftItemRows>[0] }[] = [];
  await analyzeMeal('m1', deps(new MockAdapter(), saved as unknown[]));
  const rows = draftItemRows(saved[0].items);
  assertEquals(rows.length, 6);
  assertEquals(Object.keys(rows[0]).sort(), ['ai_kcal', 'ai_piece_guard', 'ai_single_piece', 'candidate_food_codes', 'candidate_kcal',
    'chosen_name', 'confidence', 'count', 'food_code', 'has_broth', 'match_score', 'name_candidates', 'needs_check', 'portion_bucket',
    'portion_multiplier', 'serving_kcal']);
  assertEquals(rows[0].ai_single_piece, saved[0].items[0].single_piece);
});
