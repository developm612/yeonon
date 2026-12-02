# 회원 역할 재설계 — 한 계정으로 여행자 + 지기

2026-12 · 브랜치 `feat/multi-role-members` · DB 마이그레이션 `supabase/migrations/20261202000026_member_roles.sql`

> 목표: 누구나 하나의 Google 계정으로 **여행자(Traveler)** 가 되고, 지기 자격을 **승인받은 회원은 같은 계정으로 지기 활동도** 한다.
> 가입 때 역할을 고르는 절차와 "한 계정 = 한 역할" 원칙을 없앤다.

---

## 1. 기존 구조 분석 (변경 전)

스택: Astro 5(SSR, Vercel) + Supabase(Postgres + Auth + RLS + Realtime) + Preact 아일랜드. 새 기술은 들이지 않았다.

| 항목 | 위치 | 변경 전 동작 |
|---|---|---|
| Google OAuth | `src/pages/auth/google.ts` → `auth/callback.ts` | Supabase OAuth(PKCE). `auth.users` 1명 = 1행이라 같은 Google 계정으로 중복 계정이 생기지 않는다 (그대로 유지) |
| 가입 트리거 | `handle_new_user()` (01번) | `auth.users` → `profiles` 1행 (`on conflict do nothing`) |
| 역할 칸 | `profiles.role` (traveler·jigi·admin·null) | **하나만**. null = 온보딩 전 |
| 온보딩 | `src/pages/onboarding.astro`, `complete_onboarding(p_role, …)` | 역할을 한 번 고르면 직접 못 바꿈. 지기를 고르면 `/partner/apply` |
| 역할 변경 | `admin_set_role()` (22번), `src/lib/roleChange.ts` | 메일 문의 → 관리자가 30일에 한 번 여행자↔지기 전환 |
| 접근 제어 | `src/middleware.ts` + `lib/profile.ts`의 `AREAS` | `/for-you·/bookings·/chats·/me` = traveler, `/partner/*` = jigi, 다른 역할 영역 → 자기 홈 |
| 지기 신청 | `jigi_applications` (1인 1건 unique), RLS insert는 `role = 'jigi'`만 | 반려 후 재신청 불가, 반려 사유 칸 없음 |
| 지기 승인 | `review_jigi_application()` | 승인 → `jigi_profiles.is_active = true`. 역할 칸과는 따로 놀아 어긋날 수 있었다 |
| 지기 활동 가능 | `is_approved_jigi()` = role jigi + 활성 + 지기 프로필 활성 | 루트·가능 시간·응답 함수가 사용 |
| 매칭(예약) | `bookings(traveler_id, jigi_id)`, `request_booking()` | **참여 역할은 이미 예약마다 기록**. 요청은 role = traveler만 → 지기는 여행을 못 함. 자기 루트 요청 검사 없음 |
| 추천 | `match_routes()` (17번), `/api/recommend` | 후보 = role jigi인 지기의 공개 루트. 자기 루트 제외 없음 |
| 채팅·후기 | `conversations(traveler_id, jigi_id)`, `chat_role()`, `reviews.author_role` | 대화·후기마다 참여 쪽을 계산 — 역할 칸과 무관 (그대로 호환) |
| 헤더 | `AppTopBar.astro` | `Travelers | 지기` 탭 = 볼 화면 고르기(쿠키 `yeonon_tab`). 여행자 계정이 지기 탭을 열면 "이 계정은 여행자 계정" 안내 |
| 관리자 | `/admin/*` | 회원(정지·메모·역할 바꾸기), 지기 신청 심사, 대시보드 "역할별 회원" |
| Analytics | `components/Analytics.astro`, `lib/analytics.ts` | 운영 주소에서만 GA4. 서버 완료 이벤트 `login`·`sign_up{user_role}`·`match_request`, 화면 이벤트 `preference_select`·`match_view`·`mate_profile_view`. `user_role`은 **sign_up 이벤트 파라미터로만** 쓰였다 |

