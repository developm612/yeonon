/**
 * 쿠폰 프로모션 스위치 (docs/coupons.md). 켜기/끄기와 캠페인 코드는 여기 한 곳에서 바꾼다.
 *   popup      : 홈(/) 첫 방문 팝업. 꺼도 /coupons 페이지·예약 화면 쿠폰은 그대로 동작한다.
 *   couponCode : 팝업·/coupons 페이지가 보여 주는 캠페인 (DB coupon_campaigns.code)
 * 캠페인 자체의 켜기/끄기·한도·기간은 DB 값이다 — 관리자 화면 /admin/promotions [쿠폰 캠페인].
 * 캠페인이 꺼져 있거나 마감이면 팝업은 스스로 숨는다.
 */
export const PROMO = {
  popup: true,
  couponCode: 'MEMBER100',
  /** 화면이 뜬 뒤 팝업을 띄우기까지 (ms) */
  popupDelayMs: 1000,
} as const;
