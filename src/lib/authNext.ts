import { safeNext } from './supabase';
import { areaOf, inArea } from './profile';

/** 로그인 후 돌아갈 페이지를 /auth/google → /auth/callback 사이에 잠깐 담아 두는 쿠키 */
export const NEXT_COOKIE = 'yeonon_next';

/**
 * 온보딩(가입 마치기) 후 갈 곳 (pages/onboarding.astro).
 * 원래 가려던 곳(next)이 새 여행자 회원이 열 수 있는 곳 — 여행자 화면·공개 루트·쿠폰 받기(/coupons)·지기 시작/신청 — 이면
 * 그곳으로 쿼리까지 그대로 (예: /coupons?claim=1 → 돌아가서 쿠폰 자동 받기). 아니면 첫 화면(지기 탭에서 왔으면 /partner).
 */
export function onboardingDestination(nextParam: string | null, fromJigi: boolean): string {
  const next = safeNext(nextParam, '');
  const path = next.split('?')[0];
  if (next && (path === '/' || path === '/coupons' || inArea(path, '/routes') || path === '/partner' || inArea(path, '/partner/apply') || areaOf(path)?.mode === 'traveler')) return next;
  return fromJigi ? '/partner' : '/';
}
