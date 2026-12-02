-- =====================================================================
-- 27. 지기 뱃지 · 인증 관리 (docs/jigi-badges.md)
-- 26번까지 실행한 뒤 실행한다. 여러 번 실행해도 된다 (초기 뱃지는 code가 없을 때만 넣는다).
--
-- 뱃지는 권한(profiles.roles)·지기 상태(jigi_status)와 따로 관리한다. 뱃지가 있어도 권한이 생기지 않는다.
--   badge_definitions        뱃지 종류 (DB로 추가 — 소스 수정 없이 관리자 화면에서 만든다)
--   badge_criteria_versions  발급 기준 버전 (버전마다 통과 점수·메모)
--   badge_criteria           기준 항목 (버전별: 필수 여부·배점·평가 규칙)
--   badge_tiers              단계형 등급 (브론즈·실버·골드 등과 지표 기준)
--   badge_awards             회원별 발급 (pending·active·suspended·expired·revoked·rejected)
--   badge_evidence           항목별 심사 결과·점수·확인 방법·참조 메모 — 관리자만. 신분증 원본·파일은 저장하지 않는다
--   badge_audit_logs         생성·변경·발급·만료·중지·재발급·회수 기록 — 관리자만
--   badge_settings           자동 평가 스위치(꺼짐)·지표 기간·최소 표본·증빙 메모 보관 기간
--   public_jigi_badges (뷰)  공개 화면용: 활성·유효한 뱃지 + 승인·활성 지기만, 점수·증빙·사유 없음
-- 쓰기는 모두 관리자 함수로만 (is_admin()을 함수 안에서 다시 확인). 회원은 어떤 표에도 직접 쓸 수 없다.
-- 추천(match_routes) 점수에는 쓰지 않는다 — 화면 표시용.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1) 표
-- ---------------------------------------------------------------------
create table if not exists public.badge_definitions (
  id                       uuid primary key default gen_random_uuid(),
  code                     text not null unique check (code ~ '^[a-z][a-z0-9_]{2,39}$'),
  category                 text not null check (category in ('identity', 'trust', 'expertise', 'experience', 'quality')),
  badge_type               text not null check (badge_type in ('binary', 'scored', 'tiered', 'limited')),
  -- 다국어 칸은 {"ko": "...", "en": "..."} (둘 다 필수)
  name                     jsonb not null check (jsonb_typeof(name) = 'object' and char_length(name ->> 'ko') between 1 and 40 and char_length(name ->> 'en') between 1 and 40),
  description              jsonb not null default '{}' check (jsonb_typeof(description) = 'object' and char_length(coalesce(description ->> 'ko', '')) <= 300 and char_length(coalesce(description ->> 'en', '')) <= 300),
  criteria_summary         jsonb not null default '{}' check (jsonb_typeof(criteria_summary) = 'object' and char_length(coalesce(criteria_summary ->> 'ko', '')) <= 400 and char_length(coalesce(criteria_summary ->> 'en', '')) <= 400),
  public_detail_label      jsonb check (public_detail_label is null or (jsonb_typeof(public_detail_label) = 'object' and char_length(coalesce(public_detail_label ->> 'ko', '')) <= 30 and char_length(coalesce(public_detail_label ->> 'en', '')) <= 30)),
  icon                     text check (icon ~ '^[a-z-]{1,20}$'),
  icon_path                text check (icon_path ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(png|webp)$'),
  display_order            integer not null default 100 check (display_order between 0 and 10000),
  is_active                boolean not null default true,
  default_validity_days    integer check (default_validity_days between 1 and 3650),
  review_interval_days     integer check (review_interval_days between 1 and 3650),
  max_awards               integer check (max_awards between 1 and 100000),
  cohort                   text check (char_length(cohort) <= 20),
  current_criteria_version integer not null default 1 check (current_criteria_version >= 1),
  created_by               uuid references public.profiles (id) on delete set null,
  created_at               timestamptz not null default now(),
  updated_at               timestamptz not null default now()
);
drop trigger if exists badge_definitions_touch on public.badge_definitions;
create trigger badge_definitions_touch before update on public.badge_definitions
  for each row execute function public.touch_updated_at();

create table if not exists public.badge_criteria_versions (
  badge_id    uuid not null references public.badge_definitions (id) on delete cascade,
  version     integer not null check (version >= 1),
  pass_score  integer check (pass_score between 0 and 1000),
  note        text check (char_length(note) <= 300),
  created_by  uuid references public.profiles (id) on delete set null,
  created_at  timestamptz not null default now(),
  primary key (badge_id, version)
);

create table if not exists public.badge_criteria (
  id                uuid primary key default gen_random_uuid(),
  badge_id          uuid not null,
  criteria_version  integer not null,
  position          integer not null default 0 check (position between 0 and 100),
  criterion_key     text not null check (criterion_key ~ '^[a-z][a-z0-9_]{1,39}$'),
  name              jsonb not null check (jsonb_typeof(name) = 'object' and char_length(name ->> 'ko') between 1 and 60),
  criterion_type    text not null default 'check' check (criterion_type in ('check', 'score', 'metric')),
  required          boolean not null default true,
  maximum_score     integer check (maximum_score between 0 and 1000),
  threshold         numeric check (threshold >= 0),
  evaluation_rules  jsonb not null default '{}' check (jsonb_typeof(evaluation_rules) = 'object'),
  unique (badge_id, criteria_version, criterion_key),
  foreign key (badge_id, criteria_version) references public.badge_criteria_versions (badge_id, version) on delete cascade
);

create table if not exists public.badge_tiers (
  badge_id      uuid not null references public.badge_definitions (id) on delete cascade,
  tier_key      text not null check (tier_key ~ '^[a-z][a-z0-9_]{1,19}$'),
  rank          integer not null check (rank between 1 and 20),
  name          jsonb not null check (jsonb_typeof(name) = 'object' and char_length(name ->> 'ko') between 1 and 30 and char_length(name ->> 'en') between 1 and 30),
  requirements  jsonb not null default '{}' check (jsonb_typeof(requirements) = 'object'),
  primary key (badge_id, tier_key)
);

create table if not exists public.badge_awards (
  id                 uuid primary key default gen_random_uuid(),
  user_id            uuid not null references public.profiles (id) on delete cascade,
  badge_id           uuid not null references public.badge_definitions (id) on delete restrict,
  tier               text,
  status             text not null default 'pending'
                       check (status in ('pending', 'active', 'suspended', 'expired', 'revoked', 'rejected')),
  criteria_version   integer not null,
  cohort             text check (char_length(cohort) <= 20),
  -- 공개해도 되는 검증 결과 한 줄 (예: 자격 취득 언어 "English, Japanese", 전문 분야)
  public_detail      text check (char_length(public_detail) <= 100),
  issuance_reason    text not null check (char_length(issuance_reason) between 1 and 500),
  issued_by          uuid references public.profiles (id) on delete set null,
  issued_at          timestamptz,
  expires_at         timestamptz,
  review_due_at      timestamptz,
  status_reason      text check (char_length(status_reason) <= 500),
  suspended_at       timestamptz,
  revoked_at         timestamptz,
  revocation_reason  text check (char_length(revocation_reason) <= 500),
  previous_award_id  uuid references public.badge_awards (id) on delete set null,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  check (status <> 'revoked' or (revoked_at is not null and revocation_reason is not null)),
  check (status not in ('active', 'suspended', 'expired') or issued_at is not null)
);
-- 같은 회원 · 같은 뱃지는 진행 중(심사 대기·활성·중지)인 것 1건만 — 중복 발급 방지
create unique index if not exists badge_awards_one_live
  on public.badge_awards (user_id, badge_id) where status in ('pending', 'active', 'suspended');
create index if not exists badge_awards_user_idx on public.badge_awards (user_id, status);
create index if not exists badge_awards_badge_idx on public.badge_awards (badge_id, status);
create index if not exists badge_awards_review_idx on public.badge_awards (review_due_at) where status = 'active';
drop trigger if exists badge_awards_touch on public.badge_awards;
create trigger badge_awards_touch before update on public.badge_awards
  for each row execute function public.touch_updated_at();

create table if not exists public.badge_evidence (
  id              uuid primary key default gen_random_uuid(),
  award_id        uuid not null references public.badge_awards (id) on delete cascade,
  criterion_id    uuid not null references public.badge_criteria (id) on delete restrict,
  passed          boolean not null default false,
  score           integer check (score between 0 and 1000),
  -- 확인 방법만 남긴다 (예: '대면 확인', '자격 등록 조회', '교육 이수 기록'). 신분증 번호·사진은 적지 않는다
  method          text check (char_length(method) <= 40),
  reference_note  text check (char_length(reference_note) <= 200),
  checked_by      uuid references public.profiles (id) on delete set null,
  checked_at      timestamptz not null default now(),
  purged_at       timestamptz,
  unique (award_id, criterion_id)
);

create table if not exists public.badge_audit_logs (
  id          bigint generated always as identity primary key,
  badge_id    uuid references public.badge_definitions (id) on delete set null,
  award_id    uuid references public.badge_awards (id) on delete set null,
  user_id     uuid references public.profiles (id) on delete set null,
  action      text not null check (char_length(action) <= 40),
  actor_id    uuid references public.profiles (id) on delete set null,
  detail      jsonb not null default '{}',
  created_at  timestamptz not null default now()
);
create index if not exists badge_audit_logs_award_idx on public.badge_audit_logs (award_id, created_at desc);
create index if not exists badge_audit_logs_badge_idx on public.badge_audit_logs (badge_id, created_at desc);
create index if not exists badge_audit_logs_user_idx on public.badge_audit_logs (user_id, created_at desc);

create table if not exists public.badge_settings (
  id                        boolean primary key default true check (id),
  -- 활동 등급 자동 평가: 실제 활동 데이터가 쌓일 때까지 꺼 둔다 (켜도 지금은 관리자 확인용 지표만 — docs/jigi-badges.md)
  auto_tier_enabled         boolean not null default false,
  tier_lookback_days        integer not null default 180 check (tier_lookback_days between 30 and 730),
  min_response_sample       integer not null default 10 check (min_response_sample between 1 and 1000),
  min_cancel_sample         integer not null default 10 check (min_cancel_sample between 1 and 1000),
  -- 발급이 끝난(만료·회수·반려) 뱃지의 증빙 참조 메모를 지우기까지의 날짜
  evidence_retention_days   integer not null default 365 check (evidence_retention_days between 30 and 3650),
  -- 재검토 임박으로 보여 줄 기간
  review_warning_days       integer not null default 30 check (review_warning_days between 1 and 365),
  updated_at                timestamptz not null default now()
);
insert into public.badge_settings (id) values (true) on conflict (id) do nothing;

-- ---------------------------------------------------------------------
-- 2) 권한: 표는 관리자만 읽는다. 쓰기 권한은 아무에게도 없다 (security definer 함수만)
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['badge_definitions', 'badge_criteria_versions', 'badge_criteria', 'badge_tiers', 'badge_awards',
                           'badge_evidence', 'badge_audit_logs', 'badge_settings'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant select on public.%I to authenticated', t);
    execute format('drop policy if exists "%s: admin read" on public.%I', t, t);
    execute format('create policy "%s: admin read" on public.%I for select to authenticated using ((select public.is_admin()))', t, t);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 3) 공개 뷰 — 활성·유효한 뱃지, 사용 중인 뱃지 종류, 승인·활성 지기만 (지기 활동이 정지되면 자동으로 숨는다).
