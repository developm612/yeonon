-- =====================================================================
-- 28. 쿠폰 (docs/coupons.md)
-- 27번까지 실행한 뒤 실행한다. 여러 번 실행해도 된다 (MEMBER100 캠페인은 code가 없을 때만 넣는다).
--
--   coupon_campaigns  쿠폰 캠페인 (코드·할인율·최대 할인액·사용 기간·선착순 한도·켜기/끄기)
--   user_coupons      회원이 받은 쿠폰 (issued → used / expired). 회원 1명당 캠페인 1장
--   bookings.coupon_id · coupon_name  예약 가격 스냅샷에 쓴 쿠폰
--
-- 쓰기는 모두 함수로만 한다 (security definer). 회원은 어떤 표에도 직접 쓸 수 없다.
--   claim_coupon(code)              받기 — 캠페인 행을 잠가 선착순 한도를 정확히 지킨다
--   coupon_campaign_public(code)    로그인 없이: 이름·할인율·한도·남은 수량·상태만 (개인정보 없음)
--   my_coupons()                    내 쿠폰 (만료가 지난 issued는 expired로)
--   booking_quote(route, coupon)    가격 미리 보기 (쿠폰이 이득일 때만 쿠폰 적용)
--   request_booking(..., coupon)    예약 요청 때 쿠폰 사용(used). 예약 1건에 쿠폰 1장
--   예약이 거절·만료·취소로 끝나면 트리거가 쿠폰을 되돌린다 (이미 만료된 쿠폰은 expired)
--   admin_save_coupon_campaign      켜기/끄기·한도·기간 (관리자, audit_log 기록)
--
-- 할인 규칙: 쿠폰과 프로모션은 합산하지 않는다. 할인액이 더 큰 쪽 하나만 적용하고,
--   쿠폰이 이득이 아니면(같거나 작으면) 쿠폰을 쓰지 않는다(소모하지 않음). 결제가 없으므로 가격 스냅샷·기록에만 남는다.
-- 기존 'Early member' 프로모션은 건드리지 않는다 — 오픈 때 관리자 화면에서 끈다 (docs/coupons.md 배포 순서).
-- 되돌리기: supabase/rollback/20261204000028_coupons_rollback.sql
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1) 표
-- ---------------------------------------------------------------------
create table if not exists public.coupon_campaigns (
  id              uuid primary key default gen_random_uuid(),
  code            text not null unique check (code ~ '^[A-Z0-9_]{3,30}$'),
  name            text not null check (char_length(name) between 2 and 60),
  discount_rate   integer not null check (discount_rate between 1 and 100),
  max_discount    integer check (max_discount is null or max_discount >= 0),       -- 원, null = 한도 없음
  valid_interval  interval not null default '2 months' check (valid_interval > interval '0'),  -- 받은 시점부터 사용 기간
  starts_at       timestamptz,                                                    -- 받기 시작 (null = 켜면 바로)
  ends_at         timestamptz,                                                    -- 받기 끝 (null = 수량이 다 나갈 때까지)
  total_limit     integer not null default 10 check (total_limit between 1 and 100000),
  claimed_count   integer not null default 0 check (claimed_count >= 0),
  is_active       boolean not null default false,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  check (starts_at is null or ends_at is null or ends_at > starts_at),
  check (claimed_count <= total_limit)
);

drop trigger if exists coupon_campaigns_touch on public.coupon_campaigns;
create trigger coupon_campaigns_touch before update on public.coupon_campaigns
  for each row execute function public.touch_updated_at();

create table if not exists public.user_coupons (
  id               uuid primary key default gen_random_uuid(),
  user_id          uuid not null references public.profiles (id) on delete cascade,
  campaign_id      uuid not null references public.coupon_campaigns (id) on delete restrict,
  status           text not null default 'issued' check (status in ('issued', 'used', 'expired')),
  issued_at        timestamptz not null default now(),
  expires_at       timestamptz not null,
  used_booking_id  uuid references public.bookings (id) on delete set null,
  used_at          timestamptz,
  unique (user_id, campaign_id),
  check (expires_at > issued_at),
  check (status <> 'used' or used_at is not null)
);

create index if not exists user_coupons_user_idx on public.user_coupons (user_id, issued_at desc);
create index if not exists user_coupons_campaign_idx on public.user_coupons (campaign_id, issued_at);
create index if not exists user_coupons_issued_due_idx on public.user_coupons (expires_at) where status = 'issued';

