-- 입력값 범위(리뷰 H-1·L-5): 터무니없는 1인분 kcal·먹은 비율·개수·끼니 합계는 PT422, 표에는 CHECK,
-- 규칙값 0 나눗셈 방지, 하루 합계가 커도 D_d 자릿수가 넘치지 않는다.
begin;
do $$
declare
  uid uuid := tests.uid('지수'); r jsonb; ph uuid; m uuid;
  ok_items jsonb := '[{"chosen_name":"라지 피자 한 판","serving_kcal":2800,"count":1,"portion_multiplier":1,"eaten":true},
                      {"chosen_name":"반찬","serving_kcal":120,"bite_fraction":0.15,"eaten":true}]';
begin
  r := create_photo(uid, repeat('5c', 32), 400000, 1568, 1176, '2026-10-13 12:30+09', '2026-10-13 12:30+09'); ph := (r ->> 'photo_id')::uuid;
  perform verify_photo(uid, ph, repeat('5c', 32), 400000, 1568, 1176, '2026-10-13 12:30+09');
  r := create_meal(uid, ph, false, '2026-10-13 12:31+09'); m := (r ->> 'meal_id')::uuid;
  update meals set status = 'draft', ai_kcal = 800 where id = m;
  perform set_config('tests.meal', m::text, true);

  perform tests.throws(format($q$select confirm_meal(%L, %L, '[{"chosen_name":"x","serving_kcal":1000000}]', %s, '2026-10-13 12:40+09')$q$,
    uid, m, (select version from meals where id = m)), 'PT422', '1인분 100만 kcal 거부');
  perform tests.throws(format($q$select confirm_meal(%L, %L, '[{"chosen_name":"x","serving_kcal":-500}]', %s, '2026-10-13 12:40+09')$q$,
    uid, m, (select version from meals where id = m)), 'PT422', '음수 1인분 kcal 거부');
  perform tests.throws(format($q$select confirm_meal(%L, %L, '[{"chosen_name":"x","serving_kcal":300,"bite_fraction":-1}]', %s, '2026-10-13 12:40+09')$q$,
    uid, m, (select version from meals where id = m)), 'PT422', '음수 먹은 비율 거부');
  perform tests.throws(format($q$select confirm_meal(%L, %L, '[{"chosen_name":"x","serving_kcal":300,"bite_fraction":3}]', %s, '2026-10-13 12:40+09')$q$,
    uid, m, (select version from meals where id = m)), 'PT422', '먹은 비율 1 초과 거부');
  perform tests.throws(format($q$select confirm_meal(%L, %L, '[{"chosen_name":"x","serving_kcal":300,"count":5000}]', %s, '2026-10-13 12:40+09')$q$,
    uid, m, (select version from meals where id = m)), 'PT422', '개수 1,000 초과 거부');
  perform tests.throws(format($q$select confirm_meal(%L, %L, '[{"chosen_name":"x","serving_kcal":20000,"count":2}]', %s, '2026-10-13 12:40+09')$q$,
    uid, m, (select version from meals where id = m)), 'PT422', '끼니 합계 30,000 초과 거부');

  r := confirm_meal(uid, m, ok_items, (select version from meals where id = m), '2026-10-13 12:40+09');
  perform tests.eq((r ->> 'confirmed_kcal')::numeric, 2818::numeric, '실제 있을 법한 큰 끼니(피자 한 판 + 반찬 한 젓가락)는 그대로 확정');
end $$;

-- 표 CHECK
do $$
declare m uuid := current_setting('tests.meal')::uuid;
begin
  perform tests.throws(format('insert into meal_items (meal_id, chosen_name, serving_kcal) values (%L, ''x'', -1)', m), '23514', 'CHECK: 음수 1인분 kcal');
  perform tests.throws(format('insert into meal_items (meal_id, chosen_name, serving_kcal, bite_fraction) values (%L, ''x'', 100, 1.5)', m), '23514', 'CHECK: 먹은 비율 1 초과');
  perform tests.throws(format('insert into meal_items (meal_id, chosen_name, confirmed_kcal) values (%L, ''x'', -100)', m), '23514', 'CHECK: 음수 확정 kcal');
  perform tests.throws(format('update activity_sessions set steps_in_range = -100 where id = (select id from activity_sessions limit 1)'), '23514', 'CHECK: 음수 세션 걸음');
  perform tests.throws(format('update challenge_rules set t = 0 where challenge_id = (select challenge_id from challenge_rules limit 1)'), '23514', 'CHECK: 규칙 T=0(0 나눗셈) 거부');
  perform tests.throws(format('update challenge_rules set broth_factor = -1 where challenge_id = (select challenge_id from challenge_rules limit 1)'), '23514', 'CHECK: 음수 국물 계수 거부');
  perform tests.ok((select bool_and(convalidated) from pg_constraint where conname in ('meal_items_serving_kcal_range', 'meal_items_bite_fraction_range',
    'challenge_rules_sane')), '시드 데이터는 CHECK 를 지킨다(VALIDATE 됨)');
end $$;

-- 하루 합계가 커도(끼니 수에는 상한이 없다) D_d 가 넘치지 않는다: 3만 kcal 끼니 40건 → D_d ≈ −120만
do $$
declare ji uuid := tests.pid('지수'); res daily_scores;
begin
  insert into meals (participant_id, challenge_id, local_date, slot, status, confirmed_kcal, engine)
  select ji, challenge_id, '2026-10-13', 'snack', 'confirmed', 30000, 'none' from participants, generate_series(1, 40) where id = ji;
  delete from daily_scores where participant_id = ji and local_date = '2026-10-13';
  res := compute_daily_score(ji, '2026-10-13', 'provisional');
  perform tests.ok(res.d_d < -1000000, 'D_d 100만 넘어도 저장(numeric(12,1))');
  perform tests.eq(res.s_d, 0::numeric, '점수는 0 으로 잘림');
end $$;
rollback;