--    점수·증빙·발급/회수 사유·발급자는 없다.
-- ---------------------------------------------------------------------
create or replace view public.public_jigi_badges as
  select a.user_id, d.code, d.category, d.badge_type, d.name, d.description, d.criteria_summary, d.public_detail_label,
         d.icon, d.icon_path, d.display_order,
         a.tier, t.name as tier_name, t.rank as tier_rank, a.cohort, a.public_detail,
         a.issued_at, a.expires_at, a.review_due_at
  from public.badge_awards a
  join public.badge_definitions d on d.id = a.badge_id
  join public.profiles p on p.id = a.user_id
  join public.jigi_profiles j on j.user_id = a.user_id
  left join public.badge_tiers t on t.badge_id = a.badge_id and t.tier_key = a.tier
  where a.status = 'active' and (a.expires_at is null or a.expires_at > now())
    and d.is_active and p.status = 'active' and p.jigi_status = 'approved' and j.is_active;

revoke all on public.public_jigi_badges from anon, authenticated;
grant select on public.public_jigi_badges to anon, authenticated;

-- 내 지기 뱃지 (계정 화면). 공개 여부와 관계없이 내 것의 상태까지 보여 준다 — 점수·증빙·관리자 사유는 없다
create or replace function public.my_jigi_badges()
returns table (
  code text, category text, badge_type text, name jsonb, description jsonb, criteria_summary jsonb, public_detail_label jsonb,
  icon text, icon_path text, display_order integer, tier text, tier_name jsonb, cohort text, public_detail text,
  status text, issued_at timestamptz, expires_at timestamptz, review_due_at timestamptz, publicly_visible boolean
)
language sql
stable
security definer
set search_path = ''
as $$
  select d.code, d.category, d.badge_type, d.name, d.description, d.criteria_summary, d.public_detail_label,
         d.icon, d.icon_path, d.display_order, a.tier, t.name, a.cohort, a.public_detail,
         case when a.status = 'active' and a.expires_at is not null and a.expires_at <= now() then 'expired' else a.status end,
         a.issued_at, a.expires_at, a.review_due_at,
         exists (select 1 from public.public_jigi_badges v where v.user_id = a.user_id and v.code = d.code)
  from public.badge_awards a
  join public.badge_definitions d on d.id = a.badge_id
  left join public.badge_tiers t on t.badge_id = a.badge_id and t.tier_key = a.tier
  where a.user_id = auth.uid() and a.status in ('active', 'suspended', 'expired') and d.is_active
  order by d.display_order, d.code
