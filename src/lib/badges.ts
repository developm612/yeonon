/**
 * 지기 뱃지 (docs/jigi-badges.md, 마이그레이션 27번).
 * 뱃지는 권한과 별개인 '표시 정보'다 — 추천 점수·접근 권한에 쓰지 않는다.
 * 공개 화면은 뷰 public_jigi_badges만 읽는다 (활성·유효한 뱃지 + 승인·활성 지기, 점수·증빙·사유 없음).
 * 브라우저·서버가 같이 쓴다 (서버 전용 코드 import 금지) — 추천 결과 카드는 브라우저에서 그린다.
 */
import type { SupabaseClient } from '@supabase/supabase-js';
import { ICON_PATHS, isIconName } from '../data/iconPaths';

export type Lang = 'en' | 'ko';
export type I18n = { ko?: string; en?: string };
export type BadgeCategory = 'identity' | 'trust' | 'expertise' | 'experience' | 'quality';
export type BadgeType = 'binary' | 'scored' | 'tiered' | 'limited';
export type AwardStatus = 'pending' | 'active' | 'suspended' | 'expired' | 'revoked' | 'rejected';

export interface PublicBadge {
  user_id: string;
  code: string;
  category: BadgeCategory;
  badge_type: BadgeType;
  name: I18n;
  description: I18n;
  criteria_summary: I18n;
  public_detail_label: I18n | null;
  icon: string | null;
  icon_path: string | null;
  display_order: number;
  tier: string | null;
  tier_name: I18n | null;
  tier_rank: number | null;
  cohort: string | null;
  public_detail: string | null;
  issued_at: string;
  expires_at: string | null;
  review_due_at: string | null;
}

/** 계정 화면용 — my_jigi_badges() (내 것만, 상태 포함) */
export type MyBadge = Omit<PublicBadge, 'user_id' | 'tier_rank'> & { status: AwardStatus; publicly_visible: boolean };

export const BADGE_BUCKET = 'badge-icons';
/** 관리자가 올리는 뱃지 이미지 (DB 검사와 같은 모양) */
export const BADGE_ICON_PATH = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(png|webp)$/;
export const BADGE_ICON_MAX_BYTES = 256 * 1024;

export const BADGE_CATEGORY: Record<BadgeCategory, { ko: string; en: string }> = {
  identity: { ko: '소속·자격', en: 'Identity' },
  trust: { ko: '신뢰·안전교육', en: 'Trust' },
  expertise: { ko: '전문 자격·분야', en: 'Expertise' },
  experience: { ko: '활동 경험', en: 'Experience' },
  quality: { ko: '서비스 품질', en: 'Quality' },
};
export const BADGE_TYPE: Record<BadgeType, string> = {
  binary: '인증 충족 여부',
  scored: '점수 심사',
  tiered: '단계형 등급',
  limited: '한정 발급',
};
export const AWARD_STATUS: Record<AwardStatus, { ko: string; en: string }> = {
  pending: { ko: '심사 대기', en: 'Under review' },
  active: { ko: '발급', en: 'Active' },
  suspended: { ko: '일시 중지', en: 'Paused' },
  expired: { ko: '만료', en: 'Expired' },
  revoked: { ko: '회수', en: 'Removed' },
  rejected: { ko: '반려', en: 'Not issued' },
};

/** 다국어 칸에서 그 언어 (없으면 다른 언어) */
export const tr = (v: I18n | null | undefined, lang: Lang) => (v ? v[lang] || v[lang === 'en' ? 'ko' : 'en'] || '' : '');

/** 뱃지 이름 (단계형이면 단계 이름까지) */
export const badgeTitle = (b: Pick<PublicBadge, 'name' | 'tier_name'>, lang: Lang) =>
  b.tier_name ? `${tr(b.name, lang)} · ${tr(b.tier_name, lang)}` : tr(b.name, lang);

export const badgeIconUrl = (path: string) =>
  `${String(import.meta.env.PUBLIC_SUPABASE_URL ?? '').replace(/\/$/, '')}/storage/v1/object/public/${BADGE_BUCKET}/${path}`;

const esc = (s: string) => s.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);

