/**
 * 예약 달력 공용 계산 (관리자 /admin/bookings, 지기 /partner/bookings · /partner/routes).
 * 날짜는 모두 한국 시간(Asia/Seoul) 기준. 주소의 ?month=YYYY-MM(보는 달), ?date=YYYY-MM-DD(고른 날)를 읽는다.
 */
import type { BookingStatus } from '../data/bookingOptions';

/** 하루 칸 숫자: 전체 / 확정(초록) / 완료(파랑) / 거절·만료·취소(빨강) / 응답 대기(노랑) / 열린 시간(회색, 선택) */
export interface DayCount { total: number; confirmed: number; completed: number; off: number; pending: number; open: number }

const KST_DATE = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Seoul' });
const KST_TIME = new Intl.DateTimeFormat('ko-KR', { timeZone: 'Asia/Seoul', hour: '2-digit', minute: '2-digit', hour12: false });

/** 한국 시간 날짜 'YYYY-MM-DD' */
export const kstDate = (d: Date | string) => KST_DATE.format(typeof d === 'string' ? new Date(d) : d);
/** 한국 시간 'HH:MM' */
export const kstTime = (iso: string) => KST_TIME.format(new Date(iso));

const pad = (n: number) => String(n).padStart(2, '0');

export interface CalendarRange {
  today: string;
  /** 고른 날 (없으면 null) */
  date: string | null;
  month: string;
  monthStart: string;
  monthEnd: string;
  dayStart: string | null;
  dayEnd: string | null;
}

export function calendarRange(url: URL): CalendarRange {
  const today = kstDate(new Date());
  const dateParam = url.searchParams.get('date') ?? '';
  const noon = new Date(`${dateParam}T12:00:00+09:00`);
  const date = /^\d{4}-\d{2}-\d{2}$/.test(dateParam) && !Number.isNaN(noon.getTime()) && kstDate(noon) === dateParam ? dateParam : null;
  const monthParam = url.searchParams.get('month') ?? '';
  const month = /^\d{4}-(0[1-9]|1[0-2])$/.test(monthParam) ? monthParam : (date ?? today).slice(0, 7);
  const [y, m] = month.split('-').map(Number);
  const dayStart = date ? `${date}T00:00:00+09:00` : null;
  return {
    today,
    date,
    month,
    monthStart: `${month}-01T00:00:00+09:00`,
    monthEnd: `${m === 12 ? y + 1 : y}-${pad(m === 12 ? 1 : m + 1)}-01T00:00:00+09:00`,
    dayStart,
    dayEnd: dayStart ? new Date(new Date(dayStart).getTime() + 86_400_000).toISOString() : null,
  };
}

const empty = (): DayCount => ({ total: 0, confirmed: 0, completed: 0, off: 0, pending: 0, open: 0 });

/** 예약을 만남 날짜별로 센다 */
export function countBookingsByDay(rows: { status: BookingStatus; starts_at: string }[], into: Record<string, DayCount> = {}) {
  for (const r of rows) {
    const c = (into[kstDate(r.starts_at)] ??= empty());
    c.total += 1;
    if (r.status === 'confirmed') c.confirmed += 1;
    else if (r.status === 'completed') c.completed += 1;
    else if (r.status === 'pending') c.pending += 1;
    else c.off += 1; // declined · expired · cancelled
  }
  return into;
}

/** 열린 시간(슬롯)을 날짜별로 센다 */
export function countOpenSlotsByDay(rows: { starts_at: string }[], into: Record<string, DayCount> = {}) {
  for (const r of rows) (into[kstDate(r.starts_at)] ??= empty()).open += 1;
  return into;
}

/** '11월 29일 (일)' */
export function dayTitle(date: string): string {
  const [, m, d] = date.split('-').map(Number);
  const w = ['일', '월', '화', '수', '목', '금', '토'][new Date(`${date}T12:00:00+09:00`).getUTCDay()];
  return `${m}월 ${d}일 (${w})`;
}
