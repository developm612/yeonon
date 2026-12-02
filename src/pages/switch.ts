/**
 * 상단 Travelers | 지기 전환 (docs/member-roles.md '모드').
 * 화면 모드만 바꾼다 — 권한은 바꾸지 않는다. 로그인·계정·예약·채팅은 그대로 유지된다.
 *   승인된 지기: DB에 모드를 저장(set_active_mode — 지기 모드는 DB가 다시 확인)하고 그 모드의 첫 화면으로.
 *   그 밖의 회원·비회원: 지기 쪽은 지기 시작 화면·지기 신청 현황(/partner)을 보여 줄 뿐 모드는 traveler로 남는다.
 * 마지막 탭은 쿠키에도 기억한다 (비회원용).
 */
import type { APIRoute } from 'astro';
import { canUseJigiMode, isAdmin, isOnboarded } from '../lib/profile';
import { queueAnalyticsEvent } from '../lib/analytics';

export const prerender = false;

export const GET: APIRoute = async ({ url, cookies, redirect, locals }) => {
  const to = url.searchParams.get('to') === 'jigi' ? 'jigi' : 'travelers';
  cookies.set('yeonon_tab', to, { path: '/', maxAge: 60 * 60 * 24 * 365, sameSite: 'lax', secure: url.protocol === 'https:' });

  const { profile, supabase } = locals;
  const member = profile && supabase && profile.status === 'active' && isOnboarded(profile) && !isAdmin(profile) ? profile : null;
  const mode = to === 'jigi' ? 'jigi' : 'traveler';
  if (member && mode !== member.active_mode && (mode === 'traveler' || canUseJigiMode(member))) {
    const { error } = await supabase!.rpc('set_active_mode', { p_mode: mode });
    if (error) console.error('[YEONON] set_active_mode:', error.code, error.message);
    // GA4: 실제로 모드가 바뀌었을 때만 (가입·로그인과 별개 — sign_up으로 세지 않는다)
    else queueAnalyticsEvent(cookies, url, 'mode_switch', { from_mode: member.active_mode, to_mode: mode });
  }
  return redirect(to === 'jigi' ? '/partner' : '/', 302);
};