**실제로 없는 것** (가정하지 않고 구분):
- 다국어 번역 파일·i18n 라이브러리 없음. 문구는 화면에 직접 있고, 여행자 화면 = 영어, 지기·관리자 화면 = 한국어, 온보딩 = 둘 다. → 새 문구도 같은 방식으로 각 화면 언어에 넣었다.
- "지기 검색 결과 목록" 화면 없음 — 피드·추천은 **루트** 단위. 지기 노출 = 루트 노출(`routes` RLS, `public_jigis` 뷰, `match_routes`).
- 별도 Traveler 프로필 표 없음 — 관심사·언어·국적은 `profiles`에 있다. 새 표를 만들지 않고 그대로 둔다 (§3 참고).
- 지기 활동 지역·일정·가격은 `jigi_profiles`가 아니라 루트(`routes.area·list_price`)와 가능 시간(`availability_rules`·`slots`)에 있다 — 그대로.

## 2. 문제가 된 코드

- `profiles.role` 단일 값을 권한·화면·언어 결정에 모두 사용: `middleware.ts`, `lib/profile.ts`(AREAS·homeFor), `AppTopBar`, `BaseLayout`, `api/bookings/*`, `api/recommend`, `lib/chat.ts`, `lib/routeView.ts`, `account/*`, `admin/*`, `scripts/header*`, `api/session.ts` 등 30여 곳.
- DB: `request_booking`·`save_recommendation`(role = traveler), `is_approved_jigi`·`public_jigis`·`match_routes`(role = jigi), `jigi_applications` insert 정책(role = jigi), `complete_onboarding(p_role)`, `admin_set_role`, `is_admin`·`delete_my_account`·`admin_set_user_status`·`admin_dashboard_stats`.
- 지기 승인(`jigi_applications.status`)과 활동 권한(`role`·`jigi_profiles.is_active`)이 서로 다른 칸이라 불일치 가능.
- `jigi_applications.user_id` unique → 반려 후 재신청 불가.
- 자기 루트 요청·추천 방지 없음 (한 계정 한 역할이라 필요 없었다).

## 3. 변경 후 구조

세 가지를 분리한다 (`src/lib/profile.ts` 주석과 같다):

| 개념 | 저장 | 값 | 누가 바꾸나 |
|---|---|---|---|
| **Roles / 권한** | `profiles.roles text[]` | `traveler`(가입 완료 회원 모두) · `jigi`(승인·활동 정지 중) · `admin`(SQL로만) | DB 함수만 (컬럼 쓰기 권한 없음) |
| **Jigi Status** | `profiles.jigi_status` | `not_applied` · `pending` · `approved` · `rejected` · `suspended` · `withdrawn` | DB 함수만 — 모든 경로가 `jigi_transition()` 하나를 거친다 |
| **Active Mode** | `profiles.active_mode` | `traveler` · `jigi` | `set_active_mode()` (지기 모드는 승인된 지기만). 권한이 아님 |

- **불변식(DB 제약)**: `'jigi' ∈ roles ⇔ jigi_status ∈ {approved, suspended}` (`profiles_jigi_role_matches_status`). 승인과 권한이 어긋날 수 없다.
- 지기 프로필 활성(`jigi_profiles.is_active`) = 승인 + 활성 계정. `jigi_transition()`이 함께 맞춘다 → 슬롯 트리거가 열린 시간을 다시 계산.
- 승인되지 않았거나 계정이 정지되면 트리거가 `active_mode`를 traveler로 되돌린다 (화면 쪽 `effectiveMode()`도 같은 규칙).
- 예전 `profiles.role`은 **roles에서 자동 계산**(admin > jigi > traveler)되는 호환 칸으로 남긴다. 직접 바꾸면 오류. 아직 이 칸을 읽는 예전 함수(채팅 경고 문구 언어, 관리자 알림 대상)와 배포 직전의 예전 화면이 그대로 돈다. 다음 정리 때 지운다.
- 지기 신청서는 여러 건(재신청). 열린 신청(접수·인터뷰·보류) + 승인 신청은 **1인 1건**(부분 유니크 인덱스) → 중복 신청·중복 승인 방지. 신청서 상태에 `revoked`(권한 회수) 추가, `reject_reason`(신청자에게 보임) 추가.
- 상태 기록 `jigi_status_history` (관리자만 읽기): 누가·언제·무엇에서 무엇으로·왜·어디서(app/admin/migration).