$$;
revoke execute on function public.my_jigi_badges() from public, anon;
grant execute on function public.my_jigi_badges() to authenticated;

-- ---------------------------------------------------------------------
-- 4) 도우미 (화면에서 부르지 않음)
-- ---------------------------------------------------------------------
create or replace function public.badge_log(p_badge uuid, p_award uuid, p_user uuid, p_action text, p_detail jsonb)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into public.badge_audit_logs (badge_id, award_id, user_id, action, actor_id, detail)
  values (p_badge, p_award, p_user, p_action, auth.uid(), coalesce(p_detail, '{}'));
$$;
revoke execute on function public.badge_log(uuid, uuid, uuid, text, jsonb) from public, anon, authenticated;

-- 다국어 칸 정리: {"ko","en"}만 남기고 앞뒤 공백 제거, 빈 값은 뺀다
create or replace function public.badge_i18n(p jsonb)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select coalesce(jsonb_strip_nulls(jsonb_build_object(
    'ko', nullif(btrim(coalesce(p ->> 'ko', '')), ''),
    'en', nullif(btrim(coalesce(p ->> 'en', '')), ''))), '{}'::jsonb)
$$;

-- 이 발급(심사 대기)이 기준을 채웠는가: 필수 항목 모두 통과 + 점수 ≤ 배점 + (통과 점수가 있으면) 합계 ≥ 통과 점수
-- 돌려주는 값: null = 충족, 아니면 이유
create or replace function public.badge_award_unmet(p_award uuid)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  a public.badge_awards;
  v_pass integer;
  v_total integer;
  v_missing text;
begin
  select * into a from public.badge_awards where id = p_award;
  select pass_score into v_pass from public.badge_criteria_versions where badge_id = a.badge_id and version = a.criteria_version;
  select string_agg(c.criterion_key, ', ' order by c.position) into v_missing
    from public.badge_criteria c
    left join public.badge_evidence e on e.criterion_id = c.id and e.award_id = a.id
   where c.badge_id = a.badge_id and c.criteria_version = a.criteria_version and c.required
     and not coalesce(e.passed, false);
  if v_missing is not null then
    return 'required criteria not met: ' || v_missing;
  end if;
  if exists (select 1 from public.badge_evidence e join public.badge_criteria c on c.id = e.criterion_id
              where e.award_id = a.id and c.maximum_score is not null and e.score > c.maximum_score) then
    return 'score above maximum';
  end if;
  if v_pass is not null then
    select coalesce(sum(e.score), 0) into v_total from public.badge_evidence e where e.award_id = a.id;
    if v_total < v_pass then
      return format('score %s below pass score %s', v_total, v_pass);
    end if;
  end if;
  return null;
end;
$$;
revoke execute on function public.badge_award_unmet(uuid) from public, anon, authenticated;

-- 증빙 저장 (심사 대기·활성 발급에 항목 키로). p_evidence = [{criterion_key, passed, score, method, note}]
create or replace function public.badge_put_evidence(p_award uuid, p_evidence jsonb)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  a public.badge_awards;
  e jsonb;
  c public.badge_criteria;
  n integer := 0;
begin
  select * into a from public.badge_awards where id = p_award;
  if jsonb_typeof(coalesce(p_evidence, '[]')) <> 'array' then
    raise exception 'invalid evidence' using errcode = '22023';
  end if;
  for e in select * from jsonb_array_elements(coalesce(p_evidence, '[]')) loop
    select * into c from public.badge_criteria
     where badge_id = a.badge_id and criteria_version = a.criteria_version and criterion_key = e ->> 'criterion_key';
    if not found then
      raise exception 'unknown criterion: %', e ->> 'criterion_key' using errcode = '22023';
    end if;
    insert into public.badge_evidence (award_id, criterion_id, passed, score, method, reference_note, checked_by, checked_at)
    values (a.id, c.id, coalesce((e ->> 'passed')::boolean, false), nullif(e ->> 'score', '')::int,
            nullif(left(btrim(coalesce(e ->> 'method', '')), 40), ''), nullif(left(btrim(coalesce(e ->> 'note', '')), 200), ''),
            auth.uid(), now())
    on conflict (award_id, criterion_id) do update
      set passed = excluded.passed, score = excluded.score, method = excluded.method,
          reference_note = excluded.reference_note, checked_by = excluded.checked_by, checked_at = now(), purged_at = null;
    n := n + 1;
  end loop;
  return n;
end;
$$;
revoke execute on function public.badge_put_evidence(uuid, jsonb) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 5) 관리자: 뱃지 종류 만들기·고치기. p_def 칸: code(만들 때만), category, badge_type, name, description,
--    criteria_summary, public_detail_label, icon, icon_path, display_order, is_active, default_validity_days,
--    review_interval_days, max_awards, cohort. 새 뱃지는 기준 버전 1(항목 없음)로 시작한다.
-- ---------------------------------------------------------------------
create or replace function public.admin_save_badge(p_id uuid, p_def jsonb)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := p_id;
  prev public.badge_definitions;
  v_int text[] := array['display_order', 'default_validity_days', 'review_interval_days', 'max_awards'];
  k text;
begin
  if not public.is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  if jsonb_typeof(p_def) is distinct from 'object' then
    raise exception 'invalid badge data' using errcode = '22023';
  end if;
  foreach k in array v_int loop
    if nullif(p_def ->> k, '') is not null and (p_def ->> k) !~ '^\d{1,6}$' then
      raise exception 'invalid number: %', k using errcode = '22023';
    end if;
  end loop;

  if v_id is null then
    insert into public.badge_definitions (
      code, category, badge_type, name, description, criteria_summary, public_detail_label, icon, icon_path,
      display_order, is_active, default_validity_days, review_interval_days, max_awards, cohort, created_by)
    values (
      lower(btrim(p_def ->> 'code')), p_def ->> 'category', p_def ->> 'badge_type', public.badge_i18n(p_def -> 'name'),
      public.badge_i18n(p_def -> 'description'), public.badge_i18n(p_def -> 'criteria_summary'),
      nullif(public.badge_i18n(p_def -> 'public_detail_label'), '{}'::jsonb),
      nullif(p_def ->> 'icon', ''), nullif(p_def ->> 'icon_path', ''),
      coalesce(nullif(p_def ->> 'display_order', '')::int, 100), coalesce((p_def ->> 'is_active')::boolean, true),
      nullif(p_def ->> 'default_validity_days', '')::int, nullif(p_def ->> 'review_interval_days', '')::int,
      nullif(p_def ->> 'max_awards', '')::int, nullif(btrim(coalesce(p_def ->> 'cohort', '')), ''), auth.uid())
    returning id into v_id;
    insert into public.badge_criteria_versions (badge_id, version, note, created_by) values (v_id, 1, '처음 만든 기준', auth.uid());
    perform public.badge_log(v_id, null, null, 'badge.create', jsonb_build_object('code', lower(btrim(p_def ->> 'code'))));
  else
    select * into prev from public.badge_definitions where id = v_id for update;
    if not found then
      raise exception 'badge not found' using errcode = 'P0002';
    end if;
    update public.badge_definitions
       set category = coalesce(p_def ->> 'category', category),
           badge_type = coalesce(p_def ->> 'badge_type', badge_type),
           name = case when p_def ? 'name' then public.badge_i18n(p_def -> 'name') else name end,
           description = case when p_def ? 'description' then public.badge_i18n(p_def -> 'description') else description end,
           criteria_summary = case when p_def ? 'criteria_summary' then public.badge_i18n(p_def -> 'criteria_summary') else criteria_summary end,
           public_detail_label = case when p_def ? 'public_detail_label' then nullif(public.badge_i18n(p_def -> 'public_detail_label'), '{}'::jsonb) else public_detail_label end,
           icon = case when p_def ? 'icon' then nullif(p_def ->> 'icon', '') else icon end,
           icon_path = case when p_def ? 'icon_path' then nullif(p_def ->> 'icon_path', '') else icon_path end,
           display_order = coalesce(nullif(p_def ->> 'display_order', '')::int, display_order),
           is_active = coalesce((p_def ->> 'is_active')::boolean, is_active),
           default_validity_days = case when p_def ? 'default_validity_days' then nullif(p_def ->> 'default_validity_days', '')::int else default_validity_days end,
           review_interval_days = case when p_def ? 'review_interval_days' then nullif(p_def ->> 'review_interval_days', '')::int else review_interval_days end,
           max_awards = case when p_def ? 'max_awards' then nullif(p_def ->> 'max_awards', '')::int else max_awards end,
           cohort = case when p_def ? 'cohort' then nullif(btrim(coalesce(p_def ->> 'cohort', '')), '') else cohort end
     where id = v_id;
    perform public.badge_log(v_id, null, null, 'badge.update',
      jsonb_build_object('fields', (select jsonb_agg(k2) from jsonb_object_keys(p_def) k2)));
  end if;
  return v_id;
