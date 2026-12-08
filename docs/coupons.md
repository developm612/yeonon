# 쿠폰 (MEMBER100)

마이그레이션: `supabase/migrations/20261204000028_coupons.sql` (27번은 지기 뱃지라 쿠폰은 **28번**)
되돌리기: `supabase/rollback/20261204000028_coupons_rollback.sql`

## 정책

| 항목 | 값 |
|---|---|
| 캠페인 | "Member 100% coupon", 코드 `MEMBER100`, 할인율 100%, 최대 할인액 없음 |
| 수량 | 선착순 10장. 다 나가면 마감 |
| 1인 한도 | 계정당 1장 (`user_coupons` 유니크: 회원 + 캠페인) |
| 사용 기간 | 받은 시점부터 2개월 (`expires_at = issued_at + valid_interval`) |
| 받을 수 있는 사람 | 여행자 권한(`roles`에 traveler)이 있는 활동 회원 + 온보딩 완료. 온보딩 전이면 마친 뒤 받는다 |
| 예약 1건 | 쿠폰 1장만 쓸 수 있다 |
| 다른 할인 | 합산하지 않는다. 쿠폰과 프로모션 중 할인액이 큰 쪽 하나만 적용. 쿠폰이 더 이득이 아니면(같거나 작으면) 쿠폰을 쓰지 않고 남겨 둔다 |
| 기본 선택 | 할인율 높은 순 → 같으면 만료가 빠른 순. 예약 화면에서 다른 쿠폰이나 "Don't use a coupon"을 고를 수 있다 |
| 사용 시점 | 매칭을 요청할 때 `used`가 된다. 거절·만료·취소로 예약이 끝나면 `issued`로 되돌린다. 이미 만료 시각이 지난 쿠폰은 `expired`로 남는다. 완료된 예약의 쿠폰은 `used`로 남는다 |
| 결제 | 없음. 할인은 예약 가격 스냅샷(`discount_rate`·`final_price`·`coupon_id`·`coupon_name`)과 기록에만 남는다 |

이미 받은 쿠폰은 캠페인을 끄거나 받기 기간이 끝나도 만료 전까지 쓸 수 있다. 캠페인 켜기/끄기는 **받기**만 막는다.

## 구조

### DB (28번)

- `coupon_campaigns`: code(unique), name, discount_rate, max_discount(null = 한도 없음), valid_interval(기본 2개월), starts_at/ends_at(받기 기간), total_limit, claimed_count, is_active. 관리자만 읽는다.
- `user_coupons`: user_id, campaign_id, status(`issued`/`used`/`expired`), issued_at, expires_at, used_booking_id, used_at. 본인과 관리자만 읽는다. 쓰기는 함수로만 한다.
- `bookings.coupon_id`, `bookings.coupon_name`: 쿠폰을 쓴 예약의 스냅샷. 쿠폰을 쓰면 `promotion_id`는 비어 있다.
- 인덱스 `bookings_one_live_per_coupon`: 쿠폰 1장은 진행 중·완료 예약 1건에만 쓸 수 있다. 함수의 행 잠금이 먼저 막고, 이 인덱스가 한 번 더 막는다.

| 함수 | 누가 | 하는 일 |
|---|---|---|
| `claim_coupon(code)` | 로그인 회원 | 캠페인 행을 잠그고(`for update`) 확인한다: 권한 → 이미 받음 → 기간·켜짐 → 남은 수량. 결과: `claimed`/`already_claimed`/`sold_out`/`ended`/`not_eligible`/`login_required` |
| `coupon_campaign_public(code)` | 누구나(anon 포함) | 이름·할인율·최대 할인액·한도·남은 수량·상태(`open`/`sold_out`/`ended`/`upcoming`/`off`)·사용 기간. 회원 정보는 없다 |
| `my_coupons()` | 본인 | 내 쿠폰. 만료 시각이 지난 `issued`는 `expired`로 보인다. 쓸 수 있는 것부터 기본 선택 순서로 정렬 |
| `booking_quote(route, coupon?)` | 여행자 | 가격 미리 보기. 쿠폰이 이득일 때만 `coupon_id`를 채운다. `base_rate`는 쿠폰 없이 적용될 할인율 |
| `request_booking(..., p_coupon_id?)` | 여행자 | 쿠폰이 본인 것·`issued`·만료 전이 아니면 `coupon_unavailable`. 이득이면 적용하고 `used`로 바꾸며, 결과에 `coupon_code`를 담는다 |
| 트리거 `bookings_coupon_restore` | (자동) | 예약이 pending/confirmed에서 declined/expired/cancelled로 바뀌면 쿠폰을 복구한다. respond·expire·cancel·관리자 취소·탈퇴 경로를 한 곳에서 처리 |
| `expire_coupons()` | cron `yeonon-expire-coupons` (매일 04:50 KST) | 만료 시각이 지난 `issued`를 표에도 `expired`로 반영 |
| `admin_save_coupon_campaign(...)` | 관리자 | 켜기/끄기·한도·받기 기간. 한도는 받은 수보다 작게 할 수 없다. `audit_log`에 `coupon_campaign.save`로 기록 |

