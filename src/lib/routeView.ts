/**
 * 루트 상세 데이터 (pages/routes/[id].astro, 그리고 캐시된 공개 화면에서 브라우저가 가져가는 /fragments/route-cta/[id]).
 * 루트·정류장·예약 설정 → 지기·열린 시간·후기, 그리고 보는 사람이 여행자이면 할인가(booking_quote)·대기 중 요청 수·추천 기록·쓸 수 있는 쿠폰.
 * 쿠폰(28번): 쓸 수 있는 쿠폰 중 기본 선택(할인율 높은 순 → 만료 빠른 순)을 넣어 가격을 받는다. 쿠폰이 이득이 아니면 DB가 프로모션 가격을 준다.
 * 읽기 권한은 DB RLS가 정한다 (공개 전 루트는 주인 지기·관리자에게만).
 */
import type { SupabaseClient } from '@supabase/supabase-js';
import { loadBookingSettings, type BookingSettings } from './bookings';
import { dbError } from './forms';
import { isOnboarded, isTraveler, type Profile } from './profile';
import { loadPublicBadges, type PublicBadge } from './badges';
import { loadMyCoupons, usableCoupons, type MyCoupon } from './coupons';
import { loadPublicReviews, type PublicReview } from './reviews';
import { loadRoute, UUID, type PublicJigi, type RouteRow, type SlotRow, type StopRow } from './routes';

export interface Quote {
  list_price: number;
  discount_rate: number;
  final_price: number;
  promotion_name: string | null;
  /** (28번) 적용된 쿠폰 — 쿠폰이 이득일 때만 */
  coupon_id?: string | null;
  coupon_name?: string | null;
  /** (28번) 쿠폰 없이 적용될 할인율 (쿠폰을 바꿀 때 비교) */
  base_rate?: number;
}

/** 가격 줄에 보일 할인 이름 (쿠폰이 적용됐으면 쿠폰 이름) */
export const quoteLabel = (q: Quote) => q.coupon_name ?? q.promotion_name;

export interface RouteView {
  route: RouteRow;
  stops: StopRow[];
  settings: BookingSettings;
  isPreview: boolean;
  /** 요청할 수 있는 사람: 가입을 마친 활동 여행자 */
  canRequest: boolean;
  /** 보는 사람이 이 루트의 지기 (자기 루트는 요청할 수 없다) */
  ownRoute: boolean;
  host: PublicJigi | null;
  /** 지기의 공개 뱃지 (노출 순서대로) */
  hostBadges: PublicBadge[];
  slots: SlotRow[];
  reviews: PublicReview[];
  quote: Quote | null;
  /** 예약에 쓸 수 있는 내 쿠폰 (기본 선택이 맨 앞) */
  coupons: MyCoupon[];
  pendingCount: number;
  /** 추천 결과에서 왔을 때(?rec=) 그 추천의 조건 */
  recInput: Record<string, unknown> | null;
}

export async function loadRouteView(
  supabase: SupabaseClient,
  id: string,
  { profile = null, rec = '', reviews: withReviews = true }: { profile?: Profile | null; rec?: string; reviews?: boolean } = {},
): Promise<RouteView | null> {
  // 루트와 예약 설정은 서로 기다릴 필요가 없어 한 번에 불러온다 (DB 왕복을 줄여 첫 화면을 빨리)
  const [loaded, settings] = await Promise.all([loadRoute(supabase, id), loadBookingSettings(supabase)]);
  if (!loaded) return null;
  const { route } = loaded;
  const isPreview = route.status !== 'published';
  // 여행자 권한(모든 일반 회원)이면 요청할 수 있다. 단 자기 루트는 안 된다 (DB request_booking도 own_route로 막는다)
  const ownRoute = Boolean(profile && route.jigi_id === profile.id);
  const canRequest = isTraveler(profile) && !ownRoute;
  // 시작 N분(설정값) 전까지만 요청할 수 있으므로 그보다 이른 시간은 보여 주지 않는다
  const earliest = new Date(Date.now() + settings.min_lead_minutes * 60_000).toISOString();
  const quotable = canRequest && !isPreview;
  const coupons = quotable ? usableCoupons(await loadMyCoupons(supabase)) : [];
  const [{ data: j }, { data: s }, recRow, q, pend, rv, badges] = await Promise.all([
    supabase.from('public_jigis').select('*').eq('user_id', route.jigi_id).maybeSingle(),
    supabase.from('slots').select('id, route_id, starts_at, ends_at, status').eq('route_id', route.id).eq('status', 'open')
      .gt('starts_at', earliest).order('starts_at').limit(200),
    canRequest && UUID.test(rec)
      ? supabase.from('recommendation_requests').select('id, input').eq('id', rec).maybeSingle()
      : Promise.resolve({ data: null }),
    quotable
      ? supabase.rpc('booking_quote', coupons.length ? { p_route: route.id, p_coupon_id: coupons[0].id } : { p_route: route.id })
      : Promise.resolve({ data: null, error: null }),
    canRequest ? supabase.from('bookings').select('id', { count: 'exact', head: true }).eq('traveler_id', profile!.id).eq('status', 'pending') : Promise.resolve({ count: 0 }),
    withReviews ? loadPublicReviews(supabase, route.jigi_id) : Promise.resolve([] as PublicReview[]),
    withReviews ? loadPublicBadges(supabase, [route.jigi_id]) : Promise.resolve(new Map<string, PublicBadge[]>()),
  ]);
  dbError(q.error, 'booking quote');
  return {
    ...loaded,
    settings,
    isPreview,
    canRequest,
    ownRoute,
    host: (j as PublicJigi | null) ?? null,
    hostBadges: badges.get(route.jigi_id) ?? [],
    slots: (s ?? []) as SlotRow[],
    reviews: rv,
    quote: ((q.data as Quote[] | null) ?? [])[0] ?? null,
    coupons,
    pendingCount: pend.count ?? 0,
    recInput: (recRow.data?.input as Record<string, unknown> | undefined) ?? null,
  };
}

/** 보는 사람에 따른 요청 영역 (components/routes/RequestCta.astro) */
export function ctaViewer(user: unknown, profile: Profile | null, canRequest: boolean, ownRoute = false): 'traveler' | 'anon' | 'signup' | 'own' | 'other' {
  if (canRequest) return 'traveler';
  if (ownRoute) return 'own';
  if (!user) return 'anon';
  if (profile && !isOnboarded(profile)) return 'signup';
  return 'other';
}
