-- AI 분석 결과 저장을 한 트랜잭션·조건부로(리뷰 M-4).
-- 전에는 Edge analyze-meal 이 끼니 상태를 한 번 읽고 수 초 걸리는 AI 호출 뒤 조건 없이
-- meal_items insert → meals update(status=draft) 를 따로 보냈다. 그 사이 사용자가 검색으로 직접 확정했으면
-- confirmed 가 draft 로 되돌아가고 AI 항목이 덧붙어, 다시 확정하지 않으면 09:00 자동 확정(max(M_p, 1.3×AI))으로 큰 값이 들어갔다.
-- 이제 Edge 는 이 함수 하나만 부른다: 끼니 행을 잠그고 아직 captured 일 때만 항목·상태·AI kcal 을 저장하고 그날을 다시 계산한다.
-- 저장했으면 true, 그 사이 상태가 바뀌었으면(확정·삭제 등) 아무것도 바꾸지 않고 false.

create or replace function save_meal_draft(p_meal uuid, p_status meal_status, p_engine ai_engine, p_ai_kcal numeric, p_items jsonb)
  returns boolean language plpgsql security definer set search_path = public as $$
declare m meals;
begin
  if p_status not in ('draft', 'failed') then raise exception 'status must be draft or failed' using errcode = 'PT422'; end if;
  select * into m from meals where id = p_meal for update;
  if not found or m.status <> 'captured' then return false; end if;

  insert into meal_items (meal_id, name_candidates, chosen_name, food_code, input_type, count, portion_bucket, portion_multiplier,
    confidence, match_score, needs_check, ai_kcal, has_broth, serving_kcal, candidate_kcal, candidate_food_codes,
    ai_single_piece, ai_piece_guard)
  select m.id, coalesce(x.name_candidates, '{}'), x.chosen_name, x.food_code, 'ai', coalesce(x.count, 1), x.portion_bucket,
    coalesce(x.portion_multiplier, 1), x.confidence, x.match_score, coalesce(x.needs_check, false), x.ai_kcal,
    coalesce(x.has_broth, false), x.serving_kcal, coalesce(x.candidate_kcal, '{}'), coalesce(x.candidate_food_codes, '{}'),
    coalesce(x.ai_single_piece, false), coalesce(x.ai_piece_guard, false)
  from jsonb_populate_recordset(null::meal_items, coalesce(p_items, '[]')) x;

  update meals set status = p_status, ai_kcal = p_ai_kcal, engine = p_engine where id = m.id;
  -- 초안은 잠정 점수에 max(M, 1.3×AI)로 산입되므로 바로 재계산
  perform recompute_day(m.participant_id, m.local_date);
  return true;
end $$;

revoke execute on function save_meal_draft(uuid, meal_status, ai_engine, numeric, jsonb) from public, anon, authenticated;
grant execute on function save_meal_draft(uuid, meal_status, ai_engine, numeric, jsonb) to service_role;
