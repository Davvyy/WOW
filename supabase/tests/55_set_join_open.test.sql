-- 참가 마감(D47): 운영자가 set_join_open 으로 열고 닫는다. 닫으면 join_challenge 가 거절, 감사 로그, 끝난 챌린지·비운영자 거절.
begin;
insert into auth.users (id) values ('00000000-0000-4000-a000-00000000e001');
insert into challenges (id, name, status, start_date, end_date, capacity, invite_code, operator_id)
values ('00000000-0000-4000-a000-0000000000d1', '마감 시험', 'recruiting', kst_date() + 7, kst_date() + 34, 30, 'JOINOP',
  (select operator_id from challenges where invite_code = 'K7Q2MD'));
insert into challenge_rules (challenge_id) values ('00000000-0000-4000-a000-0000000000d1');

-- 비운영자(참가자 지수)는 못 바꾼다
select tests.login(tests.uid('지수'));
set local role authenticated;
do $$
begin
  perform tests.throws('select set_join_open(''00000000-0000-4000-a000-0000000000d1'', false)', 'PT403', '비운영자: 참가 마감 변경 불가');
end $$;
reset role;

-- 운영자: 닫기 → 감사 로그, 같은 값이면 그대로
select tests.login((select operator_id from challenges where invite_code = 'K7Q2MD'));
set local role authenticated;
do $$
declare r jsonb; ch uuid := '00000000-0000-4000-a000-0000000000d1';
begin
  r := set_join_open(ch, false);
  perform tests.eq(r, jsonb_build_object('challenge_id', ch, 'join_open', false), '운영자: 닫음 → {challenge_id, join_open:false}');
  r := set_join_open(ch, false);
  perform tests.eq(r ->> 'join_open', 'false', '같은 값: 그대로');
end $$;
reset role;
do $$
declare ch uuid := '00000000-0000-4000-a000-0000000000d1';
begin
  perform tests.ok(not (select join_open from challenges where id = ch), 'join_open = false 저장');
  perform tests.eq((select count(*)::int from audit_logs where challenge_id = ch and action = 'join_open'), 1, '감사 로그 1건(같은 값은 남기지 않음)');
  perform tests.ok((select before = '{"open": true}' and after = '{"open": false}' and actor_role = 'operator'
    and actor_id = (select operator_id from challenges where id = ch)
    from audit_logs where challenge_id = ch and action = 'join_open'), '감사 로그 before·after·actor');
end $$;

-- 닫힌 챌린지 참가 거절
select tests.login('00000000-0000-4000-a000-00000000e001');
set local role authenticated;
do $$
begin
  perform tests.throws('select join_challenge(''{"code":"JOINOP","nickname":"마감객","sex":"F","birth_year":1990,"height_cm":165,"weight_kg":60,"consents":{"terms":true,"sensitive_health":true}}'')',
    'PT403', '닫힌 챌린지 참가 거절', '%참가가 마감된 챌린지예요%');
end $$;
reset role;

-- 다시 열면 참가, 집계 마감(closing) 뒤에는 변경 불가
select tests.login((select operator_id from challenges where invite_code = 'K7Q2MD'));
set local role authenticated;
do $$
begin
  perform tests.eq(set_join_open('00000000-0000-4000-a000-0000000000d1', true) ->> 'join_open', 'true', '운영자: 다시 엶');
end $$;
reset role;
select tests.login('00000000-0000-4000-a000-00000000e001');
set local role authenticated;
do $$
declare r jsonb;
begin
  r := join_challenge('{"code":"JOINOP","nickname":"마감객","sex":"F","birth_year":1990,"height_cm":165,"weight_kg":60,"consents":{"terms":true,"sensitive_health":true}}');
  perform tests.ok(r ->> 'participant_id' is not null, '다시 열면 참가');
end $$;
reset role;
update challenges set status = 'closing' where id = '00000000-0000-4000-a000-0000000000d1';
select tests.login((select operator_id from challenges where invite_code = 'K7Q2MD'));
set local role authenticated;
do $$
begin
  perform tests.throws('select set_join_open(''00000000-0000-4000-a000-0000000000d1'', false)', 'PT422', '집계 마감 뒤 변경 불가');
end $$;
reset role;
rollback;