alter table public.bookings add column if not exists coupon_id uuid references public.user_coupons (id) on delete set null;
alter table public.bookings add column if not exists coupon_name text check (char_length(coupon_name) <= 60);
-- 쿠폰 1장은 진행 중·완료 예약 1건에만 (함수의 잠금이 먼저 막고, 이 인덱스가 한 번 더 막는다)
create unique index if not exists bookings_one_live_per_coupon
  on public.bookings (coupon_id) where coupon_id is not null and status in ('pending', 'confirmed', 'completed');

-- 읽기 권한: 캠페인 표는 관리자만 (공개 정보는 coupon_campaign_public 함수로), 받은 쿠폰은 본인·관리자
alter table public.coupon_campaigns enable row level security;
revoke all on public.coupon_campaigns from anon, authenticated;
grant select on public.coupon_campaigns to authenticated;
drop policy if exists "coupon_campaigns: admin read" on public.coupon_campaigns;
create policy "coupon_campaigns: admin read" on public.coupon_campaigns
  for select to authenticated using ((select public.is_admin()));

alter table public.user_coupons enable row level security;
revoke all on public.user_coupons from anon, authenticated;
grant select on public.user_coupons to authenticated;
drop policy if exists "user_coupons: own or admin" on public.user_coupons;
create policy "user_coupons: own or admin" on public.user_coupons
  for select to authenticated using (user_id = (select auth.uid()) or (select public.is_admin()));

-- ---------------------------------------------------------------------
-- 2) 도우미
-- ---------------------------------------------------------------------
-- 쿠폰 할인액 (원). 최종 가격 계산은 프로모션과 같은 방식(정가 × (100 - 할인율) / 100, 원 단위 내림) + 최대 할인액
create or replace function public.coupon_discount(p_price integer, p_rate integer, p_max integer)
returns integer
language sql
immutable
set search_path = ''
as $$
  select least(p_price - p_price * (100 - p_rate) / 100, coalesce(p_max, p_price))
$$;

-- 지금 상태 (issued인데 만료 시각이 지났으면 expired — 매일 작업이 표에도 반영한다)
create or replace function public.coupon_state(p_status text, p_expires timestamptz)
returns text
language sql
stable
set search_path = ''
as $$
  select case when p_status = 'issued' and p_expires <= now() then 'expired' else p_status end
$$;

-- 캠페인 상태: open / sold_out / ended / upcoming / off
create or replace function public.coupon_campaign_state(c public.coupon_campaigns)
returns text
language sql
stable
set search_path = ''
as $$
  select case
    when not c.is_active then 'off'
    when c.ends_at is not null and c.ends_at <= now() then 'ended'
    when c.starts_at is not null and c.starts_at > now() then 'upcoming'
    when c.claimed_count >= c.total_limit then 'sold_out'
    else 'open' end
$$;

