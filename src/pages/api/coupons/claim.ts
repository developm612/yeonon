import type { APIRoute } from 'astro';
import { PROMO } from '../../../config/promo';
import { queueAnalyticsEvent } from '../../../lib/analytics';
import { CLAIM_RESULTS, type ClaimResult } from '../../../lib/coupons';

export const prerender = false;

/**
 * 쿠폰 받기 (docs/coupons.md). 캠페인은 config/promo.ts의 couponCode 하나뿐이다 — 본문의 값은 쓰지 않는다.
 * 선착순 한도·1인 1장·여행자 권한은 DB 함수 claim_coupon이 행 잠금으로 확인한다 (여기서는 로그인만 먼저 본다).
 *   JSON(화면 스크립트) → { result, expires_at?, remaining? }. GA coupon_claim은 화면이 보낸다.
 *   폼 전송(스크립트가 없을 때) → /coupons?result=… 로 돌려보내고, GA는 다음 화면에서 보낸다.
 * 다른 사이트에서 보낸 POST는 middleware의 Origin 검사가 막는다.
 */
export const POST: APIRoute = async (ctx) => {
  const isForm = !(ctx.request.headers.get('Content-Type') ?? '').includes('application/json');
  const { supabase, user } = ctx.locals;

  let result: ClaimResult = 'login_required';
  let extra: Record<string, unknown> = {};
  if (supabase && user) {
    const { data, error } = await supabase.rpc('claim_coupon', { p_code: PROMO.couponCode });
    if (error) {
      console.error('[YEONON] claim_coupon:', error.code, error.message);
      if (isForm) return ctx.redirect('/coupons?result=error', 303);
      return json({ result: 'error' }, 500);
    }
    const r = data as { result: string; expires_at?: string; remaining?: number; status?: string };
    result = CLAIM_RESULTS.includes(r.result as ClaimResult) ? (r.result as ClaimResult) : 'ended';
    extra = { expires_at: r.expires_at ?? null, remaining: r.remaining ?? null, status: r.status ?? null };
  }

  if (isForm) {
    queueAnalyticsEvent(ctx.cookies, ctx.url, 'coupon_claim', { coupon_code: PROMO.couponCode, result });
    return ctx.redirect(`/coupons?result=${result}`, 303);
  }
  return json({ result, ...extra });
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json', 'Cache-Control': 'private, no-store' } });
