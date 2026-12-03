-- 입력값 범위: 참가자 한 명의 터무니없는 숫자가 점수 계산을 넘치게 하지 못하게(리뷰 H-1 남은 부분, docs/02 D86).
-- 확정 배치 격리·따라잡기는 20261203000100 에서 했다. 여기서는 넘침의 원인 자체를 막는다.
--
-- 1. confirm_meal(원본: 20261004000700_confirm_keeps_item_detail.sql) — 바꾼 것은 두 군데뿐, 나머지는 그대로.
--    a. 항목 범위 확인(PT422): 1인분 kcal 0~20,000, 먹은 비율(bite_fraction) 0~1, 개수 1~1,000(분량 배수는 이미 표 CHECK 0.1~3 이 23514 로 막는다).
--       끼니 합계 30,000 kcal 초과도 거부. 실제 끼니(대용량 포장 상품 한 통, 뷔페 한 끼)를 넉넉히 넘는 값이다.
--    b. 발표·보관·취소된 챌린지의 끼니는 바꾸지 않는다(PT422, 리뷰 M-3, docs/03 O-10 "발표 뒤 번복 없음").
--       판정 helper meal_frozen() 은 20261203000400 의 delete_meal·skip_meal 도 쓴다.
-- 2. CHECK 제약(이미 있는 행이 어길 수 있어 NOT VALID 로 걸고, 어기는 행이 없으면 바로 VALIDATE):
--    meal_items serving_kcal·bite_fraction·count·confirmed_kcal, activity_sessions.steps_in_range ≥ 0(리뷰 L-5).
-- 3. challenge_rules CHECK: 0 나눗셈(T=0)·음수 규칙값을 막는다(운영자가 표에 직접 쓰므로 CHECK 로).
-- 4. daily_scores.d_d 를 numeric(7,1) → numeric(12,1). 끼니 수에는 상한이 없어 범위 확인만으로는
--    하루 합계가 100만을 넘지 않는다고 보장할 수 없다. 점수(S_d)는 원래대로 0~150 으로 잘린다.

create or replace function meal_frozen(p_challenge uuid) returns boolean
  language sql stable as $$
  select coalesce((select status in ('published', 'archived', 'cancelled') from challenges where id = p_challenge), false)
$$;

create or replace function confirm_meal(p_user uuid, p_meal uuid, p_items jsonb, p_version int, p_now timestamptz default now())
  returns jsonb language plpgsql as $$
declare
  m meals;
  p participants;
  r challenge_rules;
  it jsonb;
  v_kcal numeric;
  v_total numeric := 0;
  v_serving numeric;
  v_mult numeric;
  v_count int;
  v_bite numeric;
  v_final boolean;
  v_finalized_at timestamptz;
  v_hash text := md5(coalesce(p_items, '[]')::text);
  v_ratio numeric;
  v_flags text[] := '{}';
  v_score daily_scores;
