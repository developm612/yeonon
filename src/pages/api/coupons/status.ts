/**
 * 홈 팝업용 쿠폰 상태 (홈은 CDN에 캐시되는 공개 화면이라 보여 줄지는 브라우저가 이 값으로 정한다 — components/promo/PromoPopup.astro).
 *   campaign : 캠페인 공개 정보 (이름·할인율·한도·남은 수량·상태). 없으면 null
 *   claimed  : 이 계정이 이미 받았는가 (상태와 관계없이)
 *   hide     : 팝업을 보이지 않을 사람 — 관리자, 지기 모드
 * 개인 정보는 담지 않는다. 캐시하지 않는다 (private, no-store).
 */
import type { APIRoute } from 'astro';
import { PROMO } from '../../../config/promo';
import { loadCampaign, loadMyCoupons, type CouponStatusInfo } from '../../../lib/coupons';
import { effectiveMode, isAdmin, isOnboarded } from '../../../lib/profile';

export const prerender = false;

export const GET: APIRoute = async ({ locals }) => {
  const { supabase, user, profile } = locals;
  const member = user && profile && profile.status === 'active' && isOnboarded(profile) ? profile : null;
  const [campaign, mine] = await Promise.all([
    supabase ? loadCampaign(supabase, PROMO.couponCode) : Promise.resolve(null),
    supabase && member ? loadMyCoupons(supabase) : Promise.resolve([]),
  ]);
  const body: CouponStatusInfo = {
    campaign,
    claimed: mine.some((c) => c.code === PROMO.couponCode),
    hide: Boolean(member && (isAdmin(member) || effectiveMode(member) === 'jigi')),
  };
  return new Response(JSON.stringify(body), { headers: { 'Content-Type': 'application/json', 'Cache-Control': 'private, no-store' } });
};
