import type { APIRoute } from 'astro';
import { bookingFail, bookingOk, guardMember, readBookingRequest, str } from '../../../lib/bookingApi';
import { BOOKING_NOTE_MAX, bookingErrorCode, loadBookingSettings } from '../../../lib/bookings';
import { mailBookingNotifications } from '../../../lib/mail';
import { redactContacts } from '../../../lib/recommend/input';
import { UUID } from '../../../lib/routes';
import { queueAnalyticsEvent } from '../../../lib/analytics';
import { isTraveler } from '../../../lib/profile';

export const prerender = false;

/**
 * 매칭 요청 (여행자 권한 — 모든 일반 회원). 입력 검증 → request_booking() 한 번 (슬롯 잠금·예약·할인·알림이 한 트랜잭션).
 * 자기 루트 요청(own_route)·권한은 DB 함수가 다시 막는다. 지금 화면 모드와 관계없이 이 예약에서 요청한 사람이 여행자로 기록된다.
 * 본문: { slot_id, party_size, note?, route_id?, recommendation_id?, coupon_id? }
 *   coupon_id: 쓸 쿠폰 (빈 값 = 쿠폰 안 씀). 본인 것·사용 가능·이득인지는 DB가 확인하고, 이득일 때만 쓴다 (docs/coupons.md).
 *   route_id는 '방금 마감됐어요'일 때 같은 루트의 다른 시간(alternatives)을 돌려주는 데만 쓴다.
 * 메모의 연락처(이메일·전화·링크·SNS 아이디)는 지우고 저장한다 — 연락은 매칭 후 YEONON 안에서.
 */
export const POST: APIRoute = async (ctx) => {
  const started = new Date();
  const req = await readBookingRequest(ctx.request, '/bookings');
  const denied = guardMember(ctx, req, 'en');
  if (denied) return denied;
  if (!req) return bookingFail(req, 'invalid_input', 'en');
  const supabase = ctx.locals.supabase!;
  if (!isTraveler(ctx.locals.profile)) return bookingFail(req, 'travelers_only', 'en');

  const slotId = str(req.body.slot_id);
  const routeId = str(req.body.route_id);
  const recId = str(req.body.recommendation_id);
  const couponId = str(req.body.coupon_id);
  const party = Number(str(req.body.party_size));
  const rawNote = str(req.body.note);
  if (!UUID.test(slotId)) return bookingFail(req, 'slot_not_found', 'en');
  if (!Number.isInteger(party) || party < 1 || party > 6) return bookingFail(req, 'invalid_party_size', 'en');
  if (rawNote.length > BOOKING_NOTE_MAX * 2) return bookingFail(req, 'invalid_input', 'en');
  const note = redactContacts(rawNote).slice(0, BOOKING_NOTE_MAX);

  const { data, error } = await supabase.rpc('request_booking', {
    p_slot: slotId,
    p_party_size: party,
    p_note: note || null,
    p_recommendation: UUID.test(recId) ? recId : null,
    // 쿠폰을 고른 경우에만 넘긴다 (28번 이전 DB에서도 요청이 그대로 되도록)
    ...(UUID.test(couponId) ? { p_coupon_id: couponId } : {}),
  });

  if (error) {
    const code = bookingErrorCode(error, 'request_booking');
    if (code === 'slot_taken' || code === 'slot_not_found' || code === 'too_soon') {
      // 같은 루트의 다른 열린 시간 (요청 가능한 것만, 최대 4개)
      let alternatives: { id: string; starts_at: string }[] = [];
      if (UUID.test(routeId)) {
        const settings = await loadBookingSettings(supabase);
        const { data: alt } = await supabase
          .from('slots')
          .select('id, starts_at')
          .eq('route_id', routeId)
          .eq('status', 'open')
          .gt('starts_at', new Date(Date.now() + settings.min_lead_minutes * 60_000).toISOString())
          .neq('id', slotId)
          .order('starts_at')
          .limit(4);
        alternatives = alt ?? [];
      }
      return bookingFail(req, code, 'en', { alternatives });
    }
    const max = code === 'too_many_pending' ? (await loadBookingSettings(supabase)).max_pending_per_traveler : undefined;
    return bookingFail(req, code, 'en', {}, { max });
  }

  const result = data as { id: string; status: string; respond_by: string | null; coupon_code?: string | null };
  await mailBookingNotifications(result.id, started, ctx.url.origin);
  // GA4: 요청이 DB에 저장됐을 때만 match_request (버튼 클릭·실패는 세지 않는다. 다음 화면에서 보낸다)
  queueAnalyticsEvent(ctx.cookies, ctx.url, 'match_request', { party_size: party, from_recommendation: UUID.test(recId) });
  // GA4: 쿠폰이 실제로 쓰였을 때만 (이득이 아니어서 남겨 둔 경우는 세지 않는다)
  if (result.coupon_code) queueAnalyticsEvent(ctx.cookies, ctx.url, 'coupon_redeem', { coupon_code: result.coupon_code });
  return bookingOk(req, result, `/bookings/${result.id}`, 'requested');
};
