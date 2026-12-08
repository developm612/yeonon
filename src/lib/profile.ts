/**
 * 회원 프로필(profiles 테이블)·권한·화면 모드 규칙 (docs/member-roles.md).
 * 테이블 정의: supabase/migrations/20261110000001_profiles.sql, 역할 재설계: 20261202000026_member_roles.sql
 *
 * 세 가지를 따로 본다:
 *   roles        실제 권한 — traveler(가입하면 모두) · jigi(승인된 지기, 활동 정지 중에도 남는다) · admin(SQL로만)
 *   jigi_status  지기 신청·자격 상태 — not_applied · pending · approved · rejected · suspended · withdrawn
 *   active_mode  마지막으로 쓴 화면(traveler / jigi). 권한이 아니다 — 화면을 고르는 데만 쓰고, 실제 확인은 DB 함수·RLS가 한다.
 */
export type Role = 'traveler' | 'jigi' | 'admin';
export type JigiStatus = 'not_applied' | 'pending' | 'approved' | 'rejected' | 'suspended' | 'withdrawn';
export type Mode = 'traveler' | 'jigi';

export interface Profile {
  id: string;
  roles: Role[];
  jigi_status: JigiStatus;
  active_mode: Mode;
  display_name: string;
  email: string | null;
  avatar_url: string | null;
  nationality: string | null;
  languages: string[];
  interests: string[];
  marketing_opt_in: boolean;
  terms_agreed_at: string | null;
  /** 동의한 약관·개인정보처리방침 시행일 (src/config/legal.ts와 다르면 다시 동의) */
  terms_version: string | null;
  privacy_version: string | null;
  /** 얼리 멤버와 할인 종료 시각 (29번: 2026-12-15 전 가입자만, 2027-01-01 0시까지) */
  early_member: boolean;
  early_member_until: string | null;
  status: 'active' | 'suspended' | 'deleted';
  created_at: string;
}

export const PROFILE_COLUMNS =
  'id, roles, jigi_status, active_mode, display_name, email, avatar_url, nationality, languages, interests, marketing_opt_in, terms_agreed_at, terms_version, privacy_version, early_member, early_member_until, status, created_at';

type Who = Pick<Profile, 'roles' | 'status' | 'jigi_status' | 'terms_agreed_at'>;

export const hasRole = (p: Pick<Profile, 'roles'> | null | undefined, role: Role) => Boolean(p?.roles?.includes(role));
/** 활성 관리자 */
export const isAdmin = (p: Who | null | undefined) => Boolean(p && p.status === 'active' && hasRole(p, 'admin'));

/** 관리자는 온보딩 없이 들어올 수 있다 (권한을 SQL로 부여하므로) */
export const isOnboarded = (p: Who) => hasRole(p, 'admin') || p.terms_agreed_at !== null;

/** 여행자 기능(요청·채팅·추천)을 쓸 수 있는가 — DB의 is_traveler()와 같은 조건 */
export const isTraveler = (p: Who | null | undefined) =>
  Boolean(p && p.status === 'active' && p.terms_agreed_at !== null && hasRole(p, 'traveler'));

/** 지기 권한이 있는가 (승인 또는 활동 정지) — 지기 화면의 예약·채팅 기록을 볼 수 있다 */
export const hasJigiRole = (p: Who | null | undefined) => Boolean(p && p.status === 'active' && hasRole(p, 'jigi'));

/** 지기 모드로 활동할 수 있는가 (승인 + 활성) — DB의 is_approved_jigi()가 지기 프로필까지 다시 확인한다 */
export const canUseJigiMode = (p: Who | null | undefined) => hasJigiRole(p) && p!.jigi_status === 'approved';

/** 지금 쓸 화면 모드: 저장된 모드가 jigi여도 권한이 없어졌으면 traveler (DB 트리거도 같은 규칙으로 되돌린다) */
export const effectiveMode = (p: (Who & Pick<Profile, 'active_mode'>) | null | undefined): Mode =>
  p && p.active_mode === 'jigi' && canUseJigiMode(p) ? 'jigi' : 'traveler';

/** 로그인한 사람이 기본으로 갈 곳 */
export function homeFor(p: Profile | null): string {
  if (!p) return '/onboarding';
  if (p.status !== 'active') return '/suspended';
  if (!isOnboarded(p)) return '/onboarding';
  if (isAdmin(p)) return '/admin';
  return effectiveMode(p) === 'jigi' ? '/partner' : '/';
}

export const inArea = (path: string, base: string) => path === base || path.startsWith(base + '/');

/**
 * 로그인이 필요한 영역과 들어갈 수 있는 사람 (관리자는 확인용으로 모든 영역에 들어갈 수 있다).
 * 루트 피드(/)·루트 상세(/routes/*)·지기 시작 화면(/partner, 비로그인)은 로그인 없이 열린다.
 *   여행자 영역        : traveler 권한 (모든 일반 회원)
 *   /partner, /partner/apply : 로그인한 회원 누구나 (지기 신청·신청 현황)
 *   그 밖의 /partner/* : jigi 권한 (승인·활동 정지). 실제 활동(루트·시간·응답)은 DB가 '승인'만 허용한다.
 *   /admin             : admin 권한
 * mode: 이 영역을 열면 그 화면 모드를 쓰는 것으로 본다 (마지막 모드 기억).
 */
export const AREAS: { base: string; mode: Mode | null; allow: (p: Profile) => boolean; denied: string }[] = [
  { base: '/for-you', mode: 'traveler', allow: (p) => isTraveler(p) || isAdmin(p), denied: '/' },
  { base: '/bookings', mode: 'traveler', allow: (p) => isTraveler(p) || isAdmin(p), denied: '/' },
  { base: '/chats', mode: 'traveler', allow: (p) => isTraveler(p) || isAdmin(p), denied: '/' },
  { base: '/me', mode: 'traveler', allow: (p) => isTraveler(p) || isAdmin(p), denied: '/' },
  { base: '/partner/apply', mode: null, allow: (p) => isTraveler(p) || isAdmin(p), denied: '/partner' },
  { base: '/partner', mode: 'jigi', allow: (p) => hasJigiRole(p) || isAdmin(p), denied: '/partner' },
  { base: '/admin', mode: null, allow: isAdmin, denied: '/' },
];

/** 이 경로를 맡는 영역 (가장 긴 base가 먼저 — /partner/apply가 /partner보다 먼저) */
export const areaOf = (path: string) =>
  AREAS.filter((a) => inArea(path, a.base)).sort((a, b) => b.base.length - a.base.length)[0];
