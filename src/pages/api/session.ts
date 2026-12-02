/**
 * 지금 보는 사람의 로그인 상태 (캐시하는 공개 화면용 — lib/publicCache.ts, scripts/session.ts).
 * 루트 피드·루트 상세의 HTML은 CDN이 누구에게나 같은 것을 주므로, 사람마다 다른 부분은 브라우저가 이 값을 보고 채운다.
 * middleware가 세션을 읽고(만료가 가까우면 갱신 쿠키도 여기서 쓴다) 캐시하지 않는다(private, no-store).
 *   ?tab=travelers|jigi : 그 화면을 봤다고 기억 (비회원: yeonon_tab 쿠키, 회원: 모드가 바뀌었으면 DB의 active_mode)
 *   ?home=1             : 주소에 아무 값 없이 첫 화면(/)을 연 경우 — 지기 화면으로 돌려보낼지 (middleware와 같은 규칙)
 */
import type { APIRoute } from 'astro';
import { canUseJigiMode, effectiveMode, isAdmin, isOnboarded, isTraveler, type Mode } from '../../lib/profile';

export const prerender = false;

const TAB_COOKIE = 'yeonon_tab';

export interface SessionInfo {
  /** 가입을 마친 활동 회원 (헤더 알림·채팅·내 정보) */
  member: { id: string; admin: boolean; traveler: boolean; mode: Mode; initial: string } | null;
  /** 로그인했지만 가입(온보딩) 전 → 헤더에 Sign up */
  signup: boolean;
  /** 이 주소로 바로 이동 (지기 모드 기억) */
  bounce: string | null;
}

export const GET: APIRoute = async ({ url, cookies, locals }) => {
  const { user, profile, supabase } = locals;
  const active = Boolean(user && profile && profile.status === 'active');
  const member = active && isOnboarded(profile!) ? profile! : null;
  const tab = cookies.get(TAB_COOKIE)?.value;

  // middleware.ts의 첫 화면 규칙과 같다: 회원은 저장된 모드, 비회원은 마지막 탭
  const home = url.searchParams.get('home') === '1';
  const bounce = home && (member ? !isAdmin(member) && effectiveMode(member) === 'jigi' : tab === 'jigi') ? '/partner' : null;

  const seen = url.searchParams.get('tab');
  if (!bounce && (seen === 'travelers' || seen === 'jigi')) {
    if (seen !== tab) cookies.set(TAB_COOKIE, seen, { path: '/', maxAge: 60 * 60 * 24 * 365, sameSite: 'lax', secure: url.protocol === 'https:' });
    const mode: Mode = seen === 'jigi' ? 'jigi' : 'traveler';
    if (member && supabase && !isAdmin(member) && mode !== member.active_mode && (mode === 'traveler' || canUseJigiMode(member))) {
      const { error } = await supabase.rpc('set_active_mode', { p_mode: mode });
      if (error) console.error('[YEONON] set_active_mode:', error.code, error.message);
    }
  }

  const body: SessionInfo = {
    member: member
      ? {
          id: member.id,
          admin: isAdmin(member),
          traveler: isTraveler(member),
          mode: effectiveMode(member),
          initial: member.display_name?.slice(0, 1) ?? '',
        }
      : null,
    signup: active && !member,
    bounce,
  };
  return new Response(JSON.stringify(body), { headers: { 'Content-Type': 'application/json', 'Cache-Control': 'private, no-store' } });
};