begin
  select * into m from meals where id = p_meal for update;
  if not found then raise exception 'meal not found' using errcode = 'PT404'; end if;
  select * into p from participants where id = m.participant_id;
  if p.user_id is distinct from p_user then raise exception 'not your meal' using errcode = 'PT403'; end if;
  r := engine_rules(p.challenge_id);
  if m.version <> p_version then raise exception 'version mismatch' using errcode = 'PT412'; end if;
  if m.status in ('void', 'skipped') then raise exception 'meal not editable' using errcode = 'PT422'; end if;
  -- (추가) 발표 뒤에는 번복이 없다(docs/03 O-10)
  if meal_frozen(m.challenge_id) then
    raise exception '발표된 챌린지의 기록은 바꿀 수 없어요' using errcode = 'PT422';
  end if;

  select is_final, finalized_at into v_final, v_finalized_at from daily_scores where participant_id = p.id and local_date = m.local_date;
  if m.locked_at is not null or (coalesce(v_final, false) and p_now > coalesce(v_finalized_at, p_now) + r.edit_window) then
    raise exception 'edit window closed' using errcode = 'PT422'; -- 04 T19: 확정 후 48h 초과 수정 거부
  end if;

  if jsonb_typeof(coalesce(p_items, '[]')) <> 'array' then raise exception 'items must be an array' using errcode = 'PT422'; end if;
  for it in select * from jsonb_array_elements(coalesce(p_items, '[]'))
  loop
    v_serving := coalesce((it ->> 'serving_kcal')::numeric, (select kcal from food_db_cache where food_code = it ->> 'food_code'));
    if v_serving is null then raise exception 'item kcal unknown: %', it ->> 'chosen_name' using errcode = 'PT422'; end if;
    -- (추가) 범위 확인
    v_mult := coalesce((it ->> 'portion_multiplier')::numeric, 1);
    v_count := coalesce((it ->> 'count')::int, 1);
    v_bite := coalesce((it ->> 'bite_fraction')::numeric, 1);
    if v_serving not between 0 and 20000 then
      raise exception '1인분 kcal 은 0~20,000 사이여야 해요: %', it ->> 'chosen_name' using errcode = 'PT422';
    end if;
    if v_bite not between 0 and 1 then raise exception 'bite_fraction 은 0~1 사이여야 해요' using errcode = 'PT422'; end if;
    if v_count not between 1 and 1000 then raise exception '개수는 1~1,000 사이여야 해요' using errcode = 'PT422'; end if;
    v_kcal := meal_item_kcal(v_serving, v_mult, v_count, coalesce((it ->> 'broth_off')::boolean, false), v_bite, r);
    if coalesce((it ->> 'eaten')::boolean, true) then v_total := v_total + v_kcal; end if;
  end loop;
  if v_total > 30000 then raise exception '한 끼 kcal 이 너무 커요(30,000 초과)' using errcode = 'PT422'; end if;

  -- 같은 확정값·같은 항목이면 아무것도 바꾸지 않는다(멱등)
  if m.status in ('confirmed', 'auto', 'corrected') and m.confirmed_kcal = v_total
     and m.items_hash is not distinct from v_hash then
    perform confirm_meal_copies(p_user, m, p_items, p_now); -- 같은 내용 재전송으로 앞서 실패한 복사본을 복구한다
    return jsonb_build_object('meal_id', m.id, 'confirmed_kcal', m.confirmed_kcal, 'delta_ratio', m.delta_ratio,
      'version', m.version, 'unchanged', true);
  end if;

  delete from meal_items where meal_id = m.id;
  insert into meal_items (meal_id, name_candidates, chosen_name, food_code, input_type, count, portion_bucket, portion_multiplier,
    broth_off, bite_fraction, eaten, confidence, ai_kcal, confirmed_kcal, serving_kcal, candidate_kcal, candidate_food_codes, has_broth)
  select m.id, coalesce(array(select jsonb_array_elements_text(x -> 'name_candidates')), '{}'), x ->> 'chosen_name', x ->> 'food_code',
    coalesce((x ->> 'input_type')::meal_input_type, 'ai'), coalesce((x ->> 'count')::int, 1), (x ->> 'portion_bucket')::portion_bucket,
    coalesce((x ->> 'portion_multiplier')::numeric, 1), coalesce((x ->> 'broth_off')::boolean, false),
    coalesce((x ->> 'bite_fraction')::numeric, 1), coalesce((x ->> 'eaten')::boolean, true), (x ->> 'confidence')::confidence_level,
    (x ->> 'ai_kcal')::numeric,
    meal_item_kcal(s.serving, coalesce((x ->> 'portion_multiplier')::numeric, 1), coalesce((x ->> 'count')::int, 1),
      coalesce((x ->> 'broth_off')::boolean, false), coalesce((x ->> 'bite_fraction')::numeric, 1), r),
    s.serving,
    case when jsonb_typeof(x -> 'candidate_kcal') = 'array'
      then array(select k::numeric from jsonb_array_elements_text(x -> 'candidate_kcal') k) else '{}' end,
    case when jsonb_typeof(x -> 'candidate_food_codes') = 'array'
      then array(select c from jsonb_array_elements_text(x -> 'candidate_food_codes') c) else '{}' end,
    coalesce((x ->> 'has_broth')::boolean, coalesce((x ->> 'broth_off')::boolean, false))
  from jsonb_array_elements(coalesce(p_items, '[]')) x,
    lateral (select coalesce((x ->> 'serving_kcal')::numeric,
      (select kcal from food_db_cache f where f.food_code = x ->> 'food_code')) as serving) s;

  v_ratio := case when m.ai_kcal > 0 then v_total / m.ai_kcal end;
  update meals set confirmed_kcal = v_total, delta_ratio = v_ratio,
    status = case when coalesce(v_final, false) then 'corrected'::meal_status else 'confirmed'::meal_status end,
    confirmed_at = p_now, version = version + 1, items_hash = v_hash
  where id = m.id returning * into m;

  -- 하향 수정: AI 대비 −50% 초과 → 값 유지 + downward_edit (04 §7 #4)
  if v_ratio is not null and v_ratio < 0.5 then
    perform raise_flag(p.id, m.local_date, 'downward_edit', jsonb_build_object('key', m.id::text, 'meal_id', m.id,
      'ai_kcal', m.ai_kcal, 'confirmed_kcal', v_total), p_now);
    v_flags := v_flags || 'downward_edit'::text;
  end if;

  v_score := recompute_day(p.id, m.local_date, 'user_edit', null, p_user);
  perform confirm_meal_copies(p_user, m, p_items, p_now);
  return jsonb_build_object('meal_id', m.id, 'confirmed_kcal', v_total, 'delta_ratio', v_ratio, 'version', m.version,
    'status', m.status, 'flags', to_jsonb(v_flags), 's_d', v_score.s_d, 'is_final', v_score.is_final);
end $$;

-- ---------------------------------------------------------------- CHECK 제약
-- 걸고 나서 어기는 행이 없으면 VALIDATE(있으면 새 행에만 적용되고 알림만 남긴다)
create or replace function pg_temp.add_check(p_table text, p_name text, p_expr text) returns void
  language plpgsql as $$
begin
  if not exists (select 1 from pg_constraint where conname = p_name and conrelid = p_table::regclass) then
    execute format('alter table %s add constraint %I check (%s) not valid', p_table, p_name, p_expr);
  end if;
  begin
    execute format('alter table %s validate constraint %I', p_table, p_name);
  exception when check_violation then
    raise notice '% : 기존 행이 어겨 NOT VALID 로 둠(새 행만 검사)', p_name;
  end;
end $$;

select pg_temp.add_check('meal_items', 'meal_items_serving_kcal_range', 'serving_kcal is null or serving_kcal between 0 and 20000');
select pg_temp.add_check('meal_items', 'meal_items_bite_fraction_range', 'bite_fraction between 0 and 1');
select pg_temp.add_check('meal_items', 'meal_items_count_max', 'count <= 1000');
select pg_temp.add_check('meal_items', 'meal_items_confirmed_kcal_nonneg', 'confirmed_kcal is null or confirmed_kcal >= 0');
select pg_temp.add_check('activity_sessions', 'activity_sessions_steps_in_range_nonneg', 'steps_in_range >= 0');

-- 규칙값: 나눗셈(T)·자릿수(S_max → s_d numeric(5,1))·비율·배수가 계산 예외를 내지 않는 범위
select pg_temp.add_check('challenge_rules', 'challenge_rules_sane', $c$
  t > 0 and c >= 0 and s_max between 0 and 1000
  and m_min >= 0 and m_ratio between 0 and 5 and f_min >= 0 and f_ratio between 0 and 5
  and auto_confirm between 0 and 10 and nudge_min_m >= 0 and nudge_min_f >= 0 and snack_kcal >= 0
  and steps_cap between 0 and 1000000 and floors_cap between 0 and 10000
  and step_met >= 1 and stair_met >= 1 and sec_per_floor >= 0 and broth_factor between 0 and 1
  and skip_per_day >= 0 and skip_per_week >= 0 and check_days >= 0
  and steps_spike_abs >= 0 and steps_spike_ratio >= 0 and steps_spike_min >= 0
  and late_upload_window >= interval '0' and edit_window >= interval '0' and appeal_window >= interval '0'
$c$);

-- ---------------------------------------------------------------- D_d 자릿수
alter table daily_scores alter column d_d type numeric(12,1);
