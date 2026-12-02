import type { APIRoute } from 'astro';
import { JIGI_CANCEL_REASONS, TRAVELER_CANCEL_REASONS, reasonValue } from '../../../data/bookingOptions';
import { bookingFail, bookingOk, guardMember, readBookingRequest, str } from '../../../lib/bookingApi';
import { bookingErrorCode } from '../../../lib/bookings';
import { mailBookingNotifications } from '../../../lib/mail';
import { isAdmin } from '../../../lib/profile';
import { redactContacts } from '../../../lib/recommend/input';
import { UUID } from '../../../lib/routes';

export const prerender = false;

/**
 * 취소. 본문: { booking_id, reason(사유 코드), detail?(기타일 때) }
 *   그 예약의 여행자(영문 문구)·지기(한글 문구)는 자기 예약만, 관리자는 강제 취소(사유 직접 입력, audit_log 기록) — cancel_booking()이 확인한다.
 *   한 계정이 여행자이면서 지기일 수 있으므로, 어느 쪽으로 취소하는지는 계정이 아니라 그 예약에서 정한다 (docs/member-roles.md).
 */
export const POST: APIRoute = async (ctx) => {
  const started = new Date();
  const { profile, supabase } = ctx.locals;
  const req = await readBookingRequest(ctx.request, '');
  const id = str(req?.body.booking_id);

  // 이 예약에서 나는 누구인가 (RLS: 당사자·관리자만 읽힌다)
  let side: 'traveler' | 'jigi' | 'admin' | null = null;
  if (supabase && profile && UUID.test(id)) {
    const { data: b } = await supabase.from('bookings').select('traveler_id, jigi_id').eq('id', id).maybeSingle();
    side = b?.traveler_id === profile.id ? 'traveler' : b?.jigi_id === profile.id ? 'jigi' : b && isAdmin(profile) ? 'admin' : null;
  }
  const lang = side === 'traveler' || (!side && !isAdmin(profile)) ? 'en' : 'ko';
  const home = side === 'traveler' ? '/bookings' : side === 'jigi' ? '/partner/bookings' : isAdmin(profile) ? '/admin/bookings' : '/bookings';
  if (req && !req.next) req.next = home;
  const denied = guardMember(ctx, req, lang);
  if (denied) return denied;
  if (!req) return bookingFail(req, 'invalid_input', lang);
  if (!side) return bookingFail(req, 'booking_not_found', lang);

  const code = str(req.body.reason);
  const detail = redactContacts(str(req.body.detail));
  let reason: string;
  if (side === 'admin') {
    reason = detail.slice(0, 200);
    if (!reason) return bookingFail(req, 'reason_required', lang);
  } else {
    const list = side === 'traveler' ? TRAVELER_CANCEL_REASONS : JIGI_CANCEL_REASONS;
    if (!list.some((r) => r.id === code)) return bookingFail(req, 'reason_required', lang);
    reason = reasonValue(code, detail);
  }

  const { data, error } = await supabase!.rpc('cancel_booking', { p_id: id, p_reason: reason });
  if (error) return bookingFail(req, bookingErrorCode(error, 'cancel_booking'), lang);

  await mailBookingNotifications(id, started, ctx.url.origin);
  const back = side === 'traveler' ? `/bookings/${id}` : side === 'jigi' ? `/partner/bookings/${id}` : req.next;
  return bookingOk(req, data as Record<string, unknown>, back, 'cancelled');
};
