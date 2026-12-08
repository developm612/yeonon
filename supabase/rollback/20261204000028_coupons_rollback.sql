-- =====================================================================
-- 28번(쿠폰) 되돌리기 — docs/coupons.md '롤백'
-- ⚠️ 운영에서는 먼저 예전 코드(쿠폰 이전 커밋)를 다시 배포할 준비를 하고, 그 직전에 실행한다. 여러 번 실행해도 된다.
--
-- 쿠폰 함수·트리거·작업을 지우고, 예약 함수(booking_quote·request_booking)를 28번 이전 모습으로 되돌린다.
-- 표(coupon_campaigns·user_coupons)와 예약의 coupon_id·coupon_name 칸은 지우지 않는다 — 받은 쿠폰·예약 기록을 보존하고,
-- 28번을 다시 실행하면 그대로 이어서 쓴다. 예전 코드는 이 표·칸을 읽지 않는다.
-- 되돌린 뒤에는 쿠폰을 쓴 예약이 거절·취소돼도 쿠폰이 자동으로 돌아오지 않는다 (아래 (C)로 확인).
-- =====================================================================

-- (A) 쿠폰 함수·트리거·작업 제거
drop trigger if exists bookings_coupon_restore on public.bookings;
drop function if exists public.coupon_restore_on_booking_end();
drop function if exists public.claim_coupon(text);
drop function if exists public.coupon_campaign_public(text);
drop function if exists public.my_coupons();
drop function if exists public.admin_save_coupon_campaign(uuid, boolean, integer, timestamptz, timestamptz);
drop function if exists public.expire_coupons();
select cron.unschedule(jobid) from cron.job where jobname = 'yeonon-expire-coupons';
-- 캠페인은 꺼 둔다 (다시 28번을 실행해도 켜지지 않는다 — 관리자가 켠다)
update public.coupon_campaigns set is_active = false where is_active;

-- (B) 예약 함수를 28번 이전으로 (5칸·2칸짜리를 지워야 예전 화면의 호출이 어느 함수인지 고를 수 있다)
drop function if exists public.request_booking(uuid, integer, text, uuid, uuid);
drop function if exists public.booking_quote(uuid, uuid);

create or replace function public.booking_quote(p_route uuid)
returns table (list_price integer, discount_rate integer, final_price integer, promotion_name text)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_price integer;
  v_promo public.promotions;
  v_rate integer;
begin
  select r.list_price into v_price from public.routes r where r.id = p_route and r.status = 'published';
  if v_price is null then
    return;
  end if;
  select p.* into v_promo from public.promotions p
   where public.promotion_applies(p, auth.uid())
   order by p.discount_rate desc, p.created_at
   limit 1;
  v_rate := coalesce(v_promo.discount_rate, (select default_discount_rate from public.booking_settings where id));
  return query select v_price, v_rate, v_price * (100 - v_rate) / 100, v_promo.name;
end;
$$;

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

revoke execute on function public.booking_quote(uuid) from public, anon;
revoke execute on function public.request_booking(uuid, integer, text, uuid) from public, anon;
grant execute on function public.booking_quote(uuid) to authenticated;
grant execute on function public.request_booking(uuid, integer, text, uuid) to authenticated;

-- 도우미는 남겨도 해가 없지만 정리한다
drop function if exists public.coupon_campaign_state(public.coupon_campaigns);
drop function if exists public.coupon_state(text, timestamptz);
drop function if exists public.coupon_discount(integer, integer, integer);

-- (C) 확인: 쿠폰을 쓴 진행 중 예약 (되돌린 뒤 거절·취소되면 관리자가 쿠폰 상태를 직접 확인)
select b.id as booking_id, b.status, b.coupon_name, u.status as coupon_status
from public.bookings b join public.user_coupons u on u.id = b.coupon_id
where b.status in ('pending', 'confirmed');
