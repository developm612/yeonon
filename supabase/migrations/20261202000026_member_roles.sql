-- =====================================================================
-- 26. 회원 역할 재설계 — 한 계정으로 여행자 + 지기 (docs/member-roles.md)
-- 25번까지 실행한 뒤 실행한다. 여러 번 실행해도 된다 (백업·백필은 처음 한 번만 실제로 바뀐다).
-- ⚠️ 운영 DB에 실행하기 전에 docs/member-roles.md '마이그레이션 실행 순서'의 백업·검증 쿼리를 먼저 본다.
--
-- 바뀌는 것
--   1) profiles.roles (text[])   : 실제 권한. traveler(가입하면 모두) · jigi(승인된 지기) · admin(SQL로만)
--   2) profiles.jigi_status      : not_applied · pending · approved · rejected · suspended · withdrawn
--   3) profiles.active_mode      : traveler · jigi — 마지막으로 쓴 화면. 권한이 아니다 (승인된 지기가 아니면 DB가 traveler로 되돌린다)
--   4) profiles.role             : 예전 칸. 이제 roles에서 자동으로 계산된다 (admin > jigi > traveler). 직접 바꾸면 오류.
--      아직 이 칸을 읽는 예전 함수(채팅 경고 문구 언어, 관리자 알림 대상)와 배포 직전의 예전 화면이 그대로 돌게 남겨 둔다.
--   5) jigi_applications         : 1인 1건 → 여러 건(재신청). 열린 신청·승인 신청은 1인 1건 (부분 유니크 인덱스).
--                                  상태에 revoked(권한 회수) 추가, 반려 사유(reject_reason, 신청자에게 보임) 추가.
--                                  신청은 submit_jigi_application() 함수로만 (테이블 직접 insert 권한을 거둔다).
--   6) jigi_status_history       : 지기 상태가 바뀔 때마다 한 줄 (누가·언제·왜). 관리자만 읽는다.
--   7) jigi_migration_review     : 백필 때 승인 여부가 분명하지 않았던 회원 목록 (관리자 확인용)
--   8) 함수                       : is_admin·is_approved_jigi·request_booking(자기 루트 요청 금지)·match_routes(자기 루트 제외)
--                                  ·complete_onboarding(역할 선택 없음)·review_jigi_application(반려 사유·중복 승인 방지)
--                                  ·admin_set_jigi_state(정지·복구·회수)·set_active_mode·save_recommendation
--                                  ·admin_set_user_status·delete_my_account·admin_dashboard_stats, public_jigis 뷰.
--                                  admin_set_role(여행자↔지기 바꾸기)은 지운다 — 이제 역할을 바꿀 필요가 없다.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0) 백업 스냅샷 — 처음 실행할 때의 값만 남는다 (create table if not exists ... as). 되돌리기: supabase/rollback/
--    관리자만 읽을 수 있게 RLS를 켜고 정책은 두지 않는다 (service_role·SQL Editor로만 본다).
-- ---------------------------------------------------------------------
create table if not exists public._bak26_profiles as
  select id, role, status, locale, terms_agreed_at, now() as backed_up_at from public.profiles;
create table if not exists public._bak26_jigi_applications as
  select *, now() as backed_up_at from public.jigi_applications;
create table if not exists public._bak26_jigi_profiles as
  select *, now() as backed_up_at from public.jigi_profiles;
alter table public._bak26_profiles enable row level security;
alter table public._bak26_jigi_applications enable row level security;
alter table public._bak26_jigi_profiles enable row level security;
revoke all on public._bak26_profiles, public._bak26_jigi_applications, public._bak26_jigi_profiles from anon, authenticated;

-- ---------------------------------------------------------------------
-- 1) 새 칸 (처음에는 비어 있게 만들고, 백필한 뒤 기본값·제약을 건다)
-- ---------------------------------------------------------------------
alter table public.profiles add column if not exists roles text[];
alter table public.profiles add column if not exists jigi_status text;
alter table public.profiles add column if not exists jigi_status_changed_at timestamptz;
alter table public.profiles add column if not exists active_mode text;

alter table public.jigi_applications add column if not exists reject_reason text;
alter table public.jigi_profiles add column if not exists approved_at timestamptz;

-- 신청 상태에 revoked(승인 후 권한 회수) 추가, 반려 사유 길이
alter table public.jigi_applications drop constraint if exists jigi_applications_status_check;
alter table public.jigi_applications add constraint jigi_applications_status_check
  check (status in ('submitted', 'interview', 'approved', 'on_hold', 'rejected', 'revoked'));
alter table public.jigi_applications drop constraint if exists jigi_applications_reject_reason_check;
alter table public.jigi_applications add constraint jigi_applications_reject_reason_check
  check (reject_reason is null or char_length(reject_reason) <= 500);

-- 1인 1건 → 재신청 가능. 대신 '열린 신청 + 승인된 신청'은 1인 1건 (중복 신청·중복 승인 방지)
alter table public.jigi_applications drop constraint if exists jigi_applications_user_id_key;
create unique index if not exists jigi_applications_one_live_per_user
  on public.jigi_applications (user_id) where status in ('submitted', 'interview', 'on_hold', 'approved');
create index if not exists jigi_applications_user_idx on public.jigi_applications (user_id, created_at desc);

-- ---------------------------------------------------------------------
-- 2) 지기 상태 기록 · 마이그레이션 확인 목록 (관리자만 읽기, 쓰기는 함수만)
-- ---------------------------------------------------------------------
create table if not exists public.jigi_status_history (
  id              bigint generated always as identity primary key,
  user_id         uuid not null references public.profiles (id) on delete cascade,
  application_id  uuid references public.jigi_applications (id) on delete set null,
  from_status     text,
  to_status       text not null check (to_status in ('not_applied', 'pending', 'approved', 'rejected', 'suspended', 'withdrawn')),
  reason          text check (char_length(reason) <= 500),
  actor_id        uuid references public.profiles (id) on delete set null,
  source          text not null default 'app' check (source in ('app', 'admin', 'migration')),
  created_at      timestamptz not null default now()
);
create index if not exists jigi_status_history_user_idx on public.jigi_status_history (user_id, created_at desc);
alter table public.jigi_status_history enable row level security;
revoke all on public.jigi_status_history from anon, authenticated;
grant select on public.jigi_status_history to authenticated;
drop policy if exists "jigi_status_history: admin read" on public.jigi_status_history;
create policy "jigi_status_history: admin read" on public.jigi_status_history
  for select to authenticated using ((select public.is_admin()));

create table if not exists public.jigi_migration_review (
  user_id                    uuid primary key references public.profiles (id) on delete cascade,
  legacy_role                text,
  latest_application_status  text,
  jigi_profile_active        boolean,
  account_status             text,
  assigned_status            text not null,
  note                       text not null,
  resolved_at                timestamptz,
  created_at                 timestamptz not null default now()
);
alter table public.jigi_migration_review enable row level security;
revoke all on public.jigi_migration_review from anon, authenticated;
grant select on public.jigi_migration_review to authenticated;
drop policy if exists "jigi_migration_review: admin read" on public.jigi_migration_review;
create policy "jigi_migration_review: admin read" on public.jigi_migration_review
  for select to authenticated using ((select public.is_admin()));