```
가입(Google) ─▶ 온보딩(이름·동의) ─▶ roles={traveler}, jigi_status=not_applied, mode=traveler
                                       │
             지기 지원하기(/partner/apply) ─▶ submit_jigi_application() ─▶ pending (여행자 기능 그대로)
                                       │
     관리자 심사(/admin/jigi-applications) ─┬─▶ approved: roles+=jigi, 지기 프로필 활성 ─▶ 모드 전환 가능
                                            └─▶ rejected(사유) ─▶ 다시 신청 가능
     관리자 회원 화면(/admin/users): approved ⇄ suspended(정지·복구), approved|suspended ─▶ withdrawn(권한 회수, 재신청 가능)
     어떤 경우에도 계정·traveler 권한·예약·채팅 기록은 유지
```

**모드 전환**: 상단 `Travelers | 지기`(기존 디자인 그대로)가 모드 스위치다. 켜진 쪽 색(Travelers 파랑 / 지기 청록)과 지기 홈의 "지기 모드" 표시로 지금 모드를 알 수 있다.
- 승인된 지기: `/switch` → `set_active_mode()` 저장 → 그 모드 첫 화면. 여행자 화면(피드·루트 등)을 열면 자동으로 traveler, 지기 화면을 열면 jigi로 기억 (middleware·`/api/session`). 첫 화면(`/`)을 열면 마지막 모드로.
- 그 밖의 회원: 지기 쪽은 '지기 지원하기'·신청 현황 화면. 모드는 traveler로 남는다.
- 지기 내 정보에 "여행자 모드로 전환", 여행자 내 정보(/me)에 지기 상태별 한 줄(지원하기 / 신청 현황 / 지기 모드로 전환 / 다시 신청).
- 로그인 세션·계정·예약·채팅은 모드와 무관하다. 예약·대화 화면은 **그 예약에서 내가 참여한 쪽**으로 열린다(`/bookings/[id]` ↔ `/partner/bookings/[id]`, `/chats/[id]` ↔ `/partner/messages/[id]` 자동 이동, 메시지 목록은 그 쪽 대화만).

**접근 규칙** (`lib/profile.ts` `AREAS`, middleware): 여행자 화면 = traveler 권한, `/partner`·`/partner/apply` = 로그인 회원, 그 밖 `/partner/*` = jigi 권한(정지 중에도 예약·채팅 기록은 볼 수 있음, 활동은 DB가 막음), `/admin` = admin. 권한 없는 지기 화면 → `/partner`(신청 현황).

**매칭**: 모든 정상 회원이 요청 가능(`is_traveler`), 자기 루트 요청은 `own_route`로 거절, 추천·`public_jigis`는 `jigi_status = approved` + 활성 프로필만, 추천에서 **보는 사람 자신의 루트 제외**. 예약·대화는 생성 시점의 `traveler_id`·`jigi_id`로 참여 역할이 고정되어 모드와 무관하다. 피드(`/`)는 CDN 캐시 공개 화면이라 자기 루트도 보이지만, 상세 화면에서 "This is your route"로 요청을 막는다.

## 4. DB 변경 (26번)