`booking_quote`와 `request_booking`은 인자가 늘어서 옛 버전(1칸·4칸)을 지우고 새로 만든다. 4칸 호출은 기본값 덕분에 그대로 동작한다.

### 화면

- `src/config/promo.ts`: 홈 팝업 켜기/끄기, 캠페인 코드, 팝업 지연(1초)을 한 곳에서 정한다.
- `/coupons` (`src/pages/coupons.astro`): 공개, 영어, 세션 기준으로 그린다(캐시 안 함).
  - 비로그인: `Sign in to get coupon` → `/login?next=/coupons?claim=1`
  - 새 회원: 로그인 후 `/coupons?claim=1` → 온보딩(`next` 유지, `lib/authNext.ts` `onboardingDestination`) → 다시 `/coupons?claim=1`
  - `?claim=1`로 돌아오면 스크립트가 받기를 한 번 실행하고 주소에서 지운다. 새로고침해도 반복하지 않는다.
  - 받기는 `POST /api/coupons/claim`. 스크립트가 없을 때는 폼 전송 후 `?result=`로 돌아온다.
- 홈 팝업 (`src/components/promo/PromoPopup.astro`): 홈은 캐시되는 화면이라 표시 여부를 브라우저가 `/api/coupons/status`로 정한다(`lib/coupons.ts` `shouldShowPromo`).
  - 숨기는 경우: 캠페인이 open이 아님, 이 계정이 이미 받음, 관리자·지기 모드, 오늘 "Don't show again today"를 누름
  - "Don't show again today"는 localStorage 키 `yeonon_promo_hide_<CODE>`에 한국 날짜를 저장한다(try/catch 처리).
  - BottomSheet를 쓴다. ESC·바깥 클릭으로 닫히고, 첫 포커스는 주 버튼, 닫히면 원래 포커스로 돌아간다.
- `/me`: "My coupons" 목록(상태·만료일). 쿠폰이 없고 캠페인도 열려 있지 않으면 숨긴다.
- 루트 상세 요청 폼 (`RequestCta.astro`): 쿠폰 선택칸과 원래 가격·할인·최종 가격. 쿠폰을 바꾸면 예약 패널과 하단 바의 가격도 바뀐다. 미리 보기 계산은 `lib/coupons.ts`가 하고, 최종 계산은 DB가 다시 한다.
- 예약 상세·지기 예약·관리자 예약·CSV: 할인 이름으로 쿠폰 이름을 먼저 보여 준다.
- `/admin/promotions` → **쿠폰 캠페인**:
  - 켜기/끄기, 선착순 한도, 받기 기간을 바꿀 수 있다.
  - 받음·사용·만료·남은 수량을 보여 준다.
  - 받은 회원 목록은 화면에 표시 이름만 나온다. CSV(`coupon_claims`)에는 이메일이 "민감 항목 포함"을 체크했을 때만 들어간다.
- 이용약관 제10조(국문)와 10(영문)에 쿠폰 조항을 추가했다: 발급·사용 조건, 선착순, 만료, 부정 사용 시 회수.
  - ⚠️ 시행일(`src/config/legal.ts`)은 바꾸지 않았다. 재동의를 받을지는 운영 결정 사항이다.

### GA4 (개인 식별 정보 없음)

| 이벤트 | 파라미터 | 보내는 곳 |
|---|---|---|
| `promo_popup_view` | coupon_code | 팝업이 열릴 때 |
| `promo_popup_click` | coupon_code | "Get my coupon" |
| `promo_popup_dismiss` | coupon_code, today(bool) | 클릭 없이 닫을 때 |
| `coupon_claim` | coupon_code, result | /coupons 받기 결과(스크립트), 폼 전송이면 다음 화면 |
| `coupon_redeem` | coupon_code | 쿠폰이 실제로 쓰인 예약 요청 뒤 다음 화면 |

GA4 관리 → 맞춤 정의에 **이벤트 범위** 맞춤 측정기준 `coupon_code`, `result`를 등록한다. `today`는 필요할 때만 등록한다.

## 배포 순서

1. **백업**: Supabase 대시보드 → Database → Backups에서 최신 백업 시점을 확인한다(또는 수동 백업).
2. **28번 실행**: SQL Editor에 `20261204000028_coupons.sql`을 붙여 실행한다. 여러 번 실행해도 된다.
3. **검증 쿼리** (아래 SQL) 실행
4. **코드 배포**: main에 push → Vercel
   - 예약 화면이 `bookings.coupon_name`을 읽으므로 **반드시 28번을 먼저 실행한다**.
   - dev 미리보기도 같은 DB를 쓴다.