-- ---------------------------------------------------------------------
-- 3) 백필 — jigi_status가 비어 있는 행만 (처음 실행 때 전부, 다시 실행하면 0행)
--   예전 role        최근 신청        지기 프로필            → jigi_status / roles
--   traveler/jigi    -                -                      → not_applied / {traveler}
--   jigi             submitted·interview·on_hold             → pending     / {traveler}
--   jigi             rejected                                → rejected    / {traveler}
--   jigi             approved         활성 (또는 계정 정지)   → approved    / {traveler, jigi}
--   jigi             approved         비활성·없음 (계정 활성) → suspended   / {traveler, jigi}  ※ 확인 목록
--   jigi             없음             활성 샘플(is_sample)    → approved    (supabase/seed 테스트 데이터)
--   jigi             없음             있음 (샘플 아님)        → suspended   ※ 확인 목록 — 임의로 승인하지 않는다
--   traveler         approved         -                      → withdrawn   (관리자가 지기→여행자로 바꾼 회원)
--   traveler         submitted 등                            → pending
--   admin            -                -                      → not_applied / {admin}  (관리자 전용 계정 그대로)
--   null(온보딩 전)                                          → not_applied / {}
--   'suspended'는 지기 권한은 남지만 활동(공개·요청·응답)은 막힌 상태 — 관리자가 [복구] 또는 [권한 회수]로 정리한다.
-- ---------------------------------------------------------------------
with latest as (
  select distinct on (a.user_id) a.user_id, a.id as app_id, a.status as app_status
  from public.jigi_applications a
  order by a.user_id, a.created_at desc
),
src as (
  select p.id, p.role, p.status, l.app_id, l.app_status,
         jp.user_id is not null as has_jp,
         coalesce(jp.is_active, false) as jp_active,
         coalesce(jp.is_sample, false) as jp_sample
  from public.profiles p
  left join latest l on l.user_id = p.id
  left join public.jigi_profiles jp on jp.user_id = p.id
  where p.jigi_status is null
),
decided as (
  select s.*,
    case
      when s.role is distinct from 'jigi' and s.role is distinct from 'traveler' then 'not_applied'
      when s.app_status = 'approved' and s.role = 'jigi' and s.has_jp and (s.jp_active or s.status <> 'active') then 'approved'
      when s.app_status = 'approved' and s.role = 'jigi' then 'suspended'
      when s.app_status = 'approved' then 'withdrawn'
      when s.app_status in ('submitted', 'interview', 'on_hold') then 'pending'
      when s.app_status = 'rejected' then 'rejected'
      when s.app_status is null and s.role = 'jigi' and s.has_jp and s.jp_sample and s.jp_active then 'approved'
      when s.app_status is null and s.role = 'jigi' and s.has_jp then 'suspended'
      else 'not_applied'
    end as js,
    case
      when s.app_status = 'approved' and s.role = 'jigi' and not (s.has_jp and (s.jp_active or s.status <> 'active'))
        then '승인된 신청서가 있지만 지기 프로필이 비활성(또는 없음)이었어요. [복구] 또는 [권한 회수]로 정리해 주세요.'
      when s.app_status is null and s.role = 'jigi' and s.has_jp and not (s.jp_sample and s.jp_active)
        then '신청서 없이 지기 프로필만 있었어요. 승인 근거를 확인한 뒤 [복구] 또는 [권한 회수]해 주세요.'
      when s.role is distinct from 'jigi' and s.role is distinct from 'traveler' and s.app_status is not null
        then '여행자·지기가 아닌 계정(관리자·온보딩 전)에 지기 신청서가 있었어요. 지기 상태는 미신청으로 두었어요.'
    end as review_note
  from src s
),
hist as (
  insert into public.jigi_status_history (user_id, application_id, from_status, to_status, reason, source)
  select d.id, d.app_id, null, d.js,
         left(concat_ws(' · ', 'legacy role=' || coalesce(d.role, 'null'), 'application=' || coalesce(d.app_status, 'none'), d.review_note), 500),
         'migration'
  from decided d
  returning user_id
),
review as (
  insert into public.jigi_migration_review (user_id, legacy_role, latest_application_status, jigi_profile_active, account_status, assigned_status, note)
  select d.id, d.role, d.app_status, case when d.has_jp then d.jp_active end, d.status, d.js, d.review_note
  from decided d
  where d.review_note is not null
  on conflict (user_id) do nothing
  returning user_id
)
update public.profiles p
   set jigi_status = d.js,
       jigi_status_changed_at = now(),
       roles = case when d.role = 'admin' then array['admin']
                    when d.role in ('traveler', 'jigi') then array['traveler']
                    else array[]::text[] end
               || case when d.js in ('approved', 'suspended') then array['jigi'] else array[]::text[] end,
       active_mode = case when d.role = 'jigi' and d.js = 'approved' and d.status = 'active' then 'jigi' else 'traveler' end
  from decided d
 where p.id = d.id;

-- 관리자가 지기→여행자로 바꿨던 회원: 승인 신청서를 revoked로 (재신청할 수 있게). 다시 실행해도 같은 결과
update public.jigi_applications a
   set status = 'revoked'
  from public.profiles p
 where p.id = a.user_id and p.jigi_status = 'withdrawn' and a.status = 'approved';

-- 기본값·제약 (백필 뒤에)
alter table public.profiles alter column roles set default '{}';
alter table public.profiles alter column roles set not null;
alter table public.profiles alter column jigi_status set default 'not_applied';
alter table public.profiles alter column jigi_status set not null;
alter table public.profiles alter column active_mode set default 'traveler';
alter table public.profiles alter column active_mode set not null;

alter table public.profiles drop constraint if exists profiles_roles_check;
alter table public.profiles add constraint profiles_roles_check
  check (roles <@ array['traveler', 'jigi', 'admin']::text[]);
alter table public.profiles drop constraint if exists profiles_jigi_status_check;
alter table public.profiles add constraint profiles_jigi_status_check
  check (jigi_status in ('not_applied', 'pending', 'approved', 'rejected', 'suspended', 'withdrawn'));
alter table public.profiles drop constraint if exists profiles_active_mode_check;
alter table public.profiles add constraint profiles_active_mode_check
  check (active_mode in ('traveler', 'jigi'));
-- 지기 권한과 지기 상태가 어긋나지 않게: jigi 권한 ⇔ 승인 또는 활동 정지
alter table public.profiles drop constraint if exists profiles_jigi_role_matches_status;
alter table public.profiles add constraint profiles_jigi_role_matches_status
  check (('jigi' = any(roles)) = (jigi_status in ('approved', 'suspended')));

create index if not exists profiles_roles_gin_idx on public.profiles using gin (roles);
create index if not exists profiles_jigi_status_idx on public.profiles (jigi_status);

-- 지기 프로필 활성 = 승인된 지기 + 활성 계정 (백필 결과에 맞춘다 — 바뀌면 슬롯 트리거가 열린 시간을 다시 계산한다)
update public.jigi_profiles j
   set is_active = (p.jigi_status = 'approved' and p.status = 'active')
  from public.profiles p
 where p.id = j.user_id and j.is_active is distinct from (p.jigi_status = 'approved' and p.status = 'active');
update public.jigi_profiles j
   set approved_at = coalesce(
         (select max(a.reviewed_at) from public.jigi_applications a where a.user_id = j.user_id and a.status = 'approved'),
         j.created_at)
 where j.approved_at is null
   and exists (select 1 from public.profiles p where p.id = j.user_id and p.jigi_status in ('approved', 'suspended'));

-- ---------------------------------------------------------------------
-- 4) 예전 role 칸 = roles에서 계산 (admin > jigi > traveler). 직접 바꾸면 오류. roles는 정렬·중복 제거.
--    승인된 지기가 아니면 active_mode를 traveler로 되돌린다 (권한이 없어진 모드는 남지 않는다).
-- ---------------------------------------------------------------------
create or replace function public.profiles_sync_roles()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' and new.role is distinct from old.role and new.roles is not distinct from old.roles then
    raise exception 'profiles.role is derived from profiles.roles (migration 26). Update roles instead.' using errcode = '42501';
  end if;
  new.roles := array(select distinct r from unnest(coalesce(new.roles, '{}')) as r order by r);
  new.role := case when 'admin' = any(new.roles) then 'admin'
                   when 'jigi' = any(new.roles) then 'jigi'
                   when 'traveler' = any(new.roles) then 'traveler' end;
  if new.active_mode = 'jigi' and (new.jigi_status <> 'approved' or new.status <> 'active') then
    new.active_mode := 'traveler';
  end if;
  return new;
end;
$$;
revoke execute on function public.profiles_sync_roles() from public, anon, authenticated;

