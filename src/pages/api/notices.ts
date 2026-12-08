/**
 * 로그인 회원 상단 공지 (lib/notices.ts, components/account/MemberNotices.astro).
 * 여행자 화면 중 CDN에 캐시되는 공개 화면(피드·루트 상세)도 있어서 보여 줄지는 브라우저가 이 값으로 정한다.
 * 개인 정보는 담지 않는다 (두 값 모두 true/false). 캐시하지 않는다 (private, no-store).
 */
import type { APIRoute } from 'astro';
import { memberNotices, type MemberNoticeInfo } from '../../lib/notices';
import { isOnboarded } from '../../lib/profile';

export const prerender = false;

export const GET: APIRoute = async ({ locals }) => {
  const { user, profile } = locals;
  const member = user && profile && profile.status === 'active' && isOnboarded(profile) ? profile : null;
  const body: MemberNoticeInfo = memberNotices(member);
  return new Response(JSON.stringify(body), { headers: { 'Content-Type': 'application/json', 'Cache-Control': 'private, no-store' } });
};