end;
$$;

-- 기준 새 버전: p_criteria = [{criterion_key, name:{ko,en}, criterion_type, required, maximum_score, threshold, evaluation_rules, position}]
-- 이미 발급된 뱃지는 발급 당시 버전을 그대로 가리킨다. 새 발급부터 새 버전을 쓴다.
create or replace function public.admin_save_badge_criteria(p_badge uuid, p_criteria jsonb, p_pass_score integer, p_note text)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  d public.badge_definitions;
  v integer;
  c jsonb;
  i integer := 0;
begin
  if not public.is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  select * into d from public.badge_definitions where id = p_badge for update;
  if not found then
    raise exception 'badge not found' using errcode = 'P0002';
  end if;
  if jsonb_typeof(coalesce(p_criteria, '[]')) <> 'array' or jsonb_array_length(coalesce(p_criteria, '[]')) > 30 then
    raise exception 'invalid criteria' using errcode = '22023';
  end if;
  -- 아직 아무도 발급받지 않은 현재 버전은 그대로 고친다 (버전만 늘어나지 않게). 발급이 있으면 새 버전
  if exists (select 1 from public.badge_awards where badge_id = p_badge and criteria_version = d.current_criteria_version) then
    v := d.current_criteria_version + 1;
    insert into public.badge_criteria_versions (badge_id, version, pass_score, note, created_by)
    values (p_badge, v, p_pass_score, nullif(left(btrim(coalesce(p_note, '')), 300), ''), auth.uid());
  else
    v := d.current_criteria_version;
    insert into public.badge_criteria_versions (badge_id, version, pass_score, note, created_by)
    values (p_badge, v, p_pass_score, nullif(left(btrim(coalesce(p_note, '')), 300), ''), auth.uid())
    on conflict (badge_id, version) do update set pass_score = excluded.pass_score, note = excluded.note, created_by = excluded.created_by;
    delete from public.badge_criteria where badge_id = p_badge and criteria_version = v;
  end if;

  for c in select * from jsonb_array_elements(coalesce(p_criteria, '[]')) loop
    i := i + 1;
    insert into public.badge_criteria (badge_id, criteria_version, position, criterion_key, name, criterion_type, required,
                                       maximum_score, threshold, evaluation_rules)
    values (p_badge, v, coalesce(nullif(c ->> 'position', '')::int, i), lower(btrim(c ->> 'criterion_key')),
            public.badge_i18n(c -> 'name'), coalesce(nullif(c ->> 'criterion_type', ''), 'check'),
            coalesce((c ->> 'required')::boolean, true), nullif(c ->> 'maximum_score', '')::int,
            nullif(c ->> 'threshold', '')::numeric, coalesce(c -> 'evaluation_rules', '{}'));
  end loop;
  if exists (select 1 from public.badge_criteria where badge_id = p_badge and criteria_version = v and maximum_score is not null)
     and p_pass_score is not null
     and p_pass_score > (select coalesce(sum(maximum_score), 0) from public.badge_criteria where badge_id = p_badge and criteria_version = v) then
    raise exception 'pass score above total' using errcode = '22023';
  end if;

  update public.badge_definitions set current_criteria_version = v where id = p_badge;
  perform public.badge_log(p_badge, null, null, 'badge.criteria',
    jsonb_build_object('version', v, 'criteria', i, 'pass_score', p_pass_score));
  return v;
end;
$$;

-- 단계 저장 (단계형). p_tiers = [{tier_key, rank, name:{ko,en}, requirements:{...}}] — 통째로 바꾼다.
-- 이미 발급된 단계는 지울 수 없다.
create or replace function public.admin_save_badge_tiers(p_badge uuid, p_tiers jsonb)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  t jsonb;
  n integer := 0;
begin
  if not public.is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  if not exists (select 1 from public.badge_definitions where id = p_badge) then
    raise exception 'badge not found' using errcode = 'P0002';
  end if;
  if jsonb_typeof(coalesce(p_tiers, '[]')) <> 'array' or jsonb_array_length(coalesce(p_tiers, '[]')) > 20 then
    raise exception 'invalid tiers' using errcode = '22023';
  end if;
  if exists (select 1 from public.badge_awards a where a.badge_id = p_badge and a.tier is not null
              and not exists (select 1 from jsonb_array_elements(coalesce(p_tiers, '[]')) x where x ->> 'tier_key' = a.tier)) then
    raise exception 'tier in use' using errcode = '22023';
  end if;
  delete from public.badge_tiers where badge_id = p_badge;
  for t in select * from jsonb_array_elements(coalesce(p_tiers, '[]')) loop
    insert into public.badge_tiers (badge_id, tier_key, rank, name, requirements)
    values (p_badge, lower(btrim(t ->> 'tier_key')), (t ->> 'rank')::int, public.badge_i18n(t -> 'name'), coalesce(t -> 'requirements', '{}'));
    n := n + 1;
  end loop;
  perform public.badge_log(p_badge, null, null, 'badge.tiers', jsonb_build_object('tiers', n));
  return n;
end;
$$;

