-- =====================================================================
-- 26번(회원 역할 재설계) 되돌리기 — docs/member-roles.md '롤백'
-- ⚠️ 운영에서는 먼저 예전 코드(이 변경 전 커밋)를 다시 배포할 준비를 하고, 그 직전에 실행한다.
-- 순서: (1) 이 파일 실행 → (2) migrations/ 01~25번 파일을 이름 순서대로 다시 실행(모두 여러 번 실행해도 되는 파일)
--       → (3) 예전 코드 배포.
-- 26번이 만든 칸(roles·jigi_status·active_mode·reject_reason·approved_at)과 표(jigi_status_history·jigi_migration_review·
-- _bak26_*)는 지우지 않는다 — 예전 코드는 읽지 않으므로 그대로 두어도 되고, 다시 26번을 실행할 때 기록으로 쓴다.
-- 26번 이후에 새로 생긴 데이터(새 가입자·재신청서)는 보존한다. 재신청으로 한 회원에게 신청서가 2건 이상이면
-- 예전의 1인 1건 제약을 다시 걸 수 없으므로 아래 (C)가 알려 준다 — 그 회원은 예전 화면에서 최신 신청서만 보인다.
-- =====================================================================

-- (A) 새 함수·트리거·제약 제거
drop trigger if exists profiles_sync_roles on public.profiles;
drop function if exists public.profiles_sync_roles();
drop function if exists public.submit_jigi_application(text, text, text, text, text[], text, text, text, text[], text, text, text);
drop function if exists public.admin_set_jigi_state(uuid, text, text);
drop function if exists public.set_active_mode(text);
drop function if exists public.jigi_transition(uuid, text, text, uuid, text);
drop function if exists public.is_traveler(uuid);
-- 5칸짜리가 남아 있으면 예전 화면의 4칸 호출이 어느 함수인지 고르지 못한다
drop function if exists public.review_jigi_application(uuid, text, boolean, text, text);
-- 7칸짜리(p_role 없음). 예전 8칸짜리는 (2)에서 19번 파일이 원래 내용으로 다시 만든다
drop function if exists public.complete_onboarding(text, boolean, boolean, boolean, boolean, text, text);
alter table public.profiles drop constraint if exists profiles_jigi_role_matches_status;
alter table public.profiles drop constraint if exists profiles_roles_check;
alter table public.profiles drop constraint if exists profiles_jigi_status_check;
alter table public.profiles drop constraint if exists profiles_active_mode_check;

-- (B) 예전 값 되돌리기 (백업에 있는 회원만. 26번 이후 가입자는 지금 값 그대로)
--   role: 26번 직전 값. 단 26번 이후 지기로 새로 승인된 회원은 jigi, 관리자 지정은 admin으로 둔다
update public.profiles p
   set role = case when 'admin' = any(p.roles) then 'admin'
                   when p.jigi_status in ('approved', 'suspended') and b.role is distinct from 'admin' then 'jigi'
                   else b.role end
  from public._bak26_profiles b
 where b.id = p.id and p.role is distinct from
       (case when 'admin' = any(p.roles) then 'admin'
             when p.jigi_status in ('approved', 'suspended') and b.role is distinct from 'admin' then 'jigi'
             else b.role end);
-- 26번 이후 가입자: 예전 코드는 role이 비어 있으면 온보딩 전으로 본다 → 가입을 마쳤으면 traveler(또는 승인된 지기면 jigi)
update public.profiles p
   set role = case when 'admin' = any(p.roles) then 'admin'
                   when p.jigi_status in ('approved', 'suspended') then 'jigi'
                   else 'traveler' end
 where p.role is null and p.terms_agreed_at is not null
   and not exists (select 1 from public._bak26_profiles b where b.id = p.id);

--   26번 백필이 revoked로 바꾼 승인 신청서(관리자가 지기→여행자로 바꿨던 회원)를 approved로
update public.jigi_applications a
   set status = b.status
  from public._bak26_jigi_applications b
 where b.id = a.id and a.status = 'revoked' and b.status = 'approved'
   and not exists (select 1 from public.jigi_status_history h
                   where h.user_id = a.user_id and h.source = 'admin' and h.to_status = 'withdrawn');
--   예전 상태 제약 (revoked 없음): 남은 revoked(26번 이후 관리자가 회수)는 예전 코드에서 가장 가까운 rejected로
update public.jigi_applications set status = 'rejected' where status = 'revoked';
alter table public.jigi_applications drop constraint if exists jigi_applications_status_check;
alter table public.jigi_applications add constraint jigi_applications_status_check
  check (status in ('submitted', 'interview', 'approved', 'on_hold', 'rejected'));

-- (C) 1인 1건 제약 — 재신청이 없을 때만 다시 건다
do $$
begin
  if exists (select 1 from public.jigi_applications group by user_id having count(*) > 1) then
    raise notice '재신청으로 신청서가 2건 이상인 회원이 있어 jigi_applications_user_id_key 를 다시 걸지 않았어요. select user_id, count(*) from public.jigi_applications group by 1 having count(*) > 1;';
  elsif not exists (select 1 from pg_constraint where conname = 'jigi_applications_user_id_key') then
    alter table public.jigi_applications add constraint jigi_applications_user_id_key unique (user_id);
  end if;
end $$;

-- (D) 지기 프로필 활성
--   26번 이후 관리자·회원이 지기 상태를 바꾼 적이 없으면 26번 직전 값 그대로
update public.jigi_profiles j
   set is_active = b.is_active
  from public._bak26_jigi_profiles b
 where b.user_id = j.user_id and j.is_active is distinct from b.is_active
   and not exists (select 1 from public.jigi_status_history h where h.user_id = j.user_id and h.source <> 'migration');
--   그 밖(26번 이후 승인·정지·회수, 새 지기)은 예전 규칙: role = jigi + 승인 + 활성 계정
update public.jigi_profiles j
   set is_active = (p.role = 'jigi' and p.status = 'active' and p.jigi_status = 'approved')
  from public.profiles p
 where p.id = j.user_id
   and j.is_active is distinct from (p.role = 'jigi' and p.status = 'active' and p.jigi_status = 'approved')
   and (not exists (select 1 from public._bak26_jigi_profiles b where b.user_id = j.user_id)
        or exists (select 1 from public.jigi_status_history h where h.user_id = j.user_id and h.source <> 'migration'));

-- (E) 나중에 26번을 다시 실행할 수 있게: 새 칸을 비워 두면 26번이 그때의 예전 값(role·신청서)으로 다시 백필한다.
--     백업 표는 이름을 바꿔 남겨 두고(_bak26_*_rb날짜), 26번을 다시 실행하면 그때 값으로 새 백업을 만든다.
alter table public.profiles alter column roles drop not null, alter column roles drop default;
alter table public.profiles alter column jigi_status drop not null, alter column jigi_status drop default;
alter table public.profiles alter column active_mode drop not null, alter column active_mode drop default;
update public.profiles set roles = null, jigi_status = null, active_mode = null
 where roles is not null or jigi_status is not null or active_mode is not null;
do $$
declare
  v text := to_char(now(), 'YYYYMMDDHH24MISS');
  t text;
begin
  foreach t in array array['_bak26_profiles', '_bak26_jigi_applications', '_bak26_jigi_profiles'] loop
    if to_regclass('public.' || t) is not null then
      execute format('alter table public.%I rename to %I', t, t || '_rb' || v);
    end if;
  end loop;
end $$;

-- 이어서 (2) migrations/20261110000001 ~ 20261118000025 를 순서대로 다시 실행한다.
