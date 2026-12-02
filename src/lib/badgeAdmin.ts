/**
 * 관리자 뱃지 화면 도우미 (/admin/badges, /admin/badges/awards). 저장은 모두 DB 함수(admin_*)로 — 함수가 관리자인지 다시 확인한다.
 */
import type { SupabaseClient } from '@supabase/supabase-js';
import { field } from './forms';
import { clean } from '../scripts/formSafety';
import type { I18n } from './badges';

export interface Criterion {
  id: string;
  badge_id: string;
  criteria_version: number;
  position: number;
  criterion_key: string;
  name: I18n;
  criterion_type: 'check' | 'score' | 'metric';
  required: boolean;
  maximum_score: number | null;
  threshold: number | null;
  evaluation_rules: Record<string, unknown>;
}

export interface Evidence {
  criterion_id: string;
  passed: boolean;
  score: number | null;
  method: string | null;
  reference_note: string | null;
  checked_at: string;
  purged_at: string | null;
}

export const CRITERION_COLUMNS = 'id, badge_id, criteria_version, position, criterion_key, name, criterion_type, required, maximum_score, threshold, evaluation_rules';

/** 뱃지별 현재(또는 지정) 버전의 기준 항목 */
export async function loadCriteria(supabase: SupabaseClient, badgeIds: string[], versionOf: (id: string) => number) {
  const out = new Map<string, Criterion[]>();
  if (!badgeIds.length) return out;
  const { data } = await supabase.from('badge_criteria').select(CRITERION_COLUMNS).in('badge_id', badgeIds).order('position');
  for (const c of (data ?? []) as Criterion[]) {
    if (c.criteria_version !== versionOf(c.badge_id)) continue;
    out.set(c.badge_id, [...(out.get(c.badge_id) ?? []), c]);
  }
  return out;
}

/** 증빙 칸 이름 (components/admin/BadgeEvidenceFields.astro와 같다) */
export const evName = (key: string, part: 'passed' | 'score' | 'method' | 'note') => `ev_${key}_${part}`;

/** 폼 → 증빙 목록 (기준 항목 순서대로). 아무 칸도 건드리지 않은 항목은 뺀다 */
export function readEvidence(fd: FormData, criteria: Criterion[]) {
  return criteria
    .map((c) => {
      const passed = field(fd, evName(c.criterion_key, 'passed')) === 'yes';
      const scoreRaw = field(fd, evName(c.criterion_key, 'score')).trim();
      const score = /^\d{1,4}$/.test(scoreRaw) ? Number(scoreRaw) : null;
      const method = clean(field(fd, evName(c.criterion_key, 'method')), 40);
      const note = clean(field(fd, evName(c.criterion_key, 'note')), 200);
      return { criterion_key: c.criterion_key, passed, score, method, note, touched: passed || score !== null || Boolean(method || note) };
    })
    .filter((e) => e.touched)
    .map(({ touched: _t, ...e }) => e);
}

/** 날짜 칸(YYYY-MM-DD) → 그날 한국 시간 끝 (비우면 null) */
export function readDate(fd: FormData, name: string): string | null {
  const v = field(fd, name).trim();
  return /^\d{4}-\d{2}-\d{2}$/.test(v) ? `${v}T23:59:59+09:00` : null;
}

/** ISO → date 칸 값 (한국 날짜) */
export const dateInput = (iso: string | null | undefined) => (iso ? new Date(iso).toLocaleDateString('sv-SE', { timeZone: 'Asia/Seoul' }) : '');

/** 발급 건너뜀 이유 */
export const SKIP_REASON: Record<string, string> = {
  not_found: '회원 없음',
  self: '본인',
  not_jigi: '지기 신청·승인 회원이 아님',
  already_has: '이미 진행 중인 발급 있음',
  limit_reached: '한정 발급 수량 도달',
  criteria: '기준 미충족(필수 항목·점수)',
};

/** DB 오류 → 관리자 문구 */
export function badgeErrorMessage(message: string): string {
  return /admin only/.test(message) ? '관리자만 할 수 있어요.'
    : /reason required/.test(message) ? '사유를 적어 주세요. 뱃지 기록에 남아요.'
    : /required criteria not met: (.+)/.test(message) ? `필수 항목이 충족되지 않았어요: ${message.match(/required criteria not met: (.+)/)![1]}`
    : /score .* below pass score/.test(message) ? `통과 점수에 못 미쳐요 (${message}).`
    : /score above maximum/.test(message) ? '배점보다 높은 점수가 있어요.'
    : /tier required/.test(message) ? '단계형 뱃지는 단계를 골라야 해요.'
    : /tier not allowed/.test(message) ? '단계형이 아닌 뱃지에는 단계를 넣을 수 없어요.'
    : /tier in use/.test(message) ? '이미 발급된 단계는 지울 수 없어요.'
    : /badge inactive/.test(message) ? '사용 중지된 뱃지예요. 먼저 사용으로 바꿔 주세요.'
    : /choose 1 to 200/.test(message) ? '회원을 1~200명 골라 주세요.'
    : /own badge/.test(message) ? '본인 뱃지는 바꿀 수 없어요.'
    : /not pending|not active|not suspended|not revocable|not reissuable|not editable/.test(message) ? '지금 상태에서는 할 수 없는 처리예요. 새로고침 후 다시 확인해 주세요.'
    : /duplicate key|badge_definitions_code_key/.test(message) ? '같은 코드의 뱃지가 이미 있어요.'
    : /pass score above total/.test(message) ? '통과 점수가 배점 합계보다 커요.'
    : /violates check constraint/.test(message) ? '입력값 형식을 확인해 주세요 (코드는 영문 소문자·숫자·_ 3~40자, 이름은 한글·영문 모두 필요).'
    : /invalid number|invalid/.test(message) ? '입력값을 확인해 주세요.'
    : /admin_save_badge|admin_issue_badge|badge_definitions/.test(message) ? '뱃지 기능을 쓰려면 Supabase에서 SQL 27번을 먼저 실행해 주세요.'
    : '저장하지 못했어요. 다시 시도해 주세요.';
}