-- ---------------------------------------------------------------------
-- 6) 관리자: 발급 (한 명 또는 여러 명). p_opts:
--   status        'active'(바로 발급) | 'pending'(심사 대기로 등록 — 증빙을 채운 뒤 승인)
--   reason        발급 사유 (필수)
--   tier, cohort, public_detail, expires_at, review_due_at (비우면 뱃지 기본값으로 계산)
--   evidence      [{criterion_key, passed, score, method, note}] — 받은 사람마다 같은 값으로 저장
-- 대상: 지기 신청 중·승인·활동 정지 회원. 활성 발급은 기준(필수 항목·점수)을 채워야 한다.
-- 사람마다 결과를 돌려준다: {issued:[{user_id, award_id, status}], skipped:[{user_id, reason}]}
-- ---------------------------------------------------------------------
create or replace function public.admin_issue_badge(p_badge uuid, p_users uuid[], p_opts jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  d public.badge_definitions;
  u uuid;
  target public.profiles;
  v_status text := coalesce(nullif(p_opts ->> 'status', ''), 'active');
  v_reason text := nullif(left(btrim(coalesce(p_opts ->> 'reason', '')), 500), '');
  v_tier text := nullif(btrim(coalesce(p_opts ->> 'tier', '')), '');
  v_expires timestamptz := nullif(p_opts ->> 'expires_at', '')::timestamptz;
  v_review timestamptz := nullif(p_opts ->> 'review_due_at', '')::timestamptz;
  v_id uuid;
  v_unmet text;
  issued jsonb := '[]';
  skipped jsonb := '[]';
begin
  if not public.is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  if v_status not in ('active', 'pending') then
    raise exception 'invalid status' using errcode = '22023';
  end if;
  if v_reason is null then
    raise exception 'reason required' using errcode = '22023';
  end if;
  if cardinality(coalesce(p_users, '{}')) not between 1 and 200 then
    raise exception 'choose 1 to 200 members' using errcode = '22023';
  end if;
  -- 뱃지 행을 잠가 한정 발급 수량이 동시에 넘지 않게 한다
  select * into d from public.badge_definitions where id = p_badge for update;
  if not found then
    raise exception 'badge not found' using errcode = 'P0002';
  end if;
  if not d.is_active then
    raise exception 'badge inactive' using errcode = '22023';
  end if;
  if d.badge_type = 'tiered' and (v_tier is null or not exists (select 1 from public.badge_tiers where badge_id = d.id and tier_key = v_tier)) then
    raise exception 'tier required' using errcode = '22023';
  end if;
  if d.badge_type <> 'tiered' and v_tier is not null then
    raise exception 'tier not allowed' using errcode = '22023';
  end if;

  foreach u in array (select array(select distinct x from unnest(p_users) x)) loop
    select * into target from public.profiles where id = u;
    if not found then
      skipped := skipped || jsonb_build_object('user_id', u, 'reason', 'not_found');
      continue;
    end if;
    if u = auth.uid() then
      skipped := skipped || jsonb_build_object('user_id', u, 'reason', 'self');
      continue;
    end if;
    if target.status <> 'active' or target.jigi_status not in ('pending', 'approved', 'suspended') then
      skipped := skipped || jsonb_build_object('user_id', u, 'reason', 'not_jigi');
      continue;
    end if;
    if exists (select 1 from public.badge_awards where user_id = u and badge_id = d.id and status in ('pending', 'active', 'suspended')) then
      skipped := skipped || jsonb_build_object('user_id', u, 'reason', 'already_has');
      continue;
    end if;
    if d.max_awards is not null and (select count(*) from public.badge_awards
          where badge_id = d.id and status in ('active', 'suspended', 'expired', 'revoked')) >= d.max_awards then
      skipped := skipped || jsonb_build_object('user_id', u, 'reason', 'limit_reached');
      continue;
    end if;

    insert into public.badge_awards (user_id, badge_id, tier, status, criteria_version, cohort, public_detail, issuance_reason, issued_by)
    values (u, d.id, v_tier, 'pending', d.current_criteria_version,
            coalesce(nullif(btrim(coalesce(p_opts ->> 'cohort', '')), ''), case when d.badge_type = 'limited' then d.cohort end),
            nullif(left(btrim(coalesce(p_opts ->> 'public_detail', '')), 100), ''), v_reason, auth.uid())
    returning id into v_id;
    perform public.badge_put_evidence(v_id, p_opts -> 'evidence');

    if v_status = 'active' then
      v_unmet := public.badge_award_unmet(v_id);
      if v_unmet is not null then
        delete from public.badge_awards where id = v_id;
        skipped := skipped || jsonb_build_object('user_id', u, 'reason', 'criteria', 'detail', v_unmet);
        continue;
      end if;
      update public.badge_awards
         set status = 'active', issued_at = now(),
             expires_at = coalesce(v_expires, now() + make_interval(days => d.default_validity_days)),
             review_due_at = coalesce(v_review, now() + make_interval(days => d.review_interval_days))
       where id = v_id;
    end if;
    perform public.badge_log(d.id, v_id, u, case when v_status = 'active' then 'award.issue' else 'award.pending' end,
      jsonb_build_object('reason', v_reason, 'tier', v_tier, 'criteria_version', d.current_criteria_version));
    perform public.add_notification(u, 'badge',
      case when v_status = 'active' then '지기 뱃지를 받았어요' else '지기 뱃지 심사가 시작됐어요' end,
      format('%s · 지기 프로필에서 확인할 수 있어요.', d.name ->> 'ko'), '/partner/me', null)
      where v_status = 'active';
    issued := issued || jsonb_build_object('user_id', u, 'award_id', v_id, 'status', v_status);
  end loop;
  return jsonb_build_object('issued', issued, 'skipped', skipped);
end;
$$;

-- ---------------------------------------------------------------------
-- 7) 관리자: 발급 상태 바꾸기. p_action:
--   approve  pending → active (기준 충족 필요)        reject  pending → rejected (사유)
--   suspend  active → suspended (사유)                 resume  suspended → active
--   revoke   pending·active·suspended → revoked (사유) reissue expired·revoked → 새 발급(active, 기준 충족 필요)
--   update   날짜·공개 상세·단계 고치기 (active·suspended·pending)
--   evidence 증빙 저장 (pending·active)
-- p_opts: reason, expires_at, review_due_at, public_detail, tier, evidence
-- ---------------------------------------------------------------------
create or replace function public.admin_set_badge_award(p_award uuid, p_action text, p_opts jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  a public.badge_awards;
  d public.badge_definitions;
  v_reason text := nullif(left(btrim(coalesce(p_opts ->> 'reason', '')), 500), '');
  v_expires timestamptz := nullif(p_opts ->> 'expires_at', '')::timestamptz;
  v_review timestamptz := nullif(p_opts ->> 'review_due_at', '')::timestamptz;
  v_unmet text;
  v_new uuid;
  v_to text;
begin
  if not public.is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  select * into a from public.badge_awards where id = p_award for update;
  if not found then
    raise exception 'award not found' using errcode = 'P0002';
  end if;
  if a.user_id = auth.uid() then
    raise exception 'cannot change your own badge' using errcode = '42501';
  end if;
  select * into d from public.badge_definitions where id = a.badge_id;

  if p_action = 'approve' then
    if a.status <> 'pending' then raise exception 'not pending' using errcode = '22023'; end if;
    if p_opts ? 'evidence' then perform public.badge_put_evidence(a.id, p_opts -> 'evidence'); end if;
    v_unmet := public.badge_award_unmet(a.id);
    if v_unmet is not null then raise exception '%', v_unmet using errcode = '22023'; end if;
    update public.badge_awards
       set status = 'active', issued_at = now(), issued_by = auth.uid(),
           expires_at = coalesce(v_expires, now() + make_interval(days => d.default_validity_days)),
           review_due_at = coalesce(v_review, now() + make_interval(days => d.review_interval_days))
     where id = a.id;
    v_to := 'active';
    perform public.add_notification(a.user_id, 'badge', '지기 뱃지를 받았어요',
      format('%s · 지기 프로필에서 확인할 수 있어요.', d.name ->> 'ko'), '/partner/me', null);
  elsif p_action = 'reject' then
    if a.status <> 'pending' then raise exception 'not pending' using errcode = '22023'; end if;
    if v_reason is null then raise exception 'reason required' using errcode = '22023'; end if;
    update public.badge_awards set status = 'rejected', status_reason = v_reason where id = a.id;
    v_to := 'rejected';
  elsif p_action = 'suspend' then
    if a.status <> 'active' then raise exception 'not active' using errcode = '22023'; end if;
    if v_reason is null then raise exception 'reason required' using errcode = '22023'; end if;
    update public.badge_awards set status = 'suspended', suspended_at = now(), status_reason = v_reason where id = a.id;
    v_to := 'suspended';
  elsif p_action = 'resume' then
    if a.status <> 'suspended' then raise exception 'not suspended' using errcode = '22023'; end if;
    update public.badge_awards set status = 'active', suspended_at = null, status_reason = v_reason where id = a.id;
    v_to := 'active';
  elsif p_action = 'revoke' then
    if a.status not in ('pending', 'active', 'suspended') then raise exception 'not revocable' using errcode = '22023'; end if;
    if v_reason is null then raise exception 'reason required' using errcode = '22023'; end if;
    update public.badge_awards set status = 'revoked', revoked_at = now(), revocation_reason = v_reason where id = a.id;
    v_to := 'revoked';
    perform public.add_notification(a.user_id, 'badge', '지기 뱃지가 회수됐어요',
      format('%s · 궁금한 점은 운영팀에 문의해 주세요.', d.name ->> 'ko'), '/partner/me', null);
  elsif p_action = 'reissue' then
    if a.status not in ('expired', 'revoked') then raise exception 'not reissuable' using errcode = '22023'; end if;
    if v_reason is null then raise exception 'reason required' using errcode = '22023'; end if;
    if not d.is_active then raise exception 'badge inactive' using errcode = '22023'; end if;
    insert into public.badge_awards (user_id, badge_id, tier, status, criteria_version, cohort, public_detail, issuance_reason, issued_by, previous_award_id)
    values (a.user_id, a.badge_id, coalesce(nullif(p_opts ->> 'tier', ''), a.tier), 'pending', d.current_criteria_version, a.cohort,
            coalesce(nullif(left(btrim(coalesce(p_opts ->> 'public_detail', '')), 100), ''), a.public_detail), v_reason, auth.uid(), a.id)
    returning id into v_new;
    perform public.badge_put_evidence(v_new, p_opts -> 'evidence');
    v_unmet := public.badge_award_unmet(v_new);
    if v_unmet is not null then raise exception '%', v_unmet using errcode = '22023'; end if;
    update public.badge_awards
       set status = 'active', issued_at = now(),
           expires_at = coalesce(v_expires, now() + make_interval(days => d.default_validity_days)),
           review_due_at = coalesce(v_review, now() + make_interval(days => d.review_interval_days))
     where id = v_new;
    perform public.badge_log(a.badge_id, v_new, a.user_id, 'award.reissue', jsonb_build_object('previous', a.id, 'reason', v_reason));
    return jsonb_build_object('award_id', v_new, 'status', 'active');
  elsif p_action = 'update' then
    if a.status not in ('pending', 'active', 'suspended') then raise exception 'not editable' using errcode = '22023'; end if;
    if d.badge_type = 'tiered' and p_opts ? 'tier'
       and not exists (select 1 from public.badge_tiers where badge_id = d.id and tier_key = p_opts ->> 'tier') then
      raise exception 'tier required' using errcode = '22023';
    end if;
    update public.badge_awards
       set expires_at = case when p_opts ? 'expires_at' then v_expires else expires_at end,
           review_due_at = case when p_opts ? 'review_due_at' then v_review else review_due_at end,
           public_detail = case when p_opts ? 'public_detail' then nullif(left(btrim(coalesce(p_opts ->> 'public_detail', '')), 100), '') else public_detail end,
           tier = case when d.badge_type = 'tiered' and p_opts ? 'tier' then p_opts ->> 'tier' else tier end
     where id = a.id;
    v_to := a.status;
  elsif p_action = 'evidence' then
    if a.status not in ('pending', 'active') then raise exception 'not editable' using errcode = '22023'; end if;
    perform public.badge_put_evidence(a.id, p_opts -> 'evidence');
    v_to := a.status;
  else
    raise exception 'invalid action' using errcode = '22023';
  end if;

  perform public.badge_log(a.badge_id, a.id, a.user_id, 'award.' || p_action,
    jsonb_strip_nulls(jsonb_build_object('from', a.status, 'to', v_to, 'reason', v_reason,
      'expires_at', v_expires, 'review_due_at', v_review)));
  return jsonb_build_object('award_id', a.id, 'status', v_to);
end;
$$;

-- 설정 (자동 평가 스위치·지표 기간·최소 표본·보관 기간)
create or replace function public.admin_save_badge_settings(p jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  update public.badge_settings
     set auto_tier_enabled = coalesce((p ->> 'auto_tier_enabled')::boolean, auto_tier_enabled),
         tier_lookback_days = coalesce(nullif(p ->> 'tier_lookback_days', '')::int, tier_lookback_days),
         min_response_sample = coalesce(nullif(p ->> 'min_response_sample', '')::int, min_response_sample),
         min_cancel_sample = coalesce(nullif(p ->> 'min_cancel_sample', '')::int, min_cancel_sample),
         evidence_retention_days = coalesce(nullif(p ->> 'evidence_retention_days', '')::int, evidence_retention_days),
         review_warning_days = coalesce(nullif(p ->> 'review_warning_days', '')::int, review_warning_days),
         updated_at = now()
   where id;
  perform public.badge_log(null, null, null, 'settings.update', p);
end;
$$;

-- ---------------------------------------------------------------------
-- 8) 매일: 만료 처리 · 증빙 메모 정리 · 오래된 뱃지 기록 정리 (관리 기록과 같은 보관 기간)
-- ---------------------------------------------------------------------
create or replace function public.run_badge_jobs()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  s public.badge_settings;
  n_exp integer;
  n_purge integer;
  n_logs integer;
  r record;
begin
  select * into s from public.badge_settings where id;
  n_exp := 0;
  for r in update public.badge_awards set status = 'expired'
            where status in ('active', 'suspended') and expires_at is not null and expires_at <= now()
            returning id, badge_id, user_id loop
    insert into public.badge_audit_logs (badge_id, award_id, user_id, action, detail)
    values (r.badge_id, r.id, r.user_id, 'award.expire', '{}');
    n_exp := n_exp + 1;
  end loop;
  update public.badge_evidence e
     set reference_note = null, purged_at = now()
    from public.badge_awards a
   where a.id = e.award_id and e.purged_at is null and e.reference_note is not null
     and a.status in ('expired', 'revoked', 'rejected')
     and coalesce(a.revoked_at, a.expires_at, a.updated_at) < now() - make_interval(days => s.evidence_retention_days);
  get diagnostics n_purge = row_count;
  delete from public.badge_audit_logs
   where created_at < now() - make_interval(months => (select audit_log_months from public.data_retention where id));
  get diagnostics n_logs = row_count;
  return jsonb_build_object('expired', n_exp, 'evidence_purged', n_purge, 'logs_deleted', n_logs);
end;
$$;

revoke execute on function public.admin_save_badge(uuid, jsonb) from public, anon;
revoke execute on function public.admin_save_badge_criteria(uuid, jsonb, integer, text) from public, anon;
revoke execute on function public.admin_save_badge_tiers(uuid, jsonb) from public, anon;
revoke execute on function public.admin_issue_badge(uuid, uuid[], jsonb) from public, anon;
revoke execute on function public.admin_set_badge_award(uuid, text, jsonb) from public, anon;
revoke execute on function public.admin_save_badge_settings(jsonb) from public, anon;
revoke execute on function public.run_badge_jobs() from public, anon, authenticated;
grant execute on function public.admin_save_badge(uuid, jsonb) to authenticated;
grant execute on function public.admin_save_badge_criteria(uuid, jsonb, integer, text) to authenticated;
grant execute on function public.admin_save_badge_tiers(uuid, jsonb) to authenticated;
grant execute on function public.admin_issue_badge(uuid, uuid[], jsonb) to authenticated;
grant execute on function public.admin_set_badge_award(uuid, text, jsonb) to authenticated;
grant execute on function public.admin_save_badge_settings(jsonb) to authenticated;

select cron.unschedule(jobid) from cron.job where jobname = 'yeonon-badge-jobs';
select cron.schedule('yeonon-badge-jobs', '40 19 * * *', 'select public.run_badge_jobs()');

-- ---------------------------------------------------------------------
-- 9) 뱃지 이미지: 공개 버킷 badge-icons (png·webp, 256KB). 올리기·지우기는 관리자만
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('badge-icons', 'badge-icons', true, 262144, array['image/png', 'image/webp'])
on conflict (id) do update set public = true, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "badge-icons: admin upload" on storage.objects;
create policy "badge-icons: admin upload" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'badge-icons' and (select public.is_admin())
              and name ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(png|webp)$');