revoke execute on function public.coupon_campaign_state(public.coupon_campaigns) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 3) 받기 — 결과 코드: claimed / already_claimed / sold_out / ended / not_eligible / login_required
--   받을 수 있는 사람: 여행자 권한(roles에 traveler)이 있는 활동 회원 + 가입(온보딩) 완료.
--   캠페인 행을 잠가(for update) 동시에 눌러도 한도 안에서만 나간다. (회원+캠페인) 유니크가 한 번 더 막는다.
--   예) select public.claim_coupon('MEMBER100');
--       → {"result":"claimed","coupon_id":"…","expires_at":"…","remaining":9}
-- ---------------------------------------------------------------------
create or replace function public.claim_coupon(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
  v_me public.profiles;
  c public.coupon_campaigns;
  u public.user_coupons;
  v_state text;
begin
  if me is null then
    return jsonb_build_object('result', 'login_required');
  end if;
  select * into v_me from public.profiles where id = me;
  if not found or v_me.status <> 'active' or not ('traveler' = any(v_me.roles)) or v_me.terms_agreed_at is null then
    return jsonb_build_object('result', 'not_eligible');
  end if;

  select * into c from public.coupon_campaigns where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then
    return jsonb_build_object('result', 'ended');
  end if;

  -- 이미 받았으면 (캠페인이 끝났어도) 내 쿠폰을 알려 준다
  select * into u from public.user_coupons where user_id = me and campaign_id = c.id;
  if found then
    return jsonb_build_object('result', 'already_claimed', 'coupon_id', u.id, 'expires_at', u.expires_at,
                              'status', public.coupon_state(u.status, u.expires_at));
  end if;

  v_state := public.coupon_campaign_state(c);
  if v_state = 'sold_out' then
    return jsonb_build_object('result', 'sold_out', 'remaining', 0);
  elsif v_state <> 'open' then
    return jsonb_build_object('result', 'ended');
  end if;

  insert into public.user_coupons (user_id, campaign_id, issued_at, expires_at)
  values (me, c.id, now(), now() + c.valid_interval)
  returning * into u;
  update public.coupon_campaigns set claimed_count = claimed_count + 1 where id = c.id;

  return jsonb_build_object('result', 'claimed', 'coupon_id', u.id, 'expires_at', u.expires_at,
                            'remaining', c.total_limit - c.claimed_count - 1);
end;
$$;

revoke execute on function public.claim_coupon(text) from public, anon;
grant execute on function public.claim_coupon(text) to authenticated;

-- ---------------------------------------------------------------------
-- 4) 공개 정보 (로그인 없이) — 쿠폰 페이지·홈 팝업이 쓴다. 회원 정보는 없다.
--   예) select public.coupon_campaign_public('MEMBER100');
--       → {"code":"MEMBER100","name":"Member 100% coupon","discount_rate":100,"max_discount":null,
--          "total_limit":10,"remaining":7,"state":"open","valid_months":2,"valid_days":0}
-- ---------------------------------------------------------------------
create or replace function public.coupon_campaign_public(p_code text)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'code', c.code, 'name', c.name, 'discount_rate', c.discount_rate, 'max_discount', c.max_discount,
    'total_limit', c.total_limit, 'remaining', greatest(c.total_limit - c.claimed_count, 0),
    'state', public.coupon_campaign_state(c),
    'valid_months', (extract(year from c.valid_interval) * 12 + extract(month from c.valid_interval))::int,
    'valid_days', extract(day from c.valid_interval)::int)
  from public.coupon_campaigns c
  where c.code = upper(btrim(coalesce(p_code, '')))
$$;

revoke execute on function public.coupon_campaign_public(text) from public;
grant execute on function public.coupon_campaign_public(text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 5) 내 쿠폰 — 상태는 지금 기준 (만료 시각이 지난 issued → expired)
--   예약 화면 기본 선택: 쓸 수 있는(issued) 것 중 할인율 높은 순 → 같으면 만료가 빠른 순 (이 순서로 돌려준다)
-- ---------------------------------------------------------------------
create or replace function public.my_coupons()
returns table (
  id uuid, code text, name text, discount_rate integer, max_discount integer, status text,
  issued_at timestamptz, expires_at timestamptz, used_at timestamptz, used_booking_id uuid
)
language sql
stable
security definer
set search_path = ''
as $$
  select u.id, c.code, c.name, c.discount_rate, c.max_discount, public.coupon_state(u.status, u.expires_at),
         u.issued_at, u.expires_at, u.used_at, u.used_booking_id
  from public.user_coupons u
  join public.coupon_campaigns c on c.id = u.campaign_id
  where u.user_id = auth.uid()
  order by (public.coupon_state(u.status, u.expires_at) = 'issued') desc, c.discount_rate desc, u.expires_at, u.issued_at
$$;

revoke execute on function public.my_coupons() from public, anon;
grant execute on function public.my_coupons() to authenticated;