| 종류 | 내용 |
|---|---|
| 칸 | `profiles.roles`·`jigi_status`·`jigi_status_changed_at`·`active_mode`, `jigi_applications.reject_reason`, `jigi_profiles.approved_at` |
| 제약·인덱스 | roles 값, jigi_status 값, active_mode 값, **jigi 권한 ⇔ 상태**, `jigi_applications_one_live_per_user`(부분 유니크), 신청 상태에 revoked, roles GIN |
| 표 | `jigi_status_history`, `jigi_migration_review`, 백업 `_bak26_profiles`·`_bak26_jigi_applications`·`_bak26_jigi_profiles` (모두 RLS, 관리자/SQL만) |
| 트리거 | `profiles_sync_roles` — roles 정렬·중복 제거, `role` 계산, 권한 없는 jigi 모드 되돌림, role 직접 변경 차단 |
| 새 함수 | `jigi_transition()`(내부), `is_traveler()`(내부), `submit_jigi_application()`, `admin_set_jigi_state()`, `set_active_mode()` |
| 바뀐 함수 | `is_admin`, `is_approved_jigi`, `complete_onboarding`(역할 없음 + 예전 8칸 호환), `review_jigi_application`(+반려 사유, 닫힌 신청 보호, 본인 심사 금지), `request_booking`(+own_route), `match_routes`(+자기 루트 제외), `save_recommendation`, `admin_set_user_status`, `delete_my_account`, `admin_dashboard_stats`, 뷰 `public_jigis` |
| 지운 것 | `admin_set_role`, 신청서 직접 insert 정책·권한 |

큰 함수(request_booking·match_routes·save_recommendation·admin_dashboard_stats)는 원본을 그대로 옮기고 표시한 줄만 바꿨다.

## 5. 수정·추가 파일

추가: `supabase/migrations/20261202000026_member_roles.sql`, `supabase/rollback/20261202000026_member_roles_rollback.sql`, `docs/member-roles.md`
삭제: `src/lib/roleChange.ts`

수정 (src/): `lib/profile.ts`(권한·모드 규칙의 중심), `middleware.ts`, `pages/switch.ts`, `pages/api/session.ts`, `pages/onboarding.astro`, `pages/partner/index.astro`, `pages/partner/apply.astro`, `pages/partner/me.astro`, `pages/me.astro`, `components/partner/PartnerStart.astro`, `components/ui/AppTopBar.astro`, `layouts/BaseLayout.astro`, `scripts/headerAccount.ts`, `scripts/headerIslands.ts`, `pages/index.astro`, `data/jigiStatus.ts`, `pages/api/bookings/{request,respond,cancel}.ts`, `lib/bookings.ts`(own_route 문구), `pages/api/recommend.ts`, `pages/api/admin/export.ts`, `lib/routeView.ts`, `components/routes/RequestCta.astro`, `pages/routes/[id].astro`, `pages/fragments/route-cta/[id].astro`, `components/feed/MyBookingRows.astro`, `lib/routes.ts`, `lib/chat.ts`, `components/chat/InboxView.astro`, `components/islands/ConversationList.tsx`, `pages/bookings/[id].astro`, `pages/partner/bookings/[id].astro`, `pages/chats/[id].astro`, `pages/partner/messages/[id].astro`, `pages/account/{consent,delete,notifications}.astro`, `pages/partner/{availability,profile}.astro`·`partner/bookings/index.astro`·`partner/routes/{index,new,[id]/edit}.astro`(JigiOnly), `pages/admin/{index,users,jigi-applications,reports}.astro`, `lib/adminExport.ts`, `components/Analytics.astro`, `pages/terms.astro`, `pages/privacy.astro`, `README.md`

## 6. 기존 기능에 미치는 영향

- **바뀌는 것**: 온보딩에 역할 선택이 없다. 지기 탭에서 가입한 사람은 가입 후 `/partner`(지기 지원하기)로 간다. 역할 바꾸기 메일·관리자 기능은 없어지고 지기 신청/정지/회수로 대체. 관리자 대시보드 "여행자"·"지기" 수는 겹친다(권한 수). 승인된 지기도 루트를 요청할 수 있다.
- **그대로**: Google 로그인·세션, 예약/채팅/후기/알림/메일 로직과 데이터, 루트·가능 시간·슬롯, 추천 점수식, 디자인 토큰·반응형 레이아웃, 공개 화면 캐시.
- 언어: 여행자 화면 영어, 지기·관리자 화면 한국어는 그대로. 한국인 여행자도 여행자 화면(영어)을 본다 — §11.

## 7. 데이터 마이그레이션 (백필 규칙)