drop policy if exists "badge-icons: admin delete" on storage.objects;
create policy "badge-icons: admin delete" on storage.objects
  for delete to authenticated
  using (bucket_id = 'badge-icons' and (select public.is_admin()));

-- ---------------------------------------------------------------------
-- 10) 초기 뱃지 (code가 없을 때만). 공개 문구는 '확인·이수 사실'만 — 안전을 보장한다는 표현은 쓰지 않는다
-- ---------------------------------------------------------------------
create or replace function public.badge_seed(p_def jsonb, p_criteria jsonb, p_pass integer, p_tiers jsonb default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid;
  c jsonb;
  t jsonb;
  i integer := 0;
begin
  if exists (select 1 from public.badge_definitions where code = p_def ->> 'code') then
    return;
  end if;
  insert into public.badge_definitions (code, category, badge_type, name, description, criteria_summary, public_detail_label, icon,
                                        display_order, is_active, default_validity_days, review_interval_days, max_awards, cohort)
  values (p_def ->> 'code', p_def ->> 'category', p_def ->> 'badge_type', p_def -> 'name', coalesce(p_def -> 'description', '{}'),
          coalesce(p_def -> 'criteria_summary', '{}'), p_def -> 'public_detail_label', p_def ->> 'icon',
          (p_def ->> 'display_order')::int, coalesce((p_def ->> 'is_active')::boolean, true),
          nullif(p_def ->> 'default_validity_days', '')::int, nullif(p_def ->> 'review_interval_days', '')::int,
          nullif(p_def ->> 'max_awards', '')::int, p_def ->> 'cohort')
  returning id into v_id;
  insert into public.badge_criteria_versions (badge_id, version, pass_score, note) values (v_id, 1, p_pass, '초기 기준');
  for c in select * from jsonb_array_elements(p_criteria) loop
    i := i + 1;
    insert into public.badge_criteria (badge_id, criteria_version, position, criterion_key, name, criterion_type, required, maximum_score, evaluation_rules)
    values (v_id, 1, i, c ->> 'criterion_key', c -> 'name', coalesce(c ->> 'criterion_type', 'check'),
            coalesce((c ->> 'required')::boolean, true), nullif(c ->> 'maximum_score', '')::int, coalesce(c -> 'evaluation_rules', '{}'));
  end loop;
  for t in select * from jsonb_array_elements(coalesce(p_tiers, '[]')) loop
    insert into public.badge_tiers (badge_id, tier_key, rank, name, requirements)
    values (v_id, t ->> 'tier_key', (t ->> 'rank')::int, t -> 'name', t -> 'requirements');
  end loop;
  insert into public.badge_audit_logs (badge_id, action, detail) values (v_id, 'badge.create', jsonb_build_object('code', p_def ->> 'code', 'seed', true));
end;
$$;
revoke execute on function public.badge_seed(jsonb, jsonb, integer, jsonb) from public, anon, authenticated;

select public.badge_seed(
  '{"code":"jigi_classic","category":"identity","badge_type":"limited","icon":"star","display_order":10,"cohort":"1기",
    "name":{"ko":"지기 클래식","en":"Jigi Classic"},
    "description":{"ko":"연온 지기 클래식 1기로 함께한 지기예요.","en":"One of YEONON''s first-cohort Classic jigis."},
    "criteria_summary":{"ko":"클래식 1기 모집에 참여해 인터뷰, 필수 프로필 작성, 운영 정책 동의를 마치고 운영팀 승인을 받았어요.","en":"Joined the first Classic cohort: interview, complete profile, agreed to our operating policy, and approved by the YEONON team."}}',
  '[{"criterion_key":"interview","name":{"ko":"인터뷰","en":"Interview"}},
    {"criterion_key":"profile_complete","name":{"ko":"필수 프로필 작성","en":"Required profile"}},
    {"criterion_key":"policy_agreed","name":{"ko":"운영 정책 동의","en":"Operating policy agreed"}},
    {"criterion_key":"admin_approval","name":{"ko":"관리자 승인","en":"Admin approval"}}]', null);

