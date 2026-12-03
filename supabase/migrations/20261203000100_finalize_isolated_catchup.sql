-- 09:00 확정 배치(run_finalize)가 한 곳의 오류로 전부 멈추지 않고, 놓친 날을 따라잡는다.
-- 원본(20261004001200_finalize_chain.sql)은 모든 챌린지를 한 트랜잭션에서 '어제' 하루만 확정했다.
--   - 참가자 한 명의 계산 오류(숫자 넘침·교착 등)가 그 실행의 모든 챌린지 결과를 되돌렸고,
--   - 실행이 실패한 날은 다음 실행이 다음 날짜만 보므로 영영 확정되지 않았다(마지막 날이면 closing 전환도 빠짐).
-- 바꾼 것
--   1. 참가자 하루 단위로 예외를 격리한다. 실패는 감사 로그(finalize_failed)에 남기고 다음 참가자로 넘어간다.
--      실패한 참가자는 다음 실행이 다시 시도한다(확정되지 않은 날은 계속 대상).
--   2. 순위표 생성·closing 전환도 챌린지 단위로 격리한다.
--   3. 어제만이 아니라 최근 7일(챌린지 기간 안)의 확정 안 된 날을 오래된 날부터 확정한다. 이미 확정된 행은 건너뛴다.
--      순위표는 그날 새로 확정한 사람이 있거나 그날이 어제일 때만 다시 만든다.
-- 확정 한 건의 내용(자동 확정, 다음 날 잠정 재계산, skip_abuse, 기준선)은 원본과 같다.

create or replace function finalize_participant_day(p_participant uuid, p_date date, p_rules challenge_rules, p_now timestamptz)
  returns boolean
  language plpgsql as $$
declare
  p participants;
  res daily_scores;
  v_next_final boolean;
begin
  select * into p from participants where id = p_participant;
  if not found or p_date < p.check_start then return false; end if; -- 참가 전 날짜(D48)
  if exists (select 1 from daily_scores where participant_id = p.id and local_date = p_date and is_final) then return false; end if;
  res := compute_daily_score(p.id, p_date, 'finalize');
  -- 다음 날 대체값이 이 날 칸 kcal 에 기대므로 다음 날 잠정 행도 다시 계산(확정된 다음 날은 그대로)
  select is_final into v_next_final from daily_scores where participant_id = p.id and local_date = p_date + 1;
  if found and not v_next_final then
    perform compute_daily_score(p.id, p_date + 1, 'provisional');
  end if;
  -- 건너뜀 초과 → skip_abuse 플래그(초과분은 이미 M_p, 판정은 경고)
  if (res.breakdown #>> '{intake,skip_over}')::boolean then
    perform raise_flag(p.id, p_date, 'skip_abuse', jsonb_build_object('key', p_date::text), p_now);
  end if;
  -- 개인 점검 기간 마지막 날: 기준선 중앙값(steps_spike 콜드스타트)
  if p_date - p.check_start + 1 = p_rules.check_days then
    update participants set baseline_median_steps = (
      select percentile_cont(0.5) within group (order by greatest(0, a.steps_total - coalesce(a.steps_manual, 0)))::int
      from daily_activity a where a.participant_id = p.id and a.local_date between p.check_start and p_date)
    where id = p.id;
  end if;
  return true;
end $$;

create or replace function run_finalize(p_now timestamptz default now()) returns int
  language plpgsql as $$
declare
  ch challenges;
  r challenge_rules;
  v_yesterday date := kst_date(p_now) - 1;
  d date;
  p record;
  n int := 0;
  n_day int;
begin
  for ch in select * from challenges where status in ('checking', 'running', 'closing')
    and start_date <= v_yesterday and end_date >= v_yesterday - 6
    order by start_date, id
  loop
    r := engine_rules(ch.id);
    for d in select generate_series(greatest(ch.start_date, v_yesterday - 6), least(ch.end_date, v_yesterday), '1 day')::date
    loop
      n_day := 0;
      for p in select id from participants where challenge_id = ch.id and status in ('active', 'record_mode', 'excluded')
        and check_start <= d order by id
      loop
        begin
          if finalize_participant_day(p.id, d, r, p_now) then n_day := n_day + 1; end if;
        exception when others then
          perform write_audit(ch.id, null, 'system', 'finalize_failed',
            jsonb_build_object('participant_id', p.id, 'local_date', d, 'sqlstate', sqlstate, 'error', left(sqlerrm, 300)), null, null);
        end;
      end loop;
      n := n + n_day;
      if n_day > 0 or d = v_yesterday then
        begin
          perform build_leaderboard(ch.id, 'today', d, true, p_now);
          perform build_leaderboard(ch.id, 'cumulative', d, true, p_now);
        exception when others then
          perform write_audit(ch.id, null, 'system', 'finalize_failed',
            jsonb_build_object('step', 'leaderboard', 'local_date', d, 'sqlstate', sqlstate, 'error', left(sqlerrm, 300)), null, null);
        end;
      end if;
      -- 마지막 날 확정 → Running→Closing (03 §7)
      if d = ch.end_date and ch.status = 'running' then
        update challenges set status = 'closing' where id = ch.id and status = 'running';
        if found then
          perform write_audit(ch.id, null, 'system', 'transition', jsonb_build_object('to', 'closing'), null, null);
          ch.status := 'closing';
        end if;
      end if;
    end loop;
  end loop;
  return n;
end $$;

revoke all on function finalize_participant_day(uuid, date, challenge_rules, timestamptz) from public, anon, authenticated;