drop trigger if exists profiles_sync_roles on public.profiles;
create trigger profiles_sync_roles before insert or update on public.profiles
  for each row execute function public.profiles_sync_roles();

-- 지금 값도 맞춘다 (바뀌는 행만)
update public.profiles set roles = roles
 where role is distinct from (case when 'admin' = any(roles) then 'admin' when 'jigi' = any(roles) then 'jigi'
                                   when 'traveler' = any(roles) then 'traveler' end);

-- ---------------------------------------------------------------------
-- 5) 권한 확인 도우미
-- ---------------------------------------------------------------------
create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and 'admin' = any(roles) and status = 'active'
  );
$$;
revoke execute on function public.is_admin() from public, anon;
grant execute on function public.is_admin() to authenticated;

-- 여행자 기능을 쓸 수 있는가: 활성 + 가입(온보딩) 완료 + traveler 권한
create or replace function public.is_traveler(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.profiles
    where id = p_user and 'traveler' = any(roles) and status = 'active' and terms_agreed_at is not null
  );
$$;
revoke execute on function public.is_traveler(uuid) from public, anon, authenticated;

-- 지기 활동(루트·가능 시간·응답)을 할 수 있는가: 활성 계정 + jigi 권한 + 승인 상태 + 활성 지기 프로필
create or replace function public.is_approved_jigi(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.profiles p
    join public.jigi_profiles j on j.user_id = p.id
    where p.id = p_user and 'jigi' = any(p.roles) and p.jigi_status = 'approved' and p.status = 'active' and j.is_active
  )