select public.badge_seed(
  '{"code":"identity_verified","category":"trust","badge_type":"binary","icon":"id","display_order":20,
    "name":{"ko":"본인 확인","en":"Identity Verified"},
    "description":{"ko":"연온 운영팀이 본인 확인 절차를 마친 지기예요.","en":"The YEONON team has completed an identity check for this jigi."},
    "criteria_summary":{"ko":"적법한 본인 확인 절차를 마치고 운영팀이 확인했어요. 신분증 원본은 보관하지 않아요.","en":"Completed a lawful identity check, confirmed by the YEONON team. We don''t keep copies of ID documents."}}',
  '[{"criterion_key":"identity_check","name":{"ko":"본인 확인 절차 완료","en":"Identity check completed"}}]', null);

select public.badge_seed(
  '{"code":"safety_trained","category":"trust","badge_type":"binary","icon":"shield","display_order":30,"review_interval_days":365,
    "name":{"ko":"안전교육 이수","en":"Safety Trained"},
    "description":{"ko":"연온 안전교육과 응급상황 대응 교육을 이수한 지기예요.","en":"This jigi completed YEONON''s safety and emergency-response training."},
    "criteria_summary":{"ko":"본인 확인, 운영팀 인터뷰, 안전교육, 응급상황 대응 교육·평가, 개인정보 보호·행동수칙 동의, 신고·비상연락 절차 숙지를 모두 마쳤어요. 매년 다시 확인해요. 교육 이수를 나타내며 안전을 보장한다는 뜻은 아니에요.","en":"Completed an identity check, an interview, safety training, emergency-response training and assessment, agreed to our privacy and conduct rules, and learned how to report and reach emergency contacts. Reviewed every year. It shows training was completed — it isn''t a guarantee of safety."}}',
  '[{"criterion_key":"identity_check","criterion_type":"score","maximum_score":20,"name":{"ko":"본인 및 신원 확인","en":"Identity check"}},
    {"criterion_key":"admin_interview","criterion_type":"score","maximum_score":15,"name":{"ko":"관리자 인터뷰","en":"Admin interview"}},
    {"criterion_key":"safety_course","criterion_type":"score","maximum_score":20,"name":{"ko":"안전교육 이수","en":"Safety course"}},
    {"criterion_key":"emergency_training","criterion_type":"score","maximum_score":20,"name":{"ko":"응급상황 대응 교육 및 평가","en":"Emergency response training and assessment"}},
    {"criterion_key":"conduct_agreement","criterion_type":"score","maximum_score":15,"name":{"ko":"개인정보 보호 및 행동수칙 동의","en":"Privacy and code of conduct"}},
    {"criterion_key":"reporting_procedure","criterion_type":"score","maximum_score":10,"name":{"ko":"신고 및 비상연락 절차 숙지","en":"Reporting and emergency contacts"}}]', null);