`jigi_status`가 비어 있는 행만 한 번 백필한다 (다시 실행하면 0행). 결정은 모두 `jigi_status_history(source = migration)`에 남는다.

| 예전 role | 최근 신청서 | 지기 프로필 | → jigi_status / roles |
|---|---|---|---|
| traveler, jigi | 없음 | 없음 | not_applied / {traveler} |
| jigi | 접수·인터뷰·보류 | | pending / {traveler} |
| jigi | 반려 | | rejected / {traveler} |
| jigi | 승인 | 활성 (또는 계정 정지) | approved / {traveler, jigi} — **기존 지기 자격 유지** |
| jigi | 승인 | 비활성·없음 (계정 활성) | suspended / {traveler, jigi} + **확인 목록** |
| jigi | 없음 | 활성 샘플(`is_sample`) | approved (seed 테스트 데이터) |
| jigi | 없음 | 있음(샘플 아님) | suspended + **확인 목록** — 임의 승인하지 않음 |
| traveler | 승인 | | withdrawn (예전 관리자 지기→여행자 전환), 신청서 → revoked |
| admin | | | not_applied / {admin} |
| null(온보딩 전) | | | not_applied / {} |

- 승인 여부가 불분명한 회원은 `jigi_migration_review`에 사유와 함께 남고, `/admin/users`에 ⚠ 표시 + 안내가 뜬다. 관리자가 [지기 활동 복구] 또는 [지기 권한 회수]로 정리한다. 정리 후 `update public.jigi_migration_review set resolved_at = now() where user_id = '…';`
- 보존: User ID·Google 연동(auth.users 미변경)·프로필·지기 프로필·관심사·예약·채팅·후기·관리자 권한. 삭제·초기화 없음. 테스트에서 예약·메시지·대화·루트·신청서·회원 수가 전후 동일함을 확인했다.

### 배포 순서 (운영 — **사전 검토 후 사람이 실행**)

1. **백업**: Supabase Dashboard → Database → Backups에서 최신 백업 확인(또는 `pg_dump`). 26번도 처음 실행 때 `_bak26_*` 스냅샷을 만든다.
2. **미리 보기** (읽기 전용, SQL Editor) — 백필 결과 예상:
   ```sql
   select p.role, (select a.status from public.jigi_applications a where a.user_id = p.id order by a.created_at desc limit 1) as app,
          jp.is_active, coalesce(jp.is_sample, false) as sample, p.status, count(*)
   from public.profiles p left join public.jigi_profiles jp on jp.user_id = p.id
   group by 1, 2, 3, 4, 5 order by 1, 2;
   ```
3. 26번 실행 (Preview 브랜치 DB가 있으면 거기서 먼저).
4. **검증**:
   ```sql
   select jigi_status, roles, count(*) from public.profiles group by 1, 2 order by 1, 2;
   select * from public.jigi_migration_review;                                   -- 확인 목록
   select count(*) from public.profiles where role is distinct from
     (case when 'admin' = any(roles) then 'admin' when 'jigi' = any(roles) then 'jigi' when 'traveler' = any(roles) then 'traveler' end); -- 0
   select email from public.profiles where 'admin' = any(roles);                 -- 관리자 그대로인지
   ```
5. 이 브랜치 코드를 배포 (26번 실행 후 바로 — 새 코드는 roles·jigi_status 칸을 읽는다). 실행~배포 사이 예전 화면은 대부분 그대로 돈다: 예전 온보딩은 p_role을 무시하고 여행자로 가입, 예전 심사 화면의 승인은 동작(반려는 사유가 필요해 실패), 예전 "역할 바꾸기"는 동작하지 않는다.
6. GA4 관리 → 맞춤 정의 → **사용자 범위** 측정기준 `active_mode`·`has_jigi_permission`·`jigi_status`, 이벤트 범위 `entry_point`·`from_mode`·`to_mode` 등록 (등록 전 데이터는 보고서에 안 보임).
7. 약관 시행일을 바꿔 재동의를 받을지 결정 (§11).

### 롤백

