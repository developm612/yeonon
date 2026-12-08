-- =====================================================================
-- 29번(얼리 멤버 적용 범위) 되돌리기. 여러 번 실행해도 된다.
--   - 가입하면 얼리 멤버(기본값 true, 기간 없음) 규칙으로 돌아간다 (10번).
--   - _bak29_profiles에 있는 회원은 29번 실행 직전 값(early_member, early_member_until)으로 되돌린다.
--   - 29번 뒤에 가입한 회원(백업에 없음)은 그대로 둔다 — 예전처럼 모두 얼리 멤버로 만들려면 맨 아래 주석을 푼다.
--   - _bak29_profiles는 지우지 않는다 (확인이 끝나면 직접 drop).
--   - 'Early member' 프로모션과 예약 가격 기록은 29번이 건드리지 않았으므로 되돌릴 것이 없다.
-- =====================================================================

-- 기본값
alter table public.profiles
  alter column early_member set default true,
  alter column early_member_until drop default;

-- 백업 값으로 (백업이 있을 때만)
do $$
begin
  if to_regclass('public._bak29_profiles') is not null then
    update public.profiles p
       set early_member = b.early_member, early_member_until = b.early_member_until
      from public._bak29_profiles b
     where b.id = p.id
       and (p.early_member is distinct from b.early_member or p.early_member_until is distinct from b.early_member_until);
  end if;
end;
$$;

-- 대기자 연결: 18번 그대로 (같은 이메일로 가입하면 얼리 멤버)
create or replace function public.link_waitlist_email(p_user uuid, p_email text)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  n integer;
begin
  if p_user is null or nullif(btrim(coalesce(p_email, '')), '') is null then
    return 0;
  end if;
  update public.waitlist_imports
     set joined_user_id = p_user, joined_at = now()
   where email = lower(btrim(p_email)) and joined_user_id is null;
  get diagnostics n = row_count;
  if n > 0 then
    update public.profiles set early_member = true where id = p_user and not early_member;
  end if;
  return n;
end;
$$;

revoke execute on function public.link_waitlist_email(uuid, text) from public, anon, authenticated;

-- 기준 시각 함수 (기본값이 더 이상 쓰지 않는다)
drop function if exists public.early_member_signup_cutoff();
drop function if exists public.early_member_ends_at();

-- (선택) 29번 뒤에 가입해 얼리 멤버가 아닌 회원도 예전 규칙대로 얼리 멤버로:
-- update public.profiles p set early_member = true
--  where not p.early_member and not exists (select 1 from public._bak29_profiles b where b.id = p.id);

-- 확인
select early_member, early_member_until, count(*) from public.profiles group by 1, 2 order by 1, 2;
