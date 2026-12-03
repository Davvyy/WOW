-- 하향 수정(downward_edit) 검토가 무효(void)로 판정되면 그 끼니를 잠근다(meals.locked_at, 리뷰 M-2, docs/02 D87).
-- 전에는 locked_at 을 채우는 곳이 없어, 판정으로 AI 추정값이 복원된 뒤에도 수정 기한 안이면 confirm_meal 로 다시 낮출 수 있었고,
-- 같은 (참가자, 유형, 날짜, 끼니) 검토가 이미 판정 완료로 남아 raise_flag 가 새 검토를 열지 못해(on conflict do nothing)
-- 낮춘 값이 검토·알림 없이 점수에 들어갔다.
-- confirm_meal 은 이미 locked_at 이 있으면 PT422('edit window closed'), delete_meal 은 locked_at·void 판정이면 거부한다.
-- apply_verdict(20261001000300_batch.sql) 본문은 그대로 두고, 판정이 reviews 에 기록되는 순간(트리거)에 잠근다.
-- dry-run 은 reviews 를 바꾸지 않으므로 잠그지 않는다.

create or replace function reviews_void_locks_meal() returns trigger
  language plpgsql security definer set search_path = public as $$
begin
  if new.type = 'downward_edit' and new.status = 'decided' and new.verdict = 'void'
     and (old.status is distinct from 'decided' or old.verdict is distinct from 'void')
     and new.target ? 'meal_id' then
    update meals set locked_at = coalesce(locked_at, coalesce(new.decided_at, now()))
    where id = (new.target ->> 'meal_id')::uuid;
  end if;
  return null;
end $$;

drop trigger if exists reviews_void_locks_meal on reviews;
create trigger reviews_void_locks_meal after update of status, verdict on reviews
  for each row execute function reviews_void_locks_meal();

revoke execute on function reviews_void_locks_meal() from public, anon, authenticated;