/** 뱃지 아이콘 HTML (올린 이미지 → 내장 아이콘 → 방패) */
export function badgeIconHtml(b: Pick<PublicBadge, 'icon' | 'icon_path'>, cls: string): string {
  if (b.icon_path && BADGE_ICON_PATH.test(b.icon_path)) {
    return `<img src="${esc(badgeIconUrl(b.icon_path))}" alt="" width="24" height="24" loading="lazy" decoding="async" class="${cls} object-contain">`;
  }
  const name = isIconName(b.icon) ? b.icon : 'shield';
  return `<svg viewBox="0 0 24 24" class="${cls}" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${ICON_PATHS[name]}</svg>`;
}

/** 공개 순서: 관리자가 정한 노출 순서 → 코드 */
export const sortBadges = <T extends Pick<PublicBadge, 'display_order' | 'code'>>(list: T[]) =>
  [...list].sort((a, b) => a.display_order - b.display_order || a.code.localeCompare(b.code));

/**
 * 카드용 대표 뱃지 줄 (최대 max개). 서버(components/ui/BadgeChips.astro)와 브라우저(lib/routeCardHtml.ts)가 같은 HTML을 쓴다.
 * 글자는 이스케이프한다. 뱃지가 없으면 빈 문자열.
 */
export function badgeChipsHtml(badges: Pick<PublicBadge, 'code' | 'name' | 'tier_name' | 'icon' | 'icon_path' | 'display_order'>[], lang: Lang, max = 3, cls = 'mt-2'): string {
  const list = sortBadges(badges).slice(0, max);
  if (!list.length) return '';
  const label = lang === 'ko' ? '지기 뱃지' : 'Jigi badges';
  return `<ul class="${cls} flex flex-wrap gap-1.5" aria-label="${label}">${list.map((b) =>
    `<li class="inline-flex max-w-full items-center gap-1 rounded-full border border-hairline bg-paper px-2 py-0.5 text-[0.75rem] leading-5 font-semibold text-ink">${badgeIconHtml(b, 'size-3.5 shrink-0 text-on-blue')}<span class="truncate">${esc(badgeTitle(b, lang))}</span></li>`).join('')}</ul>`;
}

export const PUBLIC_BADGE_COLUMNS =
  'user_id, code, category, badge_type, name, description, criteria_summary, public_detail_label, icon, icon_path, display_order, tier, tier_name, tier_rank, cohort, public_detail, issued_at, expires_at, review_due_at';

/** 지기들의 공개 뱃지 (user_id → 노출 순서대로). 실패하면 빈 Map — 뱃지 없이 화면은 그대로 */
export async function loadPublicBadges(supabase: SupabaseClient, userIds: string[]): Promise<Map<string, PublicBadge[]>> {
  const ids = [...new Set(userIds)].filter(Boolean);
  const out = new Map<string, PublicBadge[]>();
  if (!ids.length) return out;
  const { data, error } = await supabase.from('public_jigi_badges').select(PUBLIC_BADGE_COLUMNS).in('user_id', ids);
  if (error) {
    console.error('[YEONON] load public badges:', error.code, error.message);
    return out;
  }
  for (const b of sortBadges((data ?? []) as PublicBadge[])) out.set(b.user_id, [...(out.get(b.user_id) ?? []), b]);
  return out;
}

/** 내 지기 뱃지 (계정 화면). 함수가 없으면(27번 전) 빈 목록 */
export async function loadMyBadges(supabase: SupabaseClient): Promise<MyBadge[]> {
  const { data, error } = await supabase.rpc('my_jigi_badges');
  if (error) {
    if (!/my_jigi_badges/.test(error.message)) console.error('[YEONON] my_jigi_badges:', error.code, error.message);
    return [];
  }
  return (data ?? []) as MyBadge[];
}

/** 날짜 (한국 시간) */
export const badgeDate = (iso: string, lang: Lang) =>
  new Date(iso).toLocaleDateString(lang === 'ko' ? 'ko-KR' : 'en-US', { timeZone: 'Asia/Seoul', year: 'numeric', month: 'short', day: 'numeric' });
