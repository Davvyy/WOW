-- 리뷰 M-2: 하향 수정 검토가 무효(void) 판정되면 그 끼니는 잠겨 다시 낮출 수 없다.
-- 리뷰 M-3: 발표(published)된 챌린지의 끼니는 확정·삭제·건너뜀으로 바꿀 수 없다(docs/03 O-10).
begin;
do $$
declare
  uid uuid := tests.uid('지수'); r jsonb; ph uuid; m uuid; rv uuid;
  low jsonb := '[{"chosen_name":"샐러드","serving_kcal":300,"eaten":true}]';
begin
  r := create_photo(uid, repeat('6d', 32), 400000, 1568, 1176, '2026-10-13 18:30+09', '2026-10-13 18:30+09'); ph := (r ->> 'photo_id')::uuid;
  perform verify_photo(uid, ph, repeat('6d', 32), 400000, 1568, 1176, '2026-10-13 18:30+09');
  r := create_meal(uid, ph, false, '2026-10-13 18:31+09'); m := (r ->> 'meal_id')::uuid;
  update meals set status = 'draft', ai_kcal = 900 where id = m;

  r := confirm_meal(uid, m, low, (select version from meals where id = m), '2026-10-13 18:40+09');
  select id into rv from reviews where type = 'downward_edit' and target ->> 'meal_id' = m::text and status = 'open';
  perform tests.ok(rv is not null, '900 → 300: downward_edit 검토 열림');

  perform apply_verdict(rv, 'void', false, null, null, '2026-10-13 20:00+09');
  perform tests.eq((select confirmed_kcal from meals where id = m), 900::numeric, '무효 판정: AI 추정값 복원');
  perform tests.ok((select locked_at is not null from meals where id = m), '무효 판정: 끼니 잠김(locked_at)');

  perform tests.throws(format('select confirm_meal(%L, %L, %L::jsonb, %s, ''2026-10-13 20:10+09'')', uid, m, low,
    (select version from meals where id = m)), 'PT422', '판정 뒤 다시 낮추기 거부');
  perform tests.eq((select confirmed_kcal from meals where id = m), 900::numeric, '복원값 유지');
end $$;
rollback;

-- dry-run 은 잠그지 않는다
begin;
do $$
declare
  uid uuid := tests.uid('지수'); r jsonb; ph uuid; m uuid; rv uuid;
begin
  r := create_photo(uid, repeat('6e', 32), 400000, 1568, 1176, '2026-10-13 18:30+09', '2026-10-13 18:30+09'); ph := (r ->> 'photo_id')::uuid;
  perform verify_photo(uid, ph, repeat('6e', 32), 400000, 1568, 1176, '2026-10-13 18:30+09');
  r := create_meal(uid, ph, false, '2026-10-13 18:31+09'); m := (r ->> 'meal_id')::uuid;
  update meals set status = 'draft', ai_kcal = 900 where id = m;
  r := confirm_meal(uid, m, '[{"chosen_name":"샐러드","serving_kcal":300}]', (select version from meals where id = m), '2026-10-13 18:40+09');
  select id into rv from reviews where type = 'downward_edit' and target ->> 'meal_id' = m::text;
  perform apply_verdict(rv, 'void', true);
  perform tests.ok((select locked_at is null from meals where id = m), 'dry-run: 잠그지 않음');
  perform apply_verdict(rv, 'approve', false);
  perform tests.ok((select locked_at is null from meals where id = m), '승인 판정: 잠그지 않음');
end $$;
rollback;

-- 발표 뒤 끼니 변경 거부
begin;
do $$
declare
  uid uuid := tests.uid('지수'); ji uuid := tests.pid('지수'); ch uuid; r jsonb; ph uuid; m uuid;
begin
  select challenge_id into ch from participants where id = ji;
  r := create_photo(uid, repeat('6f', 32), 400000, 1568, 1176, '2026-10-20 12:30+09', '2026-10-20 12:30+09'); ph := (r ->> 'photo_id')::uuid;
  perform verify_photo(uid, ph, repeat('6f', 32), 400000, 1568, 1176, '2026-10-20 12:30+09');
  r := create_meal(uid, ph, false, '2026-10-20 12:31+09'); m := (r ->> 'meal_id')::uuid;
  update meals set status = 'draft', ai_kcal = 500 where id = m;
  r := confirm_meal(uid, m, '[{"chosen_name":"비빔밥","serving_kcal":600}]', (select version from meals where id = m), '2026-10-20 12:40+09');
  perform tests.eq((r ->> 'confirmed_kcal')::numeric, 600::numeric, '진행 중: 확정 가능');

  update challenges set status = 'published' where id = ch;
  perform tests.throws(format('select confirm_meal(%L, %L, ''[{"chosen_name":"비빔밥","serving_kcal":400}]'', %s, ''2026-10-20 13:00+09'')',
    uid, m, (select version from meals where id = m)), 'PT422', '발표 뒤 확정 수정 거부', '%발표%');
  perform tests.throws(format('select delete_meal(%L, %L, ''2026-10-20 13:00+09'')', uid, m), 'PT422', '발표 뒤 삭제 거부', '%발표%');
  perform tests.throws(format('select skip_meal(%L, %L, ''2026-10-21'', ''lunch'', ''2026-10-21 13:00+09'')', uid, ji), 'PT422', '발표 뒤 건너뜀 거부', '%발표%');
  perform tests.eq((select confirmed_kcal from meals where id = m), 600::numeric, '발표 뒤 값 그대로');

  update challenges set status = 'closing' where id = ch;
  perform tests.ok((delete_meal(uid, m, '2026-10-20 13:00+09') ->> 'deleted')::int >= 1, '발표 전(closing)에는 삭제 가능');
end $$;
rollback;
