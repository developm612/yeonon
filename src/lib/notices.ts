/**
 * 로그인 회원에게 보이는 상단 공지 배너 (components/account/MemberNotices.astro, /api/notices).
 *   legal : 약관·개인정보처리방침 개정 공지 — 새 시행일 전까지, 아직 새 버전에 동의하지 않은 회원에게
 *   early : 얼리 멤버 할인 종료 공지 — 할인이 끝나기 전까지, 지금 얼리 멤버 할인을 받는 회원에게
 * 관리자에게는 보이지 않는다. 비회원에게는 보이지 않는다 (홈 쿠폰 팝업과 겹치지 않게).
 * 브라우저·서버가 같이 쓴다 (서버 전용 코드 import 금지).
 */
import { EARLY_MEMBER, LEGAL, legalEffectiveAt, legalUpdatePending } from '../config/legal';

export interface MemberNoticeInfo {
  legal: boolean;
  early: boolean;
}

type NoticeMember = {
  roles: string[];
  terms_version: string | null;
  privacy_version: string | null;
  early_member: boolean;
  early_member_until: string | null;
};

/** 공지가 모두 끝나는 시각 — 이 뒤로는 브라우저가 묻지도 않는다 */
export const NOTICES_END = new Date(
  Math.max(legalEffectiveAt(LEGAL.termsVersion).getTime(), legalEffectiveAt(LEGAL.privacyVersion).getTime(), new Date(EARLY_MEMBER.endsAt).getTime()),
);

/** 닫기를 누르면 이 키로 기억한다 (공지마다 날짜가 들어 있어 다음 개정 공지는 다시 보인다) */
export const NOTICE_KEYS = {
  legal: `yeonon_notice_legal_${LEGAL.termsVersion}`,
  early: `yeonon_notice_early_${EARLY_MEMBER.endsAt.slice(0, 10)}`,
} as const;

export function memberNotices(m: NoticeMember | null, now = new Date()): MemberNoticeInfo {
  if (!m || m.roles.includes('admin')) return { legal: false, early: false };
  const agreedNew = m.terms_version === LEGAL.termsVersion && m.privacy_version === LEGAL.privacyVersion;
  const ends = new Date(EARLY_MEMBER.endsAt);
  const until = m.early_member_until ? new Date(m.early_member_until) : null;
  return {
    legal: legalUpdatePending(now) && !agreedNew,
    early: m.early_member && now < ends && (!until || now < until),
  };
}
