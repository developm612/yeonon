/**
 * 쿠폰 (docs/coupons.md, 마이그레이션 28번). 받기·사용·되돌리기는 모두 DB 함수가 한다 — 이 파일은 읽기와 화면 문구만.
 * 브라우저·서버가 같이 쓴다 (서버 전용 코드 import 금지).
 */
import type { SupabaseClient } from '@supabase/supabase-js';

export type CampaignState = 'open' | 'sold_out' | 'ended' | 'upcoming' | 'off';
export type CouponStatus = 'issued' | 'used' | 'expired';
export type ClaimResult = 'claimed' | 'already_claimed' | 'sold_out' | 'ended' | 'not_eligible' | 'login_required';

/** coupon_campaign_public() — 로그인 없이 보는 캠페인 정보 (회원 정보 없음) */
export interface PublicCampaign {
  code: string;
  name: string;
  discount_rate: number;
  max_discount: number | null;
  total_limit: number;
  remaining: number;
  state: CampaignState;
  valid_months: number;
  valid_days: number;
}

/** my_coupons() — 내 쿠폰 (쓸 수 있는 것 먼저: 할인율 높은 순 → 만료 빠른 순) */
export interface MyCoupon {
  id: string;
  code: string;
  name: string;
  discount_rate: number;
  max_discount: number | null;
  status: CouponStatus;
  issued_at: string;
  expires_at: string;
  used_at: string | null;
  used_booking_id: string | null;
}

export const CLAIM_RESULTS: ClaimResult[] = ['claimed', 'already_claimed', 'sold_out', 'ended', 'not_eligible', 'login_required'];

export const COUPON_STATUS: Record<CouponStatus, string> = { issued: 'Ready to use', used: 'Used', expired: 'Expired' };

/** 캠페인 정보. 없거나(28번 전) 실패하면 null */
export async function loadCampaign(supabase: SupabaseClient, code: string): Promise<PublicCampaign | null> {
  const { data, error } = await supabase.rpc('coupon_campaign_public', { p_code: code });
  if (error) {
    if (!/coupon_campaign_public/.test(error.message)) console.error('[YEONON] coupon_campaign_public:', error.code, error.message);
    return null;
  }
  return (data as PublicCampaign | null) ?? null;
}

/** 내 쿠폰 전부. 함수가 없으면(28번 전) 빈 목록 */
export async function loadMyCoupons(supabase: SupabaseClient): Promise<MyCoupon[]> {
  const { data, error } = await supabase.rpc('my_coupons');
  if (error) {
    if (!/my_coupons/.test(error.message)) console.error('[YEONON] my_coupons:', error.code, error.message);
    return [];
  }
  return (data ?? []) as MyCoupon[];
}

/** 예약에 쓸 수 있는 쿠폰 (기본 선택 순서: 할인율 높은 순 → 만료 빠른 순) */
export const usableCoupons = (list: MyCoupon[]) =>
  list
    .filter((c) => c.status === 'issued' && new Date(c.expires_at).getTime() > Date.now())
    .sort((a, b) => b.discount_rate - a.discount_rate || a.expires_at.localeCompare(b.expires_at));

/**
 * 할인액 (DB coupon_discount·booking_quote와 같은 계산 — 화면 미리 보기용, 확정은 DB가 다시 계산한다).
 * 프로모션: 정가 - 정가 × (100 - 할인율) / 100 (원 단위 내림)
 */
export const rateOff = (price: number, rate: number) => price - Math.floor((price * (100 - rate)) / 100);
export const couponOff = (price: number, c: Pick<MyCoupon, 'discount_rate' | 'max_discount'>) =>
  Math.min(rateOff(price, c.discount_rate), c.max_discount ?? price);

/** 사용 기간 문구: "2 months" / "30 days" */
export function validFor(c: Pick<PublicCampaign, 'valid_months' | 'valid_days'>): string {
  if (c.valid_months > 0 && c.valid_days === 0) return `${c.valid_months} ${c.valid_months === 1 ? 'month' : 'months'}`;
  const days = c.valid_months * 30 + c.valid_days;
  return `${days} ${days === 1 ? 'day' : 'days'}`;
}

/** "100% off" (최대 할인액이 있으면 "up to ₩10,000") */
export const offLabel = (c: Pick<PublicCampaign, 'discount_rate' | 'max_discount'>) =>
  `${c.discount_rate}% off${c.max_discount !== null ? ` (up to ₩${c.max_discount.toLocaleString('en-US')})` : ''}`;

/** 한국 날짜 MM/DD */
export const mmdd = (iso: string) =>
  new Date(iso).toLocaleDateString('en-US', { timeZone: 'Asia/Seoul', month: '2-digit', day: '2-digit' });

/** 한국 날짜 "Feb 2, 2027" */
export const longDate = (iso: string) =>
  new Date(iso).toLocaleDateString('en-US', { timeZone: 'Asia/Seoul', year: 'numeric', month: 'short', day: 'numeric' });

export const won = (n: number) => `₩${n.toLocaleString('en-US')}`;

/** 홈 팝업용 상태 (/api/coupons/status) — 개인 정보 없음 */
export interface CouponStatusInfo {
  campaign: PublicCampaign | null;
  /** 이 계정이 이미 받았는가 (상태와 관계없이) */
  claimed: boolean;
  /** 팝업을 보이지 않을 사람: 관리자, 지기 모드 */
  hide: boolean;
}

/** 홈 팝업을 띄울까: 캠페인이 열려 있고(open) · 안 받았고 · 숨길 사람이 아니고 · 오늘 숨기기를 누르지 않았으면 */
export const shouldShowPromo = (s: CouponStatusInfo | null, hiddenToday: boolean) =>
  Boolean(s?.campaign && s.campaign.state === 'open' && !s.claimed && !s.hide && !hiddenToday);

/** 'Don't show again today' 저장 키와 오늘(한국 날짜, 자정에 바뀜) */
export const promoHideKey = (code: string) => `yeonon_promo_hide_${code}`;
export const kstToday = (now = new Date()) => now.toLocaleDateString('sv-SE', { timeZone: 'Asia/Seoul' });

/** 쿠폰 페이지로 돌아와 자동으로 받기 1회 (로그인·온보딩을 거쳐도 이 주소를 유지한다) */
export const CLAIM_RETURN = '/coupons?claim=1';
export const loginForClaim = () => `/login?next=${encodeURIComponent(CLAIM_RETURN)}`;
export const onboardingForClaim = () => `/onboarding?next=${encodeURIComponent(CLAIM_RETURN)}`;
