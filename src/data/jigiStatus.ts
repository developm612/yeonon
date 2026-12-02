/**
 * 지기 신청서 상태(심사 단계)와 회원의 지기 상태(자격) 이름·설명 — 지기 화면·여행자 내 정보·관리자 화면이 같이 쓴다.
 * 둘은 다르다 (docs/member-roles.md):
 *   신청서 상태  : 신청서 한 건의 심사 단계 (접수 → 인터뷰 → 승인/보류/반려, 승인 후 권한 회수 시 revoked)
 *   지기 상태    : 회원의 지기 자격 (profiles.jigi_status) — 접수·인터뷰·보류는 모두 pending
 */
import type { JigiStatus } from '../lib/profile';

export const APPLICATION_STATUS = {
  submitted: { label: '접수됨', desc: '신청서를 받았어요. 검토 후 인터뷰 일정을 연락드릴게요.' },
  interview: { label: '인터뷰', desc: '인터뷰 단계예요. 안내드린 일정을 확인해 주세요.' },
  approved: { label: '승인', desc: '지기로 승인되었어요! 내 루트에서 나만의 루트를 만들어 보세요.' },
  on_hold: { label: '보류', desc: '지금은 심사를 잠시 보류했어요. 필요하면 따로 연락드릴게요.' },
  rejected: { label: '반려', desc: '이번에는 함께하기 어려워요. 신청해 주셔서 감사합니다.' },
  revoked: { label: '권한 회수', desc: '지기 활동이 종료된 신청서예요.' },
} as const;

export type ApplicationStatus = keyof typeof APPLICATION_STATUS;
export const APPLICATION_STATUSES = Object.keys(APPLICATION_STATUS) as ApplicationStatus[];
/** 관리자가 심사 화면에서 고를 수 있는 상태 (회수는 회원 화면의 '권한 회수'로만) */
export const REVIEWABLE_STATUSES: ApplicationStatus[] = ['submitted', 'interview', 'on_hold', 'approved', 'rejected'];
/** 아직 심사 중인 신청서 */
export const OPEN_APPLICATION_STATUSES: ApplicationStatus[] = ['submitted', 'interview', 'on_hold'];

/** 회원의 지기 상태 — ko: 지기 화면·관리자, en: 여행자 내 정보(/me) */
export const JIGI_STATUS: Record<JigiStatus, { ko: string; en: string; tone: 'muted' | 'info' | 'ok' | 'warn' | 'error' }> = {
  not_applied: { ko: '미신청', en: 'Not applied', tone: 'muted' },
  pending: { ko: '심사 중', en: 'Under review', tone: 'info' },
  approved: { ko: '승인된 지기', en: 'Approved jigi', tone: 'ok' },
  rejected: { ko: '반려', en: 'Not approved', tone: 'error' },
  suspended: { ko: '활동 정지', en: 'Paused', tone: 'warn' },
  withdrawn: { ko: '활동 종료', en: 'Ended', tone: 'muted' },
};
export const JIGI_STATUSES = Object.keys(JIGI_STATUS) as JigiStatus[];

/** 지기 신청서를 (다시) 낼 수 있는 상태 — DB 함수 submit_jigi_application()과 같은 조건 */
export const CAN_APPLY: JigiStatus[] = ['not_applied', 'rejected', 'withdrawn'];

/** 관리자 화면 배지 색 */
export const TONE_CLASS = {
  muted: 'bg-bg text-muted',
  info: 'bg-brand-soft text-brand',
  ok: 'bg-jigi-soft text-jigi-strong',
  warn: 'bg-[#FFF4E0] text-[#8A5A00]',
  error: 'bg-[#FDECEC] text-[#8A1C1C]',
} as const;
