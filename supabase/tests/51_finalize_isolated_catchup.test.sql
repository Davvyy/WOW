-- 확정 배치: 참가자 한 명의 오류가 다른 참가자의 확정을 막지 않고, 놓친 날을 따라잡는다.
-- 실패는 감사 로그(finalize_failed)에 남고, 그 참가자는 다음 실행에서 다시 확정된다.
begin;
create function tests_fail_for() returns trigger language plpgsql as $$
begin
  if new.participant_id = current_setting('tests.fail_pid')::uuid and new.is_final then
    raise exception 'test: boom' using errcode = '22003';
  end if;
  return new;
end $$;
create trigger tests_fail_for before insert or update on daily_scores for each row execute function tests_fail_for();

do $$
declare
  ji uuid := tests.pid('지수');
  ch uuid := (select challenge_id from participants where id = tests.pid('지수'));
  other uuid;
begin
  select id into other from participants where challenge_id = ch and id <> ji and status = 'active' and check_start <= '2026-10-14' order by id limit 1;
  perform tests.ok(other is not null, '같은 챌린지의 다른 참가자');
  delete from daily_scores where participant_id in (ji, other) and local_date >= '2026-10-14';
  perform set_config('tests.fail_pid', ji::text, true);

  perform run_finalize('2026-10-15 09:00+09');
  perform tests.ok(coalesce((select is_final from daily_scores where participant_id = other and local_date = '2026-10-14'), false),
    '다른 참가자 10.14 는 확정');
  perform tests.ok(not coalesce((select is_final from daily_scores where participant_id = ji and local_date = '2026-10-14'), false),
    '오류 난 참가자 10.14 는 확정 안 됨');
  perform tests.ok(exists (select 1 from audit_logs where challenge_id = ch and action = 'finalize_failed'
    and target ->> 'participant_id' = ji::text and target ->> 'local_date' = '2026-10-14'), '실패가 감사 로그에 남음');
  perform tests.ok(exists (select 1 from leaderboard_snapshots where challenge_id = ch and local_date = '2026-10-14' and is_final),
    '순위표는 만들어짐');

  -- 오류가 사라진 뒤 10.15 실행을 건너뛰고 10.16 실행: 10.14(재시도)·10.15(놓친 날) 모두 확정
  perform set_config('tests.fail_pid', '00000000-0000-0000-0000-000000000000', true);
  perform run_finalize('2026-10-17 09:00+09');
  perform tests.ok((select is_final from daily_scores where participant_id = ji and local_date = '2026-10-14'), '다음 실행에서 10.14 재시도 확정');
  perform tests.ok((select is_final from daily_scores where participant_id = ji and local_date = '2026-10-15'), '놓친 10.15 도 확정');
  perform tests.ok((select is_final from daily_scores where participant_id = ji and local_date = '2026-10-16'), '어제 10.16 확정');
  perform tests.ok((select is_final from daily_scores where participant_id = other and local_date = '2026-10-15'), '다른 참가자 놓친 10.15 확정');
end $$;
rollback;

-- 7일보다 오래된 날은 따라잡지 않는다(범위 제한)
begin;
do $$
declare
  ji uuid := tests.pid('지수');
begin
  delete from daily_scores where participant_id = ji and local_date >= '2026-10-08';
  perform run_finalize('2026-10-20 09:00+09');
  perform tests.ok((select is_final from daily_scores where participant_id = ji and local_date = '2026-10-13'), '7일 안(10.13) 확정');
  perform tests.ok(not exists (select 1 from daily_scores where participant_id = ji and local_date = '2026-10-12' and is_final), '7일 밖(10.12)은 건드리지 않음');
end $$;
rollback;