select public.badge_seed(
  '{"code":"licensed_tourist_guide","category":"expertise","badge_type":"binary","icon":"book","display_order":40,"review_interval_days":365,
    "name":{"ko":"관광통역안내사","en":"Licensed Tourist Guide"},
    "public_detail_label":{"ko":"자격 취득 언어","en":"Licensed in"},
    "description":{"ko":"관광통역안내사 국가자격을 가진 지기예요.","en":"This jigi holds Korea''s national Tourist Interpretation Guide license."},
    "criteria_summary":{"ko":"관광통역안내사 국가자격과 등록 상태, 회원 본인 명의를 운영팀이 확인했어요. 매년, 그리고 자격이 바뀌면 다시 확인해요.","en":"The YEONON team checked the national license, its registration status and that it''s in this member''s name. Reviewed every year and whenever the license changes."}}',
  '[{"criterion_key":"national_license","name":{"ko":"국가자격 보유 확인","en":"National license"}},
    {"criterion_key":"registration_status","name":{"ko":"자격 등록 상태 확인","en":"Registration status"}},
    {"criterion_key":"name_match","name":{"ko":"회원 본인과 자격증 명의 일치","en":"Name matches the member"}},
    {"criterion_key":"license_language","name":{"ko":"자격 취득 언어 기록","en":"Licensed language recorded"},"evaluation_rules":{"records":"public_detail"}}]', null);

-- 활동 등급 (꺼진 상태로 기준만 등록 — 자동 평가는 badge_settings.auto_tier_enabled, 실제 데이터가 쌓인 뒤)
--   지표: completed_meetups(완료 동행), reviews(후기 수), avg_rating(평균 만족도), response_rate(응답률, 최근 180일),
--         jigi_cancel_rate_max(지기 귀책 취소율 상한, 최근 180일), active_days(승인 후 활동 기간)
select public.badge_seed(
  '{"code":"jigi_level","category":"experience","badge_type":"tiered","icon":"spark","display_order":50,"is_active":false,
    "name":{"ko":"지기 활동 등급","en":"Jigi Level"},
    "description":{"ko":"연온에서 쌓은 실제 동행 기록과 후기로 매긴 활동 등급이에요.","en":"A level earned from completed meetups and reviews on YEONON."},
    "criteria_summary":{"ko":"완료한 동행, 후기, 평균 만족도, 응답률, 지기 귀책 취소율, 활동 기간을 보고, 유효한 안전교육 인증이 있을 때 운영팀이 최종 승인해요.","en":"Based on completed meetups, reviews, average rating, response rate, jigi-side cancellations and time active, with valid safety training — finally approved by the YEONON team."}}',
  '[{"criterion_key":"activity_metrics","criterion_type":"metric","name":{"ko":"활동 지표 충족 (단계 기준)","en":"Activity metrics (tier rules)"}},
    {"criterion_key":"safety_trained_valid","name":{"ko":"유효한 안전교육 인증","en":"Valid Safety Trained badge"},"evaluation_rules":{"requires_badge":"safety_trained"}},
    {"criterion_key":"no_safety_violation","name":{"ko":"확인된 중대한 안전 위반 없음","en":"No confirmed serious safety violation"}},
    {"criterion_key":"no_open_investigation","name":{"ko":"조사 중인 중대한 안전 신고 없음","en":"No open serious safety investigation"}},
    {"criterion_key":"admin_approval","name":{"ko":"관리자 최종 승인","en":"Final admin approval"}}]', null,
  '[{"tier_key":"bronze","rank":1,"name":{"ko":"브론즈","en":"Bronze"},"requirements":{"completed_meetups":5,"reviews":3,"avg_rating":4.0,"response_rate":0.80,"jigi_cancel_rate_max":0.20,"active_days":14}},
    {"tier_key":"silver","rank":2,"name":{"ko":"실버","en":"Silver"},"requirements":{"completed_meetups":20,"reviews":10,"avg_rating":4.3,"response_rate":0.90,"jigi_cancel_rate_max":0.10,"active_days":60}},
    {"tier_key":"gold","rank":3,"name":{"ko":"골드","en":"Gold"},"requirements":{"completed_meetups":50,"reviews":25,"avg_rating":4.5,"response_rate":0.95,"jigi_cancel_rate_max":0.05,"active_days":120}}]');