$$;
revoke execute on function public.is_approved_jigi(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 6) 지기 상태 바꾸기 — 모든 경로(신청·심사·정지·복구·회수)가 이 함수 하나로 바꾼다.
--    roles·jigi_status·지기 프로필 활성·기록을 한 번에 맞추므로 승인과 실제 권한이 어긋나지 않는다.
--    같은 상태로 다시 부르면 아무것도 하지 않는다 (중복 승인 방지).
--    화면에서 직접 부를 수 없다 (security definer 함수 안에서만).
-- ---------------------------------------------------------------------
create or replace function public.jigi_transition(p_user uuid, p_to text, p_reason text, p_application uuid, p_source text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  me public.profiles;
  v_langs text[];
begin
  if p_to not in ('not_applied', 'pending', 'approved', 'rejected', 'suspended', 'withdrawn') then
    raise exception 'invalid jigi status: %', p_to using errcode = '22023';
  end if;
  select * into me from public.profiles where id = p_user for update;
  if not found then
    raise exception 'user not found' using errcode = 'P0002';
  end if;
  if me.jigi_status = p_to then
    return me.jigi_status;
  end if;

  update public.profiles
     set jigi_status = p_to,
         jigi_status_changed_at = now(),
         roles = case when p_to in ('approved', 'suspended') then roles || array['jigi'] else array_remove(roles, 'jigi') end,
         active_mode = case when p_to = 'approved' then active_mode else 'traveler' end
   where id = p_user;

  if p_to = 'approved' then
    select a.languages into v_langs from public.jigi_applications a where a.id = p_application;
    insert into public.jigi_profiles (user_id, languages, is_active, approved_at)
    values (p_user, coalesce(v_langs, '{}'), me.status = 'active', now())
    on conflict (user_id) do update
      set is_active = excluded.is_active,
          approved_at = coalesce(public.jigi_profiles.approved_at, excluded.approved_at);
  else
    update public.jigi_profiles set is_active = false where user_id = p_user and is_active;
  end if;

  insert into public.jigi_status_history (user_id, application_id, from_status, to_status, reason, actor_id, source)
  values (p_user, p_application, me.jigi_status, p_to, nullif(left(btrim(coalesce(p_reason, '')), 500), ''), auth.uid(),
          coalesce(p_source, 'app'));
  return me.jigi_status;
end;
$$;
revoke execute on function public.jigi_transition(uuid, text, text, uuid, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 7) 가입(온보딩): 역할 선택 없음. 이름·필수 동의 → traveler 권한. 관리자 전용 계정은 그대로 둔다.
--    예전 8칸짜리(p_role 포함)는 배포 직전 예전 화면을 위해 남겨 두고 p_role을 무시한다 (다음 정리 때 지운다).
-- ---------------------------------------------------------------------
drop function if exists public.complete_onboarding(text, text, boolean, boolean, boolean, boolean);
create or replace function public.complete_onboarding(
  p_display_name text,
  p_terms boolean,
  p_privacy boolean,
  p_adult boolean,
  p_marketing boolean default false,
  p_terms_version text default null,
  p_privacy_version text default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  me public.profiles;
  v_name text := btrim(coalesce(p_display_name, ''));
begin
  select * into me from public.profiles where id = auth.uid() for update;
  if not found then
    raise exception 'profile not found' using errcode = 'P0002';
  end if;
  if me.status <> 'active' then
    raise exception 'account is not active' using errcode = '42501';
  end if;
  if me.terms_agreed_at is not null then
    raise exception 'already onboarded' using errcode = '23505';
  end if;
  if not (coalesce(p_terms, false) and coalesce(p_privacy, false) and coalesce(p_adult, false)) then
    raise exception 'required consent missing' using errcode = '22023';
  end if;
  if char_length(v_name) not between 1 and 40 then
    raise exception 'invalid display name' using errcode = '22023';
  end if;
  if p_terms_version !~ '^\d{4}-\d{2}-\d{2}$' or p_privacy_version !~ '^\d{4}-\d{2}-\d{2}$' then
    raise exception 'invalid consent version' using errcode = '22023';
  end if;

  update public.profiles
     set roles = case when 'admin' = any(me.roles) then roles else roles || array['traveler'] end,
         display_name = v_name,
         marketing_opt_in = coalesce(p_marketing, false),
         terms_agreed_at = now(),
         privacy_agreed_at = now(),
         adult_confirmed_at = now(),
         terms_version = p_terms_version,
         privacy_version = p_privacy_version
   where id = me.id;
end;
$$;

create or replace function public.complete_onboarding(
  p_role text,
  p_display_name text,
  p_terms boolean,
  p_privacy boolean,
  p_adult boolean,
  p_marketing boolean default false,
  p_terms_version text default null,
  p_privacy_version text default null
)
returns void
language sql
security definer
set search_path = ''
as $$
  select public.complete_onboarding(p_display_name, p_terms, p_privacy, p_adult, p_marketing, p_terms_version, p_privacy_version);
$$;

revoke execute on function public.complete_onboarding(text, boolean, boolean, boolean, boolean, text, text) from public, anon;
revoke execute on function public.complete_onboarding(text, text, boolean, boolean, boolean, boolean, text, text) from public, anon;
grant execute on function public.complete_onboarding(text, boolean, boolean, boolean, boolean, text, text) to authenticated;
grant execute on function public.complete_onboarding(text, text, boolean, boolean, boolean, boolean, text, text) to authenticated;

-- ---------------------------------------------------------------------
-- 8) 지기 신청 — submit_jigi_application()으로만. 테이블 직접 insert는 막는다.
--    신청할 수 있는 사람: 활성 · 가입 완료 · traveler 권한 · 지기 상태가 미신청/반려/활동 종료.
--    프로필 행을 잠그고 확인하므로 동시에 두 번 눌러도 1건만 생긴다 (부분 유니크 인덱스가 한 번 더 막는다).
-- ---------------------------------------------------------------------
drop policy if exists "jigi_applications: jigi applies for self" on public.jigi_applications;
revoke insert, update, delete on public.jigi_applications from authenticated;

create or replace function public.submit_jigi_application(
  p_name text,
  p_phone text,
  p_age_group text,
  p_seongsu_relation text,
  p_languages text[],
  p_availability_note text,
  p_intro text,
  p_instagram text,
  p_taste text[],
  p_sample_course text,
  p_heard_from text,
  p_referred_by text
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  me public.profiles;
  v_id uuid;
begin
  if auth.uid() is null then
    raise exception 'sign in' using errcode = '42501';
  end if;
  select * into me from public.profiles where id = auth.uid() for update;
  if not found or me.status <> 'active' then
    raise exception 'account is not active' using errcode = '42501';
  end if;
  if me.terms_agreed_at is null or not ('traveler' = any(me.roles)) then
    raise exception 'travelers only' using errcode = '42501';
  end if;
  if me.jigi_status = 'pending' then
    raise exception 'already applied' using errcode = '23505';
  end if;
  if me.jigi_status in ('approved', 'suspended') then
    raise exception 'already jigi' using errcode = '23505';
  end if;
  if cardinality(coalesce(p_taste, '{}')) > 0 and not public.valid_interest_tags(p_taste) then
    raise exception 'invalid taste' using errcode = '22023';
  end if;

  begin
    insert into public.jigi_applications (
      user_id, name, phone, age_group, seongsu_relation, languages, availability_note, intro,
      instagram, taste, sample_course, heard_from, referred_by
    )
    values (
      me.id, btrim(p_name), btrim(p_phone), p_age_group, p_seongsu_relation, coalesce(p_languages, '{}'), p_availability_note,
      btrim(p_intro), nullif(btrim(coalesce(p_instagram, '')), ''), coalesce(p_taste, '{}'),
      nullif(btrim(coalesce(p_sample_course, '')), ''), p_heard_from, nullif(btrim(coalesce(p_referred_by, '')), '')
    )
    returning id into v_id;
  exception when unique_violation then
    raise exception 'already applied' using errcode = '23505';
  end;

  perform public.jigi_transition(me.id, 'pending', null, v_id, 'app');
  return v_id;
end;
$$;
revoke execute on function public.submit_jigi_application(text, text, text, text, text[], text, text, text, text[], text, text, text) from public, anon;
grant execute on function public.submit_jigi_application(text, text, text, text, text[], text, text, text, text[], text, text, text) to authenticated;

-- ---------------------------------------------------------------------
-- 9) 관리자 심사 — 열린 신청(접수·인터뷰·보류)만 상태를 바꿀 수 있다.
--    승인: 신원 확인 필수, 활성 계정만 → jigi_transition(approved) (권한 + 지기 프로필 + 기록 한 번에)
--    반려: 사유 필수 (신청자에게 보인다) → jigi_status rejected (재신청 가능)
--    이미 승인·반려·회수된 신청서는 메모·신원 확인만 고칠 수 있다 (같은 상태 저장 = 아무 변화 없음 → 중복 승인 방지).
--    본인 신청서는 심사할 수 없다. 승인 후 정지·복구·회수는 admin_set_jigi_state().
-- ---------------------------------------------------------------------
drop function if exists public.review_jigi_application(uuid, text, boolean, text);
create or replace function public.review_jigi_application(
  p_id uuid,
  p_status text,
  p_id_verified boolean,
  p_memo text default null,
  p_reason text default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  app public.jigi_applications;
  v_account text;
  v_reason text := nullif(left(btrim(coalesce(p_reason, '')), 500), '');
begin
  if not public.is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  if p_status not in ('submitted', 'interview', 'approved', 'on_hold', 'rejected') then
    raise exception 'invalid status: %', p_status using errcode = '22023';
  end if;

  select * into app from public.jigi_applications where id = p_id for update;
  if not found then
    raise exception 'application not found' using errcode = 'P0002';
  end if;
  if app.user_id = auth.uid() then
    raise exception 'cannot review your own application' using errcode = '42501';
  end if;
  if app.status in ('approved', 'rejected', 'revoked') and p_status <> app.status then
    raise exception 'application closed' using errcode = '22023';
  end if;
  if p_status = 'approved' and not coalesce(p_id_verified, false) then
    raise exception 'identity must be verified before approval' using errcode = '22023';
  end if;
  if p_status = 'rejected' and app.status <> 'rejected' and v_reason is null then
    raise exception 'reject reason required' using errcode = '22023';
  end if;
  select status into v_account from public.profiles where id = app.user_id for update;
  if p_status = 'approved' and app.status <> 'approved' and v_account <> 'active' then
    raise exception 'user not active' using errcode = '22023';
  end if;

  update public.jigi_applications
     set status = p_status,
         id_verified = coalesce(p_id_verified, false),
         reject_reason = case when p_status = 'rejected' then coalesce(v_reason, app.reject_reason) else null end,
         reviewed_by = auth.uid(),
         reviewed_at = now()
   where id = p_id;

  insert into public.jigi_application_notes (application_id, memo, updated_by, updated_at)
  values (p_id, left(btrim(coalesce(p_memo, '')), 1000), auth.uid(), now())
  on conflict (application_id) do update
    set memo = excluded.memo, updated_by = excluded.updated_by, updated_at = excluded.updated_at;

  if p_status <> app.status then
    if p_status = 'approved' then
      perform public.jigi_transition(app.user_id, 'approved', null, p_id, 'admin');
      perform public.add_notification(app.user_id, 'jigi_approved', '지기로 승인되었어요',
        '이제 지기 모드에서 루트를 만들고 만날 수 있는 시간을 열 수 있어요. 여행자 기능도 그대로 쓸 수 있어요.', '/partner', null);
    elsif p_status = 'rejected' then
      perform public.jigi_transition(app.user_id, 'rejected', v_reason, p_id, 'admin');
      perform public.add_notification(app.user_id, 'jigi_rejected', '지기 신청 결과를 알려 드려요',
        '이번에는 함께하기 어려워요. 사유를 확인하고 다시 신청할 수 있어요.', '/partner', null);
    end if;
  end if;

  insert into public.audit_log (actor_id, action, target_table, target_id, detail)
  values (auth.uid(), 'jigi_application.review', 'jigi_applications', p_id::text,
          jsonb_build_object('from', app.status, 'to', p_status, 'id_verified', coalesce(p_id_verified, false), 'reason', v_reason));
end;
$$;
revoke execute on function public.review_jigi_application(uuid, text, boolean, text, text) from public, anon;
grant execute on function public.review_jigi_application(uuid, text, boolean, text, text) to authenticated;

-- ---------------------------------------------------------------------
-- 10) 관리자: 지기 활동 정지 · 복구 · 권한 회수 (회원 계정과 traveler 권한은 그대로)
--   suspend : approved → suspended. 공개 프로필·루트 노출·열린 시간이 내려가고, 응답 대기 요청은 운영팀 취소(여행자에게 알림).
--             확정된 만남은 그대로 둔다 — 결과의 confirmed_upcoming을 보고 /admin/bookings에서 처리한다.
--   restore : suspended → approved (활성 계정만). 공개였던 루트가 다시 보이고 열린 시간이 다시 생긴다.
--   revoke  : approved·suspended → withdrawn. 확정된 만남이 있으면 막는다. 대기 요청은 취소, 공개·검수 중 루트는 비공개,
--             승인 신청서는 revoked (다시 신청할 수 있다).
--   사유 필수, 본인 불가. 기록: jigi_status_history + audit_log 'jigi.set_state', 회원에게 알림.
-- ---------------------------------------------------------------------
drop function if exists public.admin_set_role(uuid, text, text);

create or replace function public.admin_set_jigi_state(p_user uuid, p_action text, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  target public.profiles;
  v_reason text := nullif(left(btrim(coalesce(p_reason, '')), 500), '');
  v_to text;
  v_app uuid;
  v_cancelled integer := 0;
  v_confirmed integer := 0;
  b record;
begin
  if not public.is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  if p_user = auth.uid() then
    raise exception 'cannot change your own jigi state' using errcode = '42501';
  end if;
  if p_action not in ('suspend', 'restore', 'revoke') then
    raise exception 'invalid action' using errcode = '22023';
  end if;
  if v_reason is null then
    raise exception 'reason required' using errcode = '22023';
  end if;

  select * into target from public.profiles where id = p_user for update;
  if not found then
    raise exception 'user not found' using errcode = 'P0002';
  end if;
  select id into v_app from public.jigi_applications where user_id = p_user and status = 'approved'
   order by created_at desc limit 1;

  if p_action = 'suspend' then
    if target.jigi_status <> 'approved' then
      raise exception 'not an approved jigi' using errcode = '22023';
    end if;
    v_to := 'suspended';
  elsif p_action = 'restore' then
    if target.jigi_status <> 'suspended' then
      raise exception 'not suspended' using errcode = '22023';
    end if;
    if target.status <> 'active' then
      raise exception 'user not active' using errcode = '22023';
    end if;
    v_to := 'approved';
  else
    if target.jigi_status not in ('approved', 'suspended') then
      raise exception 'not a jigi' using errcode = '22023';
    end if;
    if exists (select 1 from public.bookings where jigi_id = p_user and status = 'confirmed') then
      raise exception 'has confirmed bookings' using errcode = '22023';
    end if;
    v_to := 'withdrawn';
  end if;

  perform public.jigi_transition(p_user, v_to, v_reason, v_app, 'admin');

  if p_action in ('suspend', 'revoke') then
    for b in select id from public.bookings where jigi_id = p_user and status = 'pending' loop
      perform 1 from public.jigi_profiles where user_id = p_user for update;
      perform 1 from public.bookings where id = b.id for update;
      perform public.booking_cancel_core(b.id, auth.uid(), 'admin', 'jigi unavailable');
      v_cancelled := v_cancelled + 1;
    end loop;
  end if;
  if p_action = 'revoke' then
    update public.routes set status = 'hidden' where jigi_id = p_user and status in ('published', 'in_review');
    update public.jigi_applications set status = 'revoked', reviewed_by = auth.uid(), reviewed_at = now()
     where user_id = p_user and status = 'approved';
  end if;
  select count(*) into v_confirmed from public.bookings
   where jigi_id = p_user and status = 'confirmed' and starts_at > now();

  insert into public.audit_log (actor_id, action, target_table, target_id, detail)
  values (auth.uid(), 'jigi.set_state', 'profiles', p_user::text,
          jsonb_build_object('action', p_action, 'from', target.jigi_status, 'to', v_to, 'reason', v_reason,
                             'cancelled_pending', v_cancelled, 'confirmed_upcoming', v_confirmed));

  perform public.add_notification(p_user, 'jigi_state',
    case p_action when 'suspend' then '지기 활동이 잠시 멈췄어요'
                  when 'restore' then '지기 활동이 다시 열렸어요'
                  else '지기 활동이 종료됐어요' end,
    case p_action when 'suspend' then '운영팀 확인이 끝날 때까지 루트 공개와 새 요청이 멈춰요. 여행자 기능은 그대로 쓸 수 있어요.'
                  when 'restore' then '공개했던 루트와 가능 시간이 다시 여행자에게 보여요.'
                  else '여행자 기능은 그대로 쓸 수 있어요. 궁금한 점은 운영팀에 문의해 주세요.' end,
    '/partner', null);

  return jsonb_build_object('from', target.jigi_status, 'to', v_to, 'cancelled_pending', v_cancelled, 'confirmed_upcoming', v_confirmed);
end;
$$;
revoke execute on function public.admin_set_jigi_state(uuid, text, text) from public, anon;
grant execute on function public.admin_set_jigi_state(uuid, text, text) to authenticated;

-- ---------------------------------------------------------------------
-- 11) 화면 모드 저장 (UX 값 — 권한이 아니다). 지기 모드는 승인된 지기만 저장할 수 있다.
-- ---------------------------------------------------------------------
create or replace function public.set_active_mode(p_mode text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception 'sign in' using errcode = '42501';
  end if;
  if p_mode not in ('traveler', 'jigi') then
    raise exception 'invalid mode' using errcode = '22023';
  end if;
  if p_mode = 'jigi' and not public.is_approved_jigi(auth.uid()) then
    raise exception 'jigi mode not allowed' using errcode = '42501';
  end if;
  update public.profiles set active_mode = p_mode where id = auth.uid() and active_mode is distinct from p_mode;
  return p_mode;
end;
$$;
revoke execute on function public.set_active_mode(text) from public, anon;
grant execute on function public.set_active_mode(text) to authenticated;

-- ---------------------------------------------------------------------
-- 12) 회원 정지/해제 — 지기 공개 프로필은 '승인된 지기 + 활성 계정'일 때만 켠다 (3번 파일 함수에서 이 부분만 바뀜)
-- ---------------------------------------------------------------------
create or replace function public.admin_set_user_status(p_user uuid, p_status text, p_reason text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  target public.profiles;
begin
  if not public.is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  if p_status not in ('active', 'suspended') then
    raise exception 'invalid status' using errcode = '22023';
  end if;
  if p_user = auth.uid() then
    raise exception 'cannot change your own status' using errcode = '42501';
  end if;

  select * into target from public.profiles where id = p_user for update;
  if not found then
    raise exception 'user not found' using errcode = 'P0002';
  end if;
  if 'admin' = any(target.roles) then
    raise exception 'cannot change another admin' using errcode = '42501';
  end if;

  update public.profiles set status = p_status where id = p_user;
  update public.jigi_profiles jp
     set is_active = (p_status = 'active' and target.jigi_status = 'approved')
   where jp.user_id = p_user and jp.is_active is distinct from (p_status = 'active' and target.jigi_status = 'approved');

  insert into public.audit_log (actor_id, action, target_table, target_id, detail)
  values (auth.uid(), 'user.set_status', 'profiles', p_user::text,
          jsonb_build_object('from', target.status, 'to', p_status, 'reason', nullif(left(btrim(coalesce(p_reason, '')), 300), '')));
end;
$$;
revoke execute on function public.admin_set_user_status(uuid, text, text) from public, anon;
grant execute on function public.admin_set_user_status(uuid, text, text) to authenticated;

-- ---------------------------------------------------------------------
-- 13) 회원 탈퇴 — 관리자 확인을 roles로 (11번 파일 함수에서 이 부분만 바뀜). 기록에는 권한·지기 상태만.
-- ---------------------------------------------------------------------
create or replace function public.delete_my_account()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  me public.profiles;
  v record;
begin
  select * into me from public.profiles where id = auth.uid();
  if not found then
    raise exception 'profile not found' using errcode = 'P0002';
  end if;
  if 'admin' = any(me.roles) then
    raise exception 'admins cannot delete their account here' using errcode = '42501';
  end if;

  for v in
    select id, jigi_id from public.bookings
    where (traveler_id = me.id or jigi_id = me.id) and status in ('pending', 'confirmed')
  loop
    perform 1 from public.jigi_profiles where user_id = v.jigi_id for update;
    perform 1 from public.bookings where id = v.id for update;
    perform public.booking_cancel_core(v.id, null, 'system', 'account deleted');
  end loop;

  insert into public.audit_log (actor_id, action, target_table, detail)
  values (null, 'account.deleted', 'profiles', jsonb_build_object('role', me.role, 'roles', me.roles, 'jigi_status', me.jigi_status));

  delete from auth.users where id = me.id;
end;
$$;
revoke execute on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;

-- ---------------------------------------------------------------------
-- 14) 지기 공개 정보 뷰 — 승인된 지기만 (4번 파일 뷰에서 조건만 바뀜)
-- ---------------------------------------------------------------------
create or replace view public.public_jigis as
  select j.user_id, public.mask_name(p.display_name) as display_name, j.headline, j.bio, j.languages,
         j.rating_avg, j.rating_count
  from public.jigi_profiles j
  join public.profiles p on p.id = j.user_id
  where j.is_active and p.status = 'active' and p.jigi_status = 'approved';

