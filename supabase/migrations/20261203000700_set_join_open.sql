-- 운영자가 참가 마감(challenges.join_open, D47)을 열고 닫는 RPC.
-- 열(20261003000200_challenge_kinds.sql)과 참가 거절(join_challenge '참가가 마감된 챌린지예요')은 있었지만 바꿀 길이 없었다.
-- 콘솔: sb.rpc('set_join_open', { p_challenge_id, p_open }) → { challenge_id, join_open }.
-- 집계 마감(closing) 이후·취소된 챌린지는 바꾸지 않는다(PT422). 값이 같으면 그대로 돌려주고 감사 로그를 남기지 않는다.

create or replace function set_join_open(p_challenge_id uuid, p_open boolean) returns jsonb
  language plpgsql security definer set search_path = public as $$
declare ch challenges;
begin
  perform require_operator(p_challenge_id);
  if p_open is null then raise exception 'p_open 이 비었어요' using errcode = 'PT422'; end if;
  select * into ch from challenges where id = p_challenge_id for update;
  if not found then raise exception '챌린지를 찾지 못했어요' using errcode = 'PT404'; end if;
  if ch.status in ('closing', 'published', 'archived', 'cancelled') then
    raise exception '끝났거나 취소된 챌린지는 참가 마감을 바꿀 수 없어요' using errcode = 'PT422';
  end if;
  if ch.join_open is distinct from p_open then
    update challenges set join_open = p_open where id = p_challenge_id;
    perform write_audit(p_challenge_id, auth.uid(), 'operator', 'join_open', jsonb_build_object('open', p_open),
      jsonb_build_object('open', ch.join_open), jsonb_build_object('open', p_open));
  end if;
  return jsonb_build_object('challenge_id', p_challenge_id, 'join_open', p_open);
end $$;

revoke execute on function set_join_open(uuid, boolean) from public, anon;
grant execute on function set_join_open(uuid, boolean) to authenticated, service_role;