`supabase/rollback/20261202000026_member_roles_rollback.sql` 실행 → `migrations/` 01~25를 이름 순서대로 다시 실행 → 예전 코드 배포.
26번 직전 값(role, 승인 신청서, 지기 프로필 활성)을 백업에서 되돌리고, 26번 이후 새로 생긴 가입자·신청서는 보존한다(재신청으로 신청서가 2건 이상이면 예전 1인 1건 제약을 다시 걸지 않고 알려 준다). 새 칸은 비워 두어 나중에 26번을 다시 실행하면 그때 값으로 다시 백필한다. 이 전체 순환(적용 → 사용 → 롤백 → 예전 흐름 → 재적용)을 테스트했다.

## 8. 보안 · 호환성

| 요구 | 구현 (서버/DB에서 확인 — 화면 숨김만으로 막지 않음) |
|---|---|
| 일반 회원·미승인 회원의 지기 API 차단 | `is_approved_jigi()`가 roles + jigi_status = approved + 활성 계정 + 활성 지기 프로필을 확인 (루트·가능 시간·응답·공개 프로필 함수 모두), middleware가 `/partner/*`를 jigi 권한으로 막음 |
| 역할·승인 상태 임의 변경 차단 | roles·jigi_status·active_mode 컬럼 쓰기 권한 없음, 신청서 직접 insert 권한 없음, `jigi_transition()` 실행 권한 없음, DB 제약으로 불일치 불가, role 직접 변경 시 오류 |
| 모드 조작으로 권한 획득 불가 | `set_active_mode('jigi')`는 승인된 지기만, 트리거가 되돌림, 모든 권한 확인은 roles·jigi_status 기준 |
| 타인 프로필 수정 차단 | 기존 RLS(`profiles: update own`, `jigi_profiles: update own`) 유지 |
| 관리자 API | `is_admin()`(roles 기준) — 심사·정지·회수 함수, `/api/admin/export`, `/admin/*` middleware |
| 본인 매칭 요청 | `request_booking()` → `own_route`, 화면도 요청 버튼 대신 안내 |
| 정지 시 제한 | 지기 정지: 공개 프로필·루트·슬롯 내려감, 대기 요청 운영팀 취소, 지기 모드 불가, 확정 만남은 유지(관리자 처리). 매 요청마다 DB 값을 읽으므로 세션이 남아 있어도 즉시 반영 |
| 관리자 이해충돌 | 본인 신청서 심사·본인 지기 상태 변경 금지 |
| 개인정보 범위 | 신청서는 본인·관리자만, 심사 메모·상태 기록·확인 목록은 관리자만. 반려 사유만 신청자에게 보임. GA에는 개인 식별 정보 없음 |
| 중복 | 같은 Google 계정 = 같은 auth.users id, 신청: 프로필 행 잠금 + 부분 유니크 인덱스, 승인: 같은 상태 재저장은 무변화 |

## 9. Analytics

| 이벤트 | 언제 | 파라미터 |
|---|---|---|
| `sign_up` (기존) | 온보딩 저장 성공 1회 | `method`, `user_role: 'traveler'`(기존 보고서 호환, 이제 항상 traveler), `entry_point`(jigi/traveler) |
| `login`, `match_request` (기존) | 변경 없음 | |
| `jigi_application_start` | 신청서를 처음 고칠 때 1회 | |
| `jigi_application_submit` | 신청서 저장 성공 | `reapply` |
| `jigi_application_approved` / `_rejected` | 관리자 심사로 실제로 바뀌었을 때 (관리자 세션에서 전송) | |
| `mode_switch` | `/switch`로 모드가 실제로 바뀌었을 때 | `from_mode`, `to_mode` |

사용자 속성: `active_mode`(보고 있는 화면), `has_jigi_permission`, `jigi_status` — 회원 화면에서만(관리자·캐시 공개 화면 제외). 모드 전환·지기 신청은 sign_up으로 세지 않는다.

## 10. 테스트 결과