revoke all on public.public_jigis from anon, authenticated;
grant select on public.public_jigis to anon, authenticated;

-- ---------------------------------------------------------------------
-- 15) 매칭 요청 — 여행자 권한(모든 일반 회원)으로 확인하고, 자기 루트는 요청할 수 없다 (own_route).
--     15번 파일 함수를 그대로 옮기고 두 곳만 바꿨다.
-- ---------------------------------------------------------------------
create or replace function public.request_booking(
  p_slot uuid,
  p_party_size integer,
  p_note text default null,
  p_recommendation uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
  v_me public.profiles;
  v_set public.booking_settings;
  v_slot public.slots;
  v_jigi public.jigi_profiles;
  v_route public.routes;
  v_promo public.promotions;
  v_rec uuid;
  v_rate integer;
  v_status text;
  v_respond_by timestamptz;
  v_jigi_name text;
  v_id uuid;
  v_note text := nullif(left(btrim(coalesce(p_note, '')), 300), '');
begin
  if me is null then
    raise exception using message = 'sign_in', errcode = '42501';
  end if;
  -- 같은 여행자의 동시 요청도 한 줄로 세운다 (대기 요청 3건 제한이 동시에 뚫리지 않게)
  select * into v_me from public.profiles where id = me for update;
  if not found or v_me.status <> 'active' or not ('traveler' = any(v_me.roles)) or v_me.terms_agreed_at is null then
    raise exception using message = 'travelers_only', errcode = '42501';
  end if;
  if p_party_size is null or p_party_size not between 1 and 6 then
    raise exception using message = 'invalid_party_size', errcode = '22023';
  end if;
  -- 요청·취소를 반복해 슬롯을 흔드는 것을 막는 안전 상한
  if (select count(*) from public.bookings where traveler_id = me and created_at > now() - interval '1 hour') >= 20 then
    raise exception using message = 'too_many_requests', errcode = '54000';
  end if;
  select * into v_set from public.booking_settings where id;

  select * into v_slot from public.slots where id = p_slot;
  if not found then
    raise exception using message = 'slot_not_found', errcode = 'P0002';
  end if;
  -- (26) 자기 루트는 요청할 수 없다 — 한 계정이 여행자이면서 지기일 수 있으므로
  if v_slot.jigi_id = me then
    raise exception using message = 'own_route', errcode = '42501';
  end if;
  -- 잠금: 지기 → 슬롯. 같은 지기의 다른(겹치는) 루트 슬롯을 동시에 요청해도 한 명만 통과한다.
  select * into v_jigi from public.jigi_profiles where user_id = v_slot.jigi_id for update;
  select * into v_slot from public.slots where id = p_slot for update;
  if not found or v_slot.status <> 'open' then
    raise exception using message = 'slot_taken', errcode = 'P0001';
  end if;
  if v_slot.starts_at <= now() + make_interval(mins => v_set.min_lead_minutes) then
    raise exception using message = 'too_soon', errcode = 'P0001';
  end if;

  select * into v_route from public.routes where id = v_slot.route_id;
  if v_route.status <> 'published' or not public.is_approved_jigi(v_slot.jigi_id) then
    raise exception using message = 'route_unavailable', errcode = 'P0001';
  end if;
  if p_party_size > v_route.max_party_size then
    raise exception using message = 'party_too_large', errcode = '22023';
  end if;
  if (select count(*) from public.bookings where traveler_id = me and status = 'pending') >= v_set.max_pending_per_traveler then
    raise exception using message = 'too_many_pending', errcode = '54000';
  end if;
  if exists (
    select 1 from public.bookings
    where traveler_id = me and status in ('pending', 'confirmed')
      and starts_at < v_slot.ends_at and ends_at > v_slot.starts_at
  ) then
    raise exception using message = 'time_conflict', errcode = 'P0001';
  end if;
  -- 같은 지기의 겹치는 시간이 이미 요청·확정됐으면 (refresh 전에 남아 있던 슬롯)
  if exists (
    select 1 from public.slots b
    where b.jigi_id = v_slot.jigi_id and b.id <> v_slot.id and b.status in ('held', 'booked')
      and b.starts_at < v_slot.ends_at and b.ends_at > v_slot.starts_at
  ) then
    raise exception using message = 'slot_taken', errcode = 'P0001';
  end if;

  -- 할인: 맞는 프로모션 중 할인율이 가장 큰 것 (한도가 동시에 넘지 않게 잠근다)
  select p.* into v_promo from public.promotions p
   where public.promotion_applies(p, me)
   order by p.discount_rate desc, p.created_at
   limit 1
   for update;
  v_rate := coalesce(v_promo.discount_rate, v_set.default_discount_rate);

  -- 본인 추천 기록일 때만 연결
  if p_recommendation is not null then
    select id into v_rec from public.recommendation_requests where id = p_recommendation and traveler_id = me;
  end if;

  if v_jigi.confirm_mode = 'instant' then
    v_status := 'confirmed';
    select display_name into v_jigi_name from public.profiles where id = v_slot.jigi_id;
  else
    v_status := 'pending';
    v_respond_by := least(
      now() + make_interval(mins => case
        when v_slot.starts_at - now() <= make_interval(mins => v_set.urgent_window_minutes) then v_set.urgent_respond_minutes
        else v_set.respond_minutes end),
      v_slot.starts_at);
  end if;

  begin
    insert into public.bookings (
      slot_id, route_id, traveler_id, jigi_id, starts_at, ends_at, route_title, meeting_area, meeting_point_note, traveler_name, jigi_name,
      party_size, note, status, confirm_mode, respond_by, confirmed_at,
      list_price, discount_rate, final_price, promotion_id, promotion_name, recommendation_id
    )
    values (
      v_slot.id, v_route.id, me, v_slot.jigi_id, v_slot.starts_at, v_slot.ends_at, v_route.title, v_route.area, v_route.meeting_point_note,
      v_me.display_name, v_jigi_name,
      p_party_size, v_note, v_status, v_jigi.confirm_mode, v_respond_by, case when v_status = 'confirmed' then now() end,
      v_route.list_price, v_rate, v_route.list_price * (100 - v_rate) / 100, v_promo.id, v_promo.name, v_rec
    )
    returning id into v_id;
  exception when unique_violation then
    raise exception using message = 'slot_taken', errcode = 'P0001';
  end;

  -- (Phase 6) 대화방: 예약마다 1개. 이미 있으면 그대로 쓴다. 확정 전에도 질문은 할 수 있다.
  insert into public.conversations (booking_id, traveler_id, jigi_id)
  values (v_id, me, v_slot.jigi_id)
  on conflict (booking_id) do nothing;

  update public.slots set status = case when v_status = 'confirmed' then 'booked' else 'held' end where id = v_slot.id;
  if v_promo.id is not null then
    update public.promotions set used_count = used_count + 1 where id = v_promo.id;
  end if;
  if v_rec is not null then
    update public.recommendation_requests set booked = true where id = v_rec;
  end if;
  -- 겹치는 다른 루트의 open 슬롯을 내린다
  perform public.refresh_jigi_slots(v_slot.jigi_id);

  if v_status = 'confirmed' then
    perform public.add_notification(me, 'booking_confirmed', 'You''re matched!',
      format('%s · %s KST. See your meetup details.', v_route.title, public.kst_label(v_slot.starts_at, 'en')),
      '/app/bookings/' || v_id, v_id);
    perform public.add_notification(v_slot.jigi_id, 'booking_confirmed', '새 만남이 확정됐어요 (즉시 확정)',
      format('%s · %s · %s명', v_route.title, public.kst_label(v_slot.starts_at, 'ko'), p_party_size),
      '/partner/bookings/' || v_id, v_id);
  else
    perform public.add_notification(me, 'booking_requested', 'Request sent',
      format('%s · %s KST. Your jigi will reply by %s KST.', v_route.title,
             public.kst_label(v_slot.starts_at, 'en'), public.kst_label(v_respond_by, 'en')),
      '/app/bookings/' || v_id, v_id);
    perform public.add_notification(v_slot.jigi_id, 'booking_request', '새 매칭 요청이 왔어요',
      format('%s · %s · %s명 — %s까지 수락 또는 거절해 주세요.', v_route.title,
             public.kst_label(v_slot.starts_at, 'ko'), p_party_size, public.kst_label(v_respond_by, 'ko')),
      '/partner/bookings/' || v_id, v_id);
  end if;

  return jsonb_build_object('id', v_id, 'status', v_status, 'respond_by', v_respond_by);
end;
$$;

-- ---------------------------------------------------------------------
-- 16) AI 추천 기록 — 여행자 권한 확인을 roles로 (9번 파일 함수에서 이 부분만 바뀜)
-- ---------------------------------------------------------------------
create or replace function public.save_recommendation(
  p_input jsonb,
  p_cache_key text,
  p_candidates jsonb,
  p_results jsonb,
  p_model text,
  p_embedding_model text,
  p_used_fallback boolean,
  p_fallback_reason text,
  p_latency_ms integer
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
  v_id uuid;
  v_input jsonb;
begin
  if not exists (
    select 1 from public.profiles
    where id = me and status = 'active' and ('admin' = any(roles) or ('traveler' = any(roles) and terms_agreed_at is not null))
  ) then
    raise exception 'travelers only' using errcode = '42501';
  end if;
  if (select count(*) from public.recommendation_requests where traveler_id = me and created_at > now() - interval '1 hour') >= 30 then
    raise exception 'rate limited' using errcode = '54000';
  end if;
  if jsonb_typeof(p_input) is distinct from 'object' or jsonb_typeof(p_candidates) is distinct from 'array'
     or jsonb_typeof(p_results) is distinct from 'array'
     or jsonb_array_length(p_candidates) > 20 or jsonb_array_length(p_results) > 10
     or pg_column_size(p_candidates) + pg_column_size(p_results) > 100000 then
    raise exception 'invalid recommendation data' using errcode = '22023';
  end if;

  v_input := jsonb_strip_nulls(jsonb_build_object(
    'interests',   p_input -> 'interests',
    'date_from',   p_input -> 'date_from',
    'date_to',     p_input -> 'date_to',
    'time_of_day', p_input -> 'time_of_day',
    'party_size',  p_input -> 'party_size',
    'languages',   p_input -> 'languages',
    'vibe',        p_input -> 'vibe',
    'note',        to_jsonb(left(p_input ->> 'note', 200))
  ));

  insert into public.recommendation_requests (
    traveler_id, input, cache_key, candidates, results, model, embedding_model,
    used_fallback, fallback_reason, latency_ms
  )
  values (
    me, v_input, p_cache_key, p_candidates, p_results, left(p_model, 80), left(p_embedding_model, 80),
    coalesce(p_used_fallback, false), left(p_fallback_reason, 40), least(greatest(coalesce(p_latency_ms, 0), 0), 600000)
  )
  returning id into v_id;
  return v_id;
end;
$$;

-- ---------------------------------------------------------------------
-- 17) 추천 후보 — 승인된 지기의 루트만, 보는 사람 자신의 루트는 빼고 (17번 파일 함수에서 이 두 줄만 바뀜)
-- ---------------------------------------------------------------------
create or replace function public.match_routes(query_embedding extensions.vector, filters jsonb)
returns table (
  route_id          uuid,
  jigi_id           uuid,
  title             text,
  summary           text,
  tags              text[],
  vibe              text,
  duration_minutes  integer,
  area              text,
  max_party_size    integer,
  languages         text[],
  list_price        integer,
  jigi_name         text,
  stops             jsonb,
  matched_tags      text[],
  tag_score         numeric,
  similarity        numeric,
  quality           numeric,
  score             numeric,
  slot_count        integer,
  slot_times        timestamptz[]
)
language plpgsql
stable
security definer
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_interests  text[] := array(select distinct jsonb_array_elements_text(coalesce(filters -> 'interests', '[]')));
  v_langs      text[] := array(select distinct jsonb_array_elements_text(coalesce(filters -> 'languages', '[]')));
  v_today      date := (now() at time zone 'Asia/Seoul')::date;
  v_from       date := coalesce((filters ->> 'date_from')::date, (now() at time zone 'Asia/Seoul')::date);
  v_to         date;
  v_time       text := coalesce(filters ->> 'time_of_day', 'any');
  v_party      integer := coalesce((filters ->> 'party_size')::int, 1);
  v_limit      integer := coalesce((filters ->> 'limit')::int, 10);
  v_model      text := filters ->> 'embedding_model';
  w_tag        numeric := coalesce((filters ->> 'w_tag')::numeric, 0.45);
  w_sim        numeric := coalesce((filters ->> 'w_sim')::numeric, 0.40);
  w_q          numeric := coalesce((filters ->> 'w_quality')::numeric, 0.15);
  sim_floor    numeric := coalesce((filters ->> 'sim_floor')::numeric, 0);
  sim_ceil     numeric := coalesce((filters ->> 'sim_ceil')::numeric, 1);
  q_default    numeric := coalesce((filters ->> 'quality_default')::numeric, 0.5);
  q_reviews    integer := coalesce((filters ->> 'quality_min_reviews')::int, 3);
  q_requests   integer := coalesce((filters ->> 'quality_min_requests')::int, 3);
  qw_rating    numeric := coalesce((filters ->> 'qw_rating')::numeric, 0.6);
  qw_accept    numeric := coalesce((filters ->> 'qw_accept')::numeric, 0.25);
  qw_speed     numeric := coalesce((filters ->> 'qw_speed')::numeric, 0.15);
  speed_fast   numeric := coalesce((filters ->> 'speed_fast')::numeric, 60);
  speed_slow   numeric := coalesce((filters ->> 'speed_slow')::numeric, 720);
  v_slot_max   integer := coalesce((filters ->> 'slot_limit')::int, 8);