5. `/admin/promotions`에서 **MEMBER100 캠페인만 켠다**.
   - **Early member는 끄지 않는다 — 2027-01-01 자동 종료(29번)**. 약관 제10조가 종료 30일 전 공지를 약속하므로,
     2026-12-15 전 가입자에게 2027-01-01 0시(KST)까지 적용되고 저절로 끝난다 (docs/legal-2026-12-15.md).
   - 얼리 멤버(100%)는 쿠폰이 더 이득이 아니어서 쿠폰이 쓰이지 않고 남는다. 쿠폰은 사실상 12-15 이후 가입자용이다.
6. GA4 맞춤 측정기준 `coupon_code`, `result`를 등록한다.

## 검증 쿼리

```sql
-- 캠페인: 꺼진 상태로 1건
select code, name, discount_rate, max_discount, valid_interval, total_limit, claimed_count, is_active
from public.coupon_campaigns;
-- 함수·트리거·크론
select proname, pg_get_function_identity_arguments(oid) from pg_proc
where proname in ('claim_coupon','coupon_campaign_public','my_coupons','booking_quote','request_booking','admin_save_coupon_campaign','expire_coupons')
order by 1;                                   -- booking_quote(2칸)·request_booking(5칸)만 있어야 한다
select tgname from pg_trigger where tgname = 'bookings_coupon_restore';
select jobname, schedule from cron.job where jobname = 'yeonon-expire-coupons';
-- 공개 정보 (state: off)
select public.coupon_campaign_public('MEMBER100');
-- Early member는 그대로 켜져 있어야 한다 (끄지 않는다 — 29번이 기간으로 끝낸다)
select name, discount_rate, is_active from public.promotions;
```

오픈 후 확인:

```sql
select c.code, c.claimed_count, c.total_limit,
       count(*) filter (where u.status = 'used') used,
       count(*) filter (where u.status = 'issued' and u.expires_at > now()) ready
from public.coupon_campaigns c left join public.user_coupons u on u.campaign_id = c.id group by 1, 2, 3;
select b.id, b.status, b.coupon_name, b.final_price, u.status coupon_status
from public.bookings b join public.user_coupons u on u.id = b.coupon_id order by b.created_at desc;
```

## 롤백

1. 쿠폰 이전 커밋을 다시 배포할 준비를 한다.
2. `supabase/rollback/20261204000028_coupons_rollback.sql`을 실행한다. 여러 번 실행해도 된다.
   - 쿠폰 함수·트리거·크론을 지운다.
   - `booking_quote(uuid)`와 `request_booking` 4칸을 28번 이전 내용으로 되돌린다.
   - 캠페인을 끈다.
3. 예전 코드를 배포한다.

표(`coupon_campaigns`·`user_coupons`)와 `bookings.coupon_id/coupon_name`은 지우지 않는다. 받은 쿠폰과 예약 기록이 그대로 남고, 28번을 다시 실행하면 이어서 쓴다. 롤백 뒤에 쿠폰을 쓴 예약이 거절·취소돼도 쿠폰은 자동으로 돌아오지 않는다. 롤백 파일 마지막 쿼리가 진행 중인 해당 예약을 보여 준다.

## 테스트 (로컬 PostgreSQL 17 + Supabase 대역, 실제 권한·RLS)

- 쿠폰 78건 통과
  - 11명이 동시에 받기 → 정확히 10명 성공, 1명 sold_out (advisory lock으로 11개 세션을 동시에 출발시킴)
  - 같은 계정 2번 → already_claimed. 비로그인·온보딩 전·정지 회원·관리자 전용 계정 → login_required/not_eligible
  - 테이블 직접 쓰기 차단, 남의 쿠폰 사용·조회 차단, 쿠폰 2장 전달 불가, 사용된 쿠폰 재사용 차단, DB 인덱스 차단
  - 2개월 만료 경계(직전 사용 가능, 만료 시각 이후 차단), 만료 쿠폰은 요청·미리 보기에서 제외
  - 거절·만료(무응답)·여행자 취소·지기 취소 후 복구. 만료 뒤 취소면 expired. 완료된 예약은 used 유지
  - 할인 비교: Early member 100%와 같으면 쿠폰 미사용, 60% 프로모션 > 50% 쿠폰이면 프로모션 적용
  - 최대 할인액, 기본 선택 순서, 캠페인 종료 후 already_claimed 응답
- 28번 두 번 실행, 롤백 두 번 → 옛 함수로 요청 동작 → 28번 재적용(쿠폰 데이터 보존)
- 기존 회원 역할 시나리오 75건과 뱃지 시나리오 50건이 28번 적용 뒤에도 통과
- 화면 로직 단위 테스트 23건
  - 팝업 표시 조건, 한국 자정 날짜 키
  - 로그인 → 온보딩 → `/coupons?claim=1` 복귀
  - 가격 계산이 DB 정수 나눗셈과 일치, 기본 선택 순서
- `npm run build` 통과. `astro check`는 기존 `astro.config.mjs` 오류 4건만 남음
