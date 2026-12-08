-- =====================================================================
-- 29. 얼리 멤버 적용 범위 (docs/legal-2026-12-15.md)
--   - 2026-12-15 0시(한국 시간) 전에 가입한 회원만 얼리 멤버. 그 뒤 가입자는 얼리 멤버가 아니다.
--   - 얼리 멤버 할인은 2027-01-01 0시(한국 시간)에 끝난다 (profiles.early_member_until).
--     약관 제10조가 "종료 30일 전 공지"를 약속하므로 'Early member' 프로모션 행은 끄지 않는다 —
--     기간이 지나면 promotion_applies()의 early_member_until 조건이 알아서 빼 준다 (11번).
--   - 예약의 가격 기록(bookings 가격 스냅샷)은 그대로다: 그 전에 만든 예약은 만든 당시 가격을 유지한다.
--
-- 이 마이그레이션이 하는 일
--   1) 처음 실행할 때만 profiles의 얼리 멤버 값을 _bak29_profiles에 백업 (RLS 켜고 회원 권한 없음)
--   2) 기준 시각 함수: early_member_signup_cutoff() = 2026-12-15 00:00 KST, early_member_ends_at() = 2027-01-01 00:00 KST
--   3) profiles.early_member 기본값: 기준 시각 전이면 true, 지나면 false
--      (이 파일을 12-15 전에 실행해도 약관 문구 "12-15 이전에 가입한 회원"과 어긋나지 않게 — 12-15부터는 언제나 false)
--      profiles.early_member_until 기본값: 기준 시각 전이면 2027-01-01 00:00 KST, 지나면 null
--   4) 지금 얼리 멤버인 회원: early_member_until = 2027-01-01 00:00 KST (이미 더 이른 값이 있으면 그 값 유지)
--   5) link_waitlist_email(): 대기자 명단과 같은 이메일로 가입해도 기준 시각이 지났으면 얼리 멤버를 주지 않는다
--      (가입 경로에서 early_member를 true로 넣는 곳은 이 함수뿐 — 10번의 1회성 update, 18번)
--
-- 여러 번 실행해도 결과가 같다. 'Early member' 프로모션(promotions)은 건드리지 않는다.
-- 되돌리기: supabase/rollback/20261208000029_early_member_scope_rollback.sql
-- =====================================================================

-- 1) 백업 (처음 한 번만)
do $$
begin
  if to_regclass('public._bak29_profiles') is null then
    create table public._bak29_profiles as
      select p.id, p.early_member, p.early_member_until, now() as backed_up_at from public.profiles p;
    alter table public._bak29_profiles add primary key (id);
    alter table public._bak29_profiles enable row level security;
    revoke all on table public._bak29_profiles from public, anon, authenticated;
    comment on table public._bak29_profiles is '29번 실행 직전 profiles.early_member·early_member_until 백업 (롤백용). 확인이 끝나면 지워도 된다.';
  end if;
end;
$$;

-- 2) 기준 시각 (한 곳에서만 정한다 — 화면 문구는 src/config/legal.ts EARLY_MEMBER와 같아야 한다)
create or replace function public.early_member_signup_cutoff()
returns timestamptz
language sql
immutable
set search_path = ''
as $$ select timestamptz '2026-12-15 00:00:00+09' $$;

create or replace function public.early_member_ends_at()
returns timestamptz
language sql
immutable
set search_path = ''
as $$ select timestamptz '2027-01-01 00:00:00+09' $$;

grant execute on function public.early_member_signup_cutoff() to public;
grant execute on function public.early_member_ends_at() to public;

-- 3) 새 가입자 기본값
alter table public.profiles
  alter column early_member set default (now() < public.early_member_signup_cutoff()),
  alter column early_member_until set default (case when now() < public.early_member_signup_cutoff() then public.early_member_ends_at() end);

-- 4) 지금 얼리 멤버: 2027-01-01 0시까지 (더 이른 값은 유지)
update public.profiles
   set early_member_until = public.early_member_ends_at()
 where early_member
   and (early_member_until is null or early_member_until > public.early_member_ends_at());

-- 5) 대기자 연결: 기준 시각 전에만 얼리 멤버를 준다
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
  -- 얼리 멤버는 2026-12-15 0시(KST) 전에 가입한 회원에게만 (그 뒤 가입·연결은 연결만 한다)
  if n > 0 and now() < public.early_member_signup_cutoff() then
    update public.profiles
       set early_member = true,
           early_member_until = least(coalesce(early_member_until, public.early_member_ends_at()), public.early_member_ends_at())
     where id = p_user
       and created_at < public.early_member_signup_cutoff()
       and (not early_member or early_member_until is null or early_member_until > public.early_member_ends_at());
  end if;
  return n;
end;
$$;

revoke execute on function public.link_waitlist_email(uuid, text) from public, anon, authenticated;