begin
  v_to := coalesce((filters ->> 'date_to')::date, v_from + 27);
  if cardinality(v_interests) not between 1 and 10 or not public.valid_interest_tags(v_interests) then
    raise exception 'invalid interests' using errcode = '22023';
  end if;
  if v_from < v_today - 1 or v_to < v_from or v_to - v_from > 60 then
    raise exception 'invalid date range' using errcode = '22023';
  end if;
  if v_time not in ('any', 'morning', 'afternoon', 'evening') or v_party not between 1 and 20
     or v_limit not between 1 and 50 or v_slot_max not between 1 and 20 or cardinality(v_langs) > 10 then
    raise exception 'invalid filters' using errcode = '22023';
  end if;
  if w_tag < 0 or w_sim < 0 or w_q < 0 or w_tag + w_q <= 0 or sim_ceil <= sim_floor or q_default not between 0 and 1 then
    raise exception 'invalid weights' using errcode = '22023';
  end if;
  if qw_rating < 0 or qw_accept < 0 or qw_speed < 0 or qw_rating + qw_accept + qw_speed <= 0
     or speed_slow <= speed_fast or q_reviews < 0 or q_requests < 0 then
    raise exception 'invalid quality weights' using errcode = '22023';
  end if;
  if query_embedding is not null and extensions.vector_dims(query_embedding) <> 1024 then
    raise exception 'query embedding must have 1024 dimensions' using errcode = '22023';
  end if;

  return query
  with cand as (
    select r.*, j.rating_avg, j.rating_count, j.accept_rate, j.avg_response_minutes, j.response_count,
           p.display_name as host_name
    from public.routes r
    join public.jigi_profiles j on j.user_id = r.jigi_id
    join public.profiles p on p.id = r.jigi_id
    where r.status = 'published'
      and j.is_active and p.status = 'active' and p.jigi_status = 'approved'
      and r.jigi_id is distinct from auth.uid()  -- (26) 보는 사람 자신의 루트는 추천하지 않는다
      and r.max_party_size >= v_party
      and (cardinality(v_langs) = 0 or r.languages && v_langs)
  ),
  open_slots as (
    select s.route_id as rid,
           count(*)::int as n,
           (array_agg(s.starts_at order by s.starts_at))[1:v_slot_max] as times
    from public.slots s
    join cand c on c.id = s.route_id
    where s.status = 'open'
      and s.starts_at > now()
      and (s.starts_at at time zone 'Asia/Seoul')::date between v_from and v_to
      and (
        v_time = 'any'
        or (v_time = 'morning' and extract(hour from s.starts_at at time zone 'Asia/Seoul') < 12)
        or (v_time = 'afternoon' and extract(hour from s.starts_at at time zone 'Asia/Seoul') between 12 and 16)
        or (v_time = 'evening' and extract(hour from s.starts_at at time zone 'Asia/Seoul') >= 17)
      )
    group by s.route_id
  ),
  parts as (
    select c.*, o.n, o.times,
           st.stops_json,
           array(select unnest(c.tags) intersect select unnest(v_interests)) as route_hits,
           array(
             select unnest(st.stop_tags) intersect select unnest(v_interests)
             except select unnest(c.tags)
           ) as stop_hits,
           case
             when query_embedding is null or c.embedding is null
               or (v_model is not null and c.embedding_model is distinct from v_model) then null
             else (1 - (c.embedding operator(extensions.<=>) query_embedding))::numeric
           end as cos_sim,
           qs.q
    from cand c
    join open_slots o on o.rid = c.id
    cross join lateral (
      select coalesce(jsonb_agg(jsonb_build_object(
               'place_name', x.place_name, 'area', x.area, 'stay_minutes', x.stay_minutes,
               'activity', x.activity, 'tags', x.tags) order by x.order_no), '[]'::jsonb) as stops_json,
             coalesce((select array_agg(distinct t) from public.route_stops y, unnest(y.tags) as t where y.route_id = c.id),
                      '{}') as stop_tags
      from public.route_stops x
      where x.route_id = c.id
    ) st
    cross join lateral (
      select coalesce(
               (coalesce(qw_rating * comp.rating, 0) + coalesce(qw_accept * comp.accept, 0) + coalesce(qw_speed * comp.speed, 0))
               / nullif(case when comp.rating is null then 0 else qw_rating end
                        + case when comp.accept is null then 0 else qw_accept end
                        + case when comp.speed is null then 0 else qw_speed end, 0),
               q_default) as q
      from (
        select
          case when c.rating_count >= q_reviews and c.rating_avg is not null then least(1, c.rating_avg / 5) end as rating,
          case when c.response_count >= q_requests and c.accept_rate is not null then least(1, c.accept_rate / 100) end as accept,
          case when c.response_count >= q_requests and c.avg_response_minutes is not null
               then greatest(0, least(1, 1 - (c.avg_response_minutes - speed_fast) / (speed_slow - speed_fast))) end as speed
      ) comp
    ) qs
  ),
  scored as (
    select p.*,
           least(1, (cardinality(p.route_hits) + 0.5 * cardinality(p.stop_hits))
                    / least(cardinality(v_interests), 3))::numeric as t_score,
           case when p.cos_sim is null then null
                else greatest(0, least(1, (p.cos_sim - sim_floor) / (sim_ceil - sim_floor))) end as s_norm
    from parts p
  )
  select s.id, s.jigi_id, s.title, s.summary, s.tags, s.vibe, s.duration_minutes, s.area,
         s.max_party_size, s.languages, s.list_price,
         public.mask_name(s.host_name),
         s.stops_json,
         s.route_hits || s.stop_hits,
         round(s.t_score, 4),
         round(s.cos_sim, 4),
         round(s.q, 4),
         round(case
           when s.s_norm is null then (w_tag * s.t_score + w_q * s.q) / (w_tag + w_q)
           else (w_tag * s.t_score + w_sim * s.s_norm + w_q * s.q) / (w_tag + w_sim + w_q)
         end, 4) as final_score,
         s.n,
         s.times
  from scored s
  order by final_score desc, s.n desc, s.published_at desc nulls last, s.id
  limit v_limit;