-- ---------------------------------------------------------------------
-- 6) 가격 미리 보기 — 루트 상세. 여행자 본인 기준.
--   p_coupon_id: 쓸 쿠폰 (null = 쿠폰 안 씀). 본인 것이 아니거나 쓸 수 없는 쿠폰이면 없는 것으로 본다.
--   쿠폰 할인액이 프로모션 할인액보다 클 때만 쿠폰을 적용한다 (coupon_id가 채워짐).
--   base_rate: 쿠폰 없이 적용될 할인율 (화면이 쿠폰을 바꿀 때 비교에 쓴다)
--   예) select * from public.booking_quote('<route id>', '<user_coupon id>');
-- ---------------------------------------------------------------------
drop function if exists public.booking_quote(uuid);
create or replace function public.booking_quote(p_route uuid, p_coupon_id uuid default null)
returns table (
  list_price integer, discount_rate integer, final_price integer, promotion_name text,
  coupon_id uuid, coupon_name text, base_rate integer
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_price integer;
  v_promo public.promotions;
  v_rate integer;
  v_camp public.coupon_campaigns;
  v_coupon uuid;
  v_off integer;
begin
  select r.list_price into v_price from public.routes r where r.id = p_route and r.status = 'published';
  if v_price is null then
    return;
  end if;
  select p.* into v_promo from public.promotions p
   where public.promotion_applies(p, auth.uid())
   order by p.discount_rate desc, p.created_at
   limit 1;
  v_rate := coalesce(v_promo.discount_rate, (select s.default_discount_rate from public.booking_settings s where s.id));

  if p_coupon_id is not null then
    select uc.campaign_id into v_coupon from public.user_coupons uc
     where uc.id = p_coupon_id and uc.user_id = auth.uid() and uc.status = 'issued' and uc.expires_at > now();
    if v_coupon is not null then
      select * into v_camp from public.coupon_campaigns c where c.id = v_coupon;
      v_off := public.coupon_discount(v_price, v_camp.discount_rate, v_camp.max_discount);
      if v_off > v_price - v_price * (100 - v_rate) / 100 then
        return query select v_price, v_camp.discount_rate, v_price - v_off, null::text, p_coupon_id, v_camp.name, v_rate;
        return;
      end if;
    end if;
  end if;
  return query select v_price, v_rate, v_price * (100 - v_rate) / 100, v_promo.name, null::uuid, null::text, v_rate;
end;
$$;

revoke execute on function public.booking_quote(uuid, uuid) from public, anon;
grant execute on function public.booking_quote(uuid, uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 7) 매칭 요청 — 26번 함수를 그대로 옮기고 쿠폰(p_coupon_id)만 더했다.
--   쿠폰: 본인 것·issued·만료 전이 아니면 coupon_unavailable. 이득일 때만 적용하고 used로 바꾼다 (행 잠금).
--   4칸짜리 옛 함수는 지운다 (남아 있으면 4칸 호출이 어느 함수인지 고르지 못한다)
-- ---------------------------------------------------------------------
drop function if exists public.request_booking(uuid, integer, text, uuid);
create or replace function public.request_booking(
  p_slot uuid,
  p_party_size integer,
  p_note text default null,
  p_recommendation uuid default null,
  p_coupon_id uuid default null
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
  v_coupon public.user_coupons;
  v_camp public.coupon_campaigns;
  v_use_coupon boolean := false;
  v_final integer;
  v_off integer;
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
  v_final := v_route.list_price * (100 - v_rate) / 100;

  -- (28) 쿠폰: 본인 것·issued·만료 전만. 잠가서 같은 쿠폰을 두 예약에 동시에 쓰지 못하게 한다.
  --      프로모션과 합산하지 않는다 — 쿠폰 할인액이 더 클 때만 쿠폰을 쓰고(프로모션은 적용·차감하지 않음), 아니면 쿠폰을 남겨 둔다.
  if p_coupon_id is not null then
    select * into v_coupon from public.user_coupons where id = p_coupon_id and user_id = me for update;
    if not found or v_coupon.status <> 'issued' or v_coupon.expires_at <= now() then
      raise exception using message = 'coupon_unavailable', errcode = 'P0001';
    end if;
    select * into v_camp from public.coupon_campaigns where id = v_coupon.campaign_id;
    v_off := public.coupon_discount(v_route.list_price, v_camp.discount_rate, v_camp.max_discount);
    if v_off > v_route.list_price - v_final then
      v_use_coupon := true;
      v_rate := v_camp.discount_rate;
      v_final := v_route.list_price - v_off;
      v_promo := null;
    end if;
  end if;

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
      list_price, discount_rate, final_price, promotion_id, promotion_name, recommendation_id, coupon_id, coupon_name
    )
    values (
      v_slot.id, v_route.id, me, v_slot.jigi_id, v_slot.starts_at, v_slot.ends_at, v_route.title, v_route.area, v_route.meeting_point_note,
      v_me.display_name, v_jigi_name,
      p_party_size, v_note, v_status, v_jigi.confirm_mode, v_respond_by, case when v_status = 'confirmed' then now() end,
      v_route.list_price, v_rate, v_final, v_promo.id, v_promo.name, v_rec,
      case when v_use_coupon then v_coupon.id end, case when v_use_coupon then v_camp.name end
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
  if v_use_coupon then
    update public.user_coupons set status = 'used', used_booking_id = v_id, used_at = now() where id = v_coupon.id;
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

  return jsonb_build_object('id', v_id, 'status', v_status, 'respond_by', v_respond_by,
                            'coupon_code', case when v_use_coupon then v_camp.code end);
end;
$$;

revoke execute on function public.request_booking(uuid, integer, text, uuid, uuid) from public, anon;
grant execute on function public.request_booking(uuid, integer, text, uuid, uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 8) 쿠폰 되돌리기 — 예약이 거절·만료·취소로 끝나면 (respond_booking·expire_pending_bookings·cancel_booking·
--    관리자 취소·회원 탈퇴가 모두 bookings.status를 바꾸므로 트리거 한 곳에서 처리한다)
--    그 예약에 쓴 쿠폰을 다시 issued로. 이미 만료 시각이 지났으면 expired로 남긴다.
-- ---------------------------------------------------------------------
create or replace function public.coupon_restore_on_booking_end()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.coupon_id is not null
     and old.status in ('pending', 'confirmed')
     and new.status in ('declined', 'expired', 'cancelled') then
    update public.user_coupons
       set status = case when expires_at > now() then 'issued' else 'expired' end,
           used_booking_id = null, used_at = null
     where id = new.coupon_id and used_booking_id = new.id;
  end if;
  return null;
end;
$$;

revoke execute on function public.coupon_restore_on_booking_end() from public, anon, authenticated;

drop trigger if exists bookings_coupon_restore on public.bookings;
create trigger bookings_coupon_restore after update of status on public.bookings
  for each row execute function public.coupon_restore_on_booking_end();

-- ---------------------------------------------------------------------
-- 9) 만료 표시 (매일 04:50 KST) — 화면은 coupon_state()로 바로 만료를 보여 주고, 표에는 이 작업이 남긴다
-- ---------------------------------------------------------------------
create or replace function public.expire_coupons()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  n integer;
begin
  update public.user_coupons set status = 'expired' where status = 'issued' and expires_at <= now();
  get diagnostics n = row_count;
  return n;
end;
$$;

revoke execute on function public.expire_coupons() from public, anon, authenticated;

select cron.unschedule(jobid) from cron.job where jobname = 'yeonon-expire-coupons';
select cron.schedule('yeonon-expire-coupons', '50 19 * * *', 'select public.expire_coupons()');

-- ---------------------------------------------------------------------
-- 10) 관리자: 켜기/끄기 · 한도 · 받기 기간 (audit_log 'coupon_campaign.save')
--   한도는 이미 받은 수보다 작게 할 수 없다.
-- ---------------------------------------------------------------------
create or replace function public.admin_save_coupon_campaign(
  p_id uuid, p_is_active boolean, p_total_limit integer, p_starts_at timestamptz, p_ends_at timestamptz
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  prev public.coupon_campaigns;
begin
  if not public.is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  select * into prev from public.coupon_campaigns where id = p_id for update;
  if not found then
    raise exception 'campaign not found' using errcode = 'P0002';
  end if;
  if p_total_limit is null or p_total_limit < prev.claimed_count then
    raise exception 'limit below claimed' using errcode = '22023';
  end if;
  update public.coupon_campaigns
     set is_active = coalesce(p_is_active, false), total_limit = p_total_limit, starts_at = p_starts_at, ends_at = p_ends_at
   where id = p_id;
  insert into public.audit_log (actor_id, action, target_table, target_id, detail)
  values (auth.uid(), 'coupon_campaign.save', 'coupon_campaigns', p_id::text,
          jsonb_build_object('code', prev.code, 'is_active', coalesce(p_is_active, false), 'was_active', prev.is_active,
                             'total_limit', p_total_limit, 'starts_at', p_starts_at, 'ends_at', p_ends_at));
end;
$$;

revoke execute on function public.admin_save_coupon_campaign(uuid, boolean, integer, timestamptz, timestamptz) from public, anon;
grant execute on function public.admin_save_coupon_campaign(uuid, boolean, integer, timestamptz, timestamptz) to authenticated;

-- ---------------------------------------------------------------------
-- 11) 기본 데이터: MEMBER100 (처음 실행할 때만, 꺼진 상태로). 오픈 때 관리자가 /admin/promotions에서 켠다.
-- ---------------------------------------------------------------------
insert into public.coupon_campaigns (code, name, discount_rate, max_discount, valid_interval, total_limit, is_active)
values ('MEMBER100', 'Member 100% coupon', 100, null, interval '2 months', 10, false)
on conflict (code) do nothing;