로컬 PostgreSQL 17에 Supabase 대역(auth·storage·cron·net·pgvector 스텁)을 만들어 **01~25번을 그대로 적용 → 예전 함수로 레거시 데이터 생성 → 26번 2회 적용**한 뒤 실제 `authenticated` 역할 + RLS로 시나리오를 돌렸다.

- 마이그레이션: 11가지 레거시 유형 분류 정확, 재실행 시 변화 없음(멱등), 예약·메시지·대화·루트·신청서·회원 수 보존 ✅
- 시나리오 75건 통과 ✅ — 요청서 §16 전 항목: 외국인·한국인 가입→여행자, 지기 신청, 심사 중 여행자 기능, 심사 중 지기 기능 차단(루트·가능 시간·응답·공개 프로필·지기 모드), 관리자 승인(신원 확인 필수), 모드 자유 전환, 재로그인 후 권한·모드 유지, 기존 여행자·기존 지기(여행자로 요청), 반려(사유 필수·신청자에게 보임)→재신청, 정지 후 여행자 기능·노출 중단·대기 요청 정리·복구, 자기 루트 요청·추천 차단, 모드 전환 후 예약·대화 유지, API로 권한 획득 시도(roles·jigi_status·active_mode 쓰기, 지기 프로필·신청서 직접 insert, 내부 함수·관리자 함수 호출) 차단, 중복 신청·중복 승인 차단, 권한 회수(확정 만남 있으면 차단, 계정·여행자 권한 유지), 탈퇴, 예전 온보딩 호출 호환, 대시보드
- 롤백 → 01~25 재실행 → 예전 온보딩·신청·승인 흐름 동작 → 26번 재적용 정상 ✅
- `lib/profile.ts` 접근·모드 규칙 단위 테스트 5건 ✅ · `astro check` 새 오류 0 (남은 4건은 기존 `astro.config.mjs` 타입 오류) · `npm run build` 성공 ✅
- **하지 않은 것**: 실제 Supabase(PostgREST·Auth)와 브라우저로 화면을 끝까지 눌러 보는 E2E — 운영 DB에 26번을 실행하지 않았기 때문. Preview 환경에서 §11 체크리스트로 확인이 필요하다.

## 11. 남은 일 · 미해결

- [ ] **Preview DB에서 26번 실행 + 화면 점검**: 가입(지기 탭/여행자 탭), 지기 지원하기→심사→승인 알림, 모드 전환(데스크톱·모바일 탭바), 반려 사유 표시·재신청 미리 채우기, 정지·복구·회수, 같은 계정의 여행자 예약/지기 예약 화면 자동 이동, 메시지 목록 분리.
- [ ] **확인 목록 정리**: `jigi_migration_review`의 회원을 운영 정책에 따라 복구/회수.
- [ ] **약관 재동의 여부**: 이용약관 가입·역할 조항 문구를 새 구조에 맞게 고쳤지만 `src/config/legal.ts`의 시행일은 바꾸지 않았다. 중요한 변경으로 보고 재동의를 받을지(시행일 변경 → 다음 접속 때 `/account/consent`) 법률 검토와 함께 결정.
- [ ] 한국인 여행자 화면 언어: 여행자 화면은 영어뿐이다. 한국어 여행자 화면이 필요하면 별도 작업(i18n 도입 범위 결정).
- [ ] 헤더 채팅 배지는 여행자·지기 양쪽의 안 읽은 메시지를 합쳐 센다 (목록은 쪽별로 나뉨).
- [ ] 정지 시 확정된 만남은 자동 취소하지 않는다 — 관리자가 `/admin/bookings`에서 처리 (정지 결과 화면에 남은 건수 표시).
- [ ] 다음 정리 마이그레이션: 예전 `profiles.role`·`profiles.locale` 칸, `complete_onboarding` 8칸 호환 함수, 채팅 경고 문구의 role 사용을 지운다 (새 코드가 안정된 뒤).
- [ ] 회원 스스로 지기 활동을 끝내는 기능(자가 종료)은 만들지 않았다 — 지금은 운영팀 문의 → 관리자 [권한 회수].
