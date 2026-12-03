-- 리뷰 M-4: AI 분석 결과 저장(save_meal_draft)은 끼니가 아직 captured 일 때만. 그 사이 사용자가 확정했으면 아무것도 바꾸지 않는다.
begin;
do $$
declare
  uid uuid := tests.uid('지수'); r jsonb; ph uuid; m uuid; m2 uuid;
  ai jsonb := '[{"name_candidates":["김치찌개","된장찌개"],"chosen_name":"김치찌개","food_code":null,"count":1,"portion_bucket":"one",
    "portion_multiplier":1,"confidence":"high","match_score":0.9,"needs_check":false,"ai_kcal":260,"has_broth":true,
    "serving_kcal":260,"candidate_kcal":[260,200],"candidate_food_codes":[null,null],"ai_single_piece":false,"ai_piece_guard":true}]';
begin
  -- 1) captured → draft 저장
  r := create_photo(uid, repeat('8a', 32), 400000, 1568, 1176, '2026-10-13 12:30+09', '2026-10-13 12:30+09'); ph := (r ->> 'photo_id')::uuid;
  perform verify_photo(uid, ph, repeat('8a', 32), 400000, 1568, 1176, '2026-10-13 12:30+09');
  r := create_meal(uid, ph, false, '2026-10-13 12:31+09'); m := (r ->> 'meal_id')::uuid;
  perform tests.eq((select status::text from meals where id = m), 'captured', '시작: captured');
  perform tests.ok(save_meal_draft(m, 'draft', 'gemini', 260, ai), 'captured 끼니: 저장');
  perform tests.eq((select array[status::text, engine::text, ai_kcal::text] from meals where id = m), array['draft', 'gemini', '260'], '상태·엔진·AI kcal');
  perform tests.eq((select array[chosen_name, input_type::text, serving_kcal::text, has_broth::text, ai_piece_guard::text]
    from meal_items where meal_id = m), array['김치찌개', 'ai', '260', 'true', 'true'], '항목 저장');
  perform tests.eq((select name_candidates from meal_items where meal_id = m), array['김치찌개', '된장찌개'], '후보 이름 배열');
  perform tests.eq((select candidate_kcal from meal_items where meal_id = m), array[260, 200]::numeric[], '후보 kcal 배열');

  -- 2) 분석 중 사용자가 직접 확정 → 분석 결과는 버린다
  r := create_photo(uid, repeat('8b', 32), 400000, 1568, 1176, '2026-10-13 18:30+09', '2026-10-13 18:30+09'); ph := (r ->> 'photo_id')::uuid;
  perform verify_photo(uid, ph, repeat('8b', 32), 400000, 1568, 1176, '2026-10-13 18:30+09');
  r := create_meal(uid, ph, false, '2026-10-13 18:31+09'); m2 := (r ->> 'meal_id')::uuid;
  r := confirm_meal(uid, m2, '[{"chosen_name":"샐러드","serving_kcal":400,"input_type":"search"}]', (select version from meals where id = m2), '2026-10-13 18:35+09');
  perform tests.ok(not save_meal_draft(m2, 'draft', 'gemini', 900, ai), '확정된 끼니: 저장 안 함(false)');
  perform tests.ok((select status = 'confirmed' and confirmed_kcal = 400 from meals where id = m2), '확정값 그대로');
  perform tests.eq((select count(*)::int from meal_items where meal_id = m2), 1, 'AI 항목이 덧붙지 않음');
  perform tests.ok(not save_meal_draft(m2, 'failed', 'gemini', null, '[]'), '실패 결과도 확정 끼니를 덮지 않음');
  perform tests.ok(not save_meal_draft(gen_random_uuid(), 'draft', 'gemini', 1, '[]'), '없는 끼니(삭제됨): false');
end $$;
-- 앱 사용자는 부를 수 없다(service_role 전용)
select tests.login(tests.uid('지수'));
set local role authenticated;
do $$
begin
  perform tests.throws('select save_meal_draft(gen_random_uuid(), ''draft'', ''gemini'', 1, ''[]'')', '42501', '참가자: 직접 호출 불가');
end $$;
reset role;
rollback;