end;
$$;
revoke execute on function public.match_routes(extensions.vector, jsonb) from public, anon;
grant execute on function public.match_routes(extensions.vector, jsonb) to authenticated;

-- ---------------------------------------------------------------------
-- 18) 관리자 대시보드 회원 수 — roles·지기 상태 기준 (19번 파일 함수에서 members 부분만 바뀜)
--   traveler: traveler 권한 보유, jigi: jigi 권한 보유(승인+정지), jigi_approved: 활동 중, jigi_pending: 심사 중
-- ---------------------------------------------------------------------
create or replace function public.admin_dashboard_stats(p_days integer default 7)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_today timestamptz := ((now() at time zone 'Asia/Seoul')::date)::timestamp at time zone 'Asia/Seoul';
  v_days integer := greatest(least(coalesce(p_days, 7), 365), 0);
  v_since timestamptz;
  v jsonb;
begin
  if not public.is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  v_since := case when v_days = 0 then v_today else now() - make_interval(days => v_days) end;

  select jsonb_build_object(
    'days', v_days,
    'signups_today', (select count(*) from public.profiles where created_at >= v_today),
    'signups_7d', (select count(*) from public.profiles where created_at >= now() - interval '7 days'),
    'members', (select jsonb_build_object(
        'total', count(*),
        'traveler', count(*) filter (where 'traveler' = any(roles)),
        'jigi', count(*) filter (where 'jigi' = any(roles)),
        'jigi_approved', count(*) filter (where jigi_status = 'approved' and status = 'active'),
        'jigi_pending', count(*) filter (where jigi_status = 'pending'),
        'jigi_suspended', count(*) filter (where jigi_status = 'suspended'),
        'admin', count(*) filter (where 'admin' = any(roles)),
        'not_onboarded', count(*) filter (where terms_agreed_at is null and not ('admin' = any(roles))),
        'suspended', count(*) filter (where status = 'suspended'),
        'early_member', count(*) filter (where early_member))
      from public.profiles),
    'published_routes', (select count(*) from public.routes where status = 'published'),
    'bookings', (select jsonb_build_object(
        'requested', count(*) filter (where created_at >= v_since),
        'confirmed', count(*) filter (where confirmed_at >= v_since),
        'completed', count(*) filter (where completed_at >= v_since),
        'expired', count(*) filter (where expired_at >= v_since),
        'cancelled', count(*) filter (where cancelled_at >= v_since),
        'declined', count(*) filter (where status = 'declined' and responded_at >= v_since),
        'late_cancels', count(*) filter (where late_cancel and cancelled_at >= v_since),
        'pending_now', count(*) filter (where status = 'pending'),
        'accepted_manual', count(*) filter (where confirm_mode = 'manual' and confirmed_at is not null and responded_at >= v_since),
        'declined_manual', count(*) filter (where confirm_mode = 'manual' and status = 'declined' and responded_at >= v_since),
        'expired_manual', count(*) filter (where confirm_mode = 'manual' and expired_at >= v_since),
        'avg_response_minutes', round(avg(extract(epoch from (responded_at - created_at)) / 60)
                                  filter (where confirm_mode = 'manual' and responded_at >= v_since)))
      from public.bookings),
    'open_reports', (select count(*) from public.message_reports where status = 'open'),
    'open_safety_reviews', (select count(*) from public.reviews where safety_issue and safety_status = 'open'),
    'reviews', (select jsonb_build_object('count', count(*) filter (where created_at >= v_since),
                                          'avg_rating', round(avg(rating) filter (where created_at >= v_since), 2))
                from public.reviews where author_role = 'traveler'),
    'recommendations', (select jsonb_build_object('total', count(*), 'booked', count(*) filter (where booked),
                                                  'clicked', count(*) filter (where clicked_route_id is not null))
                        from public.recommendation_requests where created_at >= v_since),
    'waitlist', (select jsonb_build_object('total', count(*), 'invited', count(*) filter (where invite_sent_at is not null),
                                           'joined', count(*) filter (where joined_user_id is not null))
                 from public.waitlist_imports)
  ) into v;
  return v;
end;
$$;
