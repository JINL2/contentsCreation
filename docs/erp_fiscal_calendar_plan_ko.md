# Storebase Fiscal Calendar 무결성 플랜

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-23  
> 상태: 운영 DB 읽기 전용 조사 완료, 변경 미적용

## 1. 결론

새 fiscal calendar 시스템을 처음부터 만들 필요는 없다. 현재 구조의
`fiscal_years -> fiscal_periods` 관계와 회사 생성 trigger를 유지하되,
다음 네 가지를 보강하는 것이 가장 안전하다.

1. 기존의 “12개 달력월” 정책을 우연한 하드코딩이 아니라 명시적 V1 계약으로
   만든다.
2. 회사 생성연도만 만드는 구조를 현재연도+익년 사전 준비 구조로 확장한다.
3. 중복·역전 날짜·회사/연도 및 기간 겹침을 DB가 예방한다.
4. writer는 기간을 생성하지 않고 회사+확정 회계일의 정확히 한 기간만
   조회한다.

이는 DRY, SRP, SSOT를 지키면서 향후 비달력 회계연도나 4-4-5 calendar를
추가할 수 있는 seam을 남긴다.

## 2. 현재 구조와 실측

### 현재 객체

```mermaid
flowchart TD
    A["companies INSERT"] --> B["auto_create_fiscal_year trigger"]
    B --> C["create_fiscal_year_for_new_company"]
    C --> D["fiscal_years<br/>생성연도 1개"]
    C --> E["create_fiscal_periods_for_year"]
    E --> F["fiscal_periods<br/>1월~12월 12개"]
```

- `auto_create_fiscal_year`는 `companies`의 AFTER INSERT trigger다.
- `create_fiscal_year_for_new_company()`는 `NEW.created_at`의 연도를 골라
  1월 1일~12월 31일 fiscal year 하나를 만든다.
- `create_fiscal_periods_for_year(...)`는 그 연도의 12개 달력월을 만든다.
- 다음 연도를 생성하는 함수나 cron은 없다.
- 두 calendar 테이블 자체에는 non-internal trigger가 없다.

### 현재 데이터 품질

| 항목 | 결과 |
|---|---:|
| fiscal years | 353 |
| fiscal periods | 4,236 |
| fiscal year당 period 수 | 353개 모두 12 |
| 중복 `(company_id, year)` | 0 |
| 같은 fiscal year의 중복 period name/start | 0 |
| start > end | 0 |
| fiscal year 범위 밖 period | 0 |
| 같은 fiscal year 내 gap/overlap | 0 |

기존 데이터는 새 예방 제약을 설계할 수 있을 만큼 깨끗하다. 문제는 레코드의
형태가 아니라 연도 rollover가 없어서 calendar coverage가 끊긴 것이다.

### 현재 coverage

- 활성 전표가 있는 실제 회사 9개 중 조사일 `2026-07-23`을 포괄하는 회사는
  4개다.
- 2026년 실제 회사 전표 33,967건 중 자기 회사 기간 후보가 있는 것은
  132건이다.
- 활성·확정 전체 전표 41,842건 중 자기 회사 후보가 정확히 하나인 것은
  7,117건이고, 34,725건은 후보가 없다.

### 현재 제약과 권한

현재 존재하는 구조 제약은 PK와 FK뿐이다.

- `fiscal_years`: PK, `company_id -> companies` FK
- `fiscal_periods`: PK, `fiscal_year_id -> fiscal_years ON DELETE CASCADE` FK

다음은 없다.

- `(company_id, year)` UNIQUE;
- `start_date <= end_date` CHECK;
- 같은 회사 fiscal year의 날짜 겹침 방지;
- 같은 fiscal year period의 중복/겹침 방지;
- period가 fiscal year 안에 있다는 예방 제약.

두 생성 함수는 `authenticated`와 `service_role`에 EXECUTE가 있다.
`create_fiscal_periods_for_year`는 SECURITY INVOKER이므로 authenticated는
table INSERT 권한이 없어 직접 호출해도 실패한다. 그러나 실패하는 public
함수를 노출하는 것은 명확한 계약이 아니며, 최종적으로 private owner-only
helper로 옮겨야 한다. `service_role`은 두 calendar table에
INSERT/UPDATE/DELETE가 모두 가능하므로 writer 이관 후 최소화 대상이다.

## 3. 문제 -> 왜 문제인지 -> 해결방안

### 문제 1 — 생성연도만 있고 annual rollover가 없음

#### 왜 문제인지

회사 onboarding은 한 번만 발생한다. 회사가 다음 연도로 넘어가도 trigger는
다시 실행되지 않는다. 그래서 새 연도 전표가 다른 회사 기간을 선택하거나
NULL 기간으로 저장된다.

#### 해결방안

idempotent한 `provision_company_fiscal_year(company_id, target_year)`를
calendar 생성의 단일 command로 둔다.

- 회사 onboarding: 현재연도와 익년을 provision
- annual rollover: 모든 활성 회사의 익년을 미리 provision
- 운영 backfill: 승인된 회사/연도만 동일 command로 provision

cron은 생성 command를 호출하는 스케줄러일 뿐, calendar 규칙을 소유하지
않는다. 예를 들어 매년 10월에 다음 연도를 준비하고 월 1회 coverage를
재확인한다. exact schedule은 운영팀과 확정한다.

### 문제 2 — 12개 달력월이 함수 내부에 암묵적으로 고정됨

#### 왜 문제인지

현재는 모든 데이터가 1월~12월, 12개 기간이다. 그러나 함수명과 schema는
비달력 회계연도도 지원하는 것처럼 보이며 실제 규칙은 코드 안에 숨어 있다.
향후 4-4-5, 비달력 회계연도, 13번째 조정기간을 추가하면 기존 함수를
무리하게 확장하게 된다.

#### 해결방안

V1의 지원 범위를 `CALENDAR_MONTHLY_12`로 명시한다. 지금 당장 범용 policy
table을 만들지는 않는다. 두 번째 variant가 실제로 필요할 때 다음 객체를
추가한다.

```text
FiscalCalendarPolicy
  variant_code
  fiscal_year_start_rule
  period_pattern
  timezone_policy
  version
```

생성 command는 strategy 결과인 period plan을 검증한 후 저장한다. 이렇게
하면 현재 단순성을 유지하면서 variant 확장 지점을 확보한다.

### 문제 3 — `IF NOT EXISTS`만 있고 DB 중복 제약이 없음

#### 왜 문제인지

동시 실행에서는 두 transaction이 모두 “없음”을 보고 중복 fiscal year를
만들 수 있다. period 생성 함수 재호출도 12개를 다시 삽입한다.

#### 해결방안

preflight가 계속 0인 것을 확인한 뒤 additive constraint를 단계적으로
추가한다.

- UNIQUE `(company_id, year)`
- UNIQUE `(fiscal_year_id, name)`
- UNIQUE `(fiscal_year_id, start_date)`
- CHECK `fiscal_years.start_date <= end_date`
- CHECK `fiscal_periods.start_date <= end_date`

같은 회사 fiscal year의 날짜 겹침과 같은 fiscal year period의 날짜 겹침은
exclusion constraint 또는 deferred constraint trigger로 예방한다. period가
부모 fiscal year 범위 안에 있는지도 deferred constraint trigger로 확인한다.

generator는 `ON CONFLICT`와 결과 검증을 사용해 같은 command 재시도가 같은
calendar를 반환하도록 한다.

### 문제 4 — calendar date와 UTC timestamp가 중복됨

#### 왜 문제인지

두 테이블 모두 `start_date/end_date`와 `start_date_utc/end_date_utc`가 있다.
그러나 UTC 컬럼은 fiscal year 353건과 period 4,236건 모두 NULL이고,
이를 읽는 DB 함수도 0개다.

회계기간 경계는 timestamp 사건이 아니라 회사가 승인한 회계 날짜다.
동일한 사실을 DATE와 UTC timestamp에 동시에 저장하면 어떤 값이 SSOT인지
불분명해지고 timezone 변환으로 날짜가 달라질 수 있다.

#### 해결방안

- `start_date/end_date`를 fiscal calendar SSOT로 선언한다.
- UTC 경계 컬럼은 backfill하지 않는다.
- 앱/Edge/BI의 외부 참조를 확인한 뒤 별도 contract release에서 제거한다.
- 실제 전기 timestamp를 accounting date로 바꾸는 정책은 PostingCommand
  adapter가 소유한다. period table이 사용자 timezone timestamp를 소유하지
  않는다.

### 문제 5 — 기간 상태와 기간 날짜가 섞일 위험

#### 왜 문제인지

`fiscal_periods`에는 open/closing/closed 상태가 없다. 날짜가 존재한다는
것과 전기 가능하다는 것은 다른 사실이다.

#### 해결방안

`FiscalPeriod`는 날짜 범위만 소유하고, `PeriodControl`은 lifecycle과 권한을
소유한다.

```text
FiscalPeriod: 어느 회계일이 어느 기간인가
PeriodControl: 그 기간에 지금 전기/취소/수정할 수 있는가
```

writer는 `resolve_company_period` 후 `authorize_period_mutation`을 순서대로
호출한다. 이는 SRP이며, `journal_type`을 기간 잠금으로 오용하지 않게 한다.

## 4. 목표 객체와 책임

| 객체/함수 | 책임 |
|---|---|
| `FiscalYear` | 한 회사의 승인된 회계연도 범위 |
| `FiscalPeriod` | fiscal year 내부의 겹치지 않는 날짜 구간 |
| `FiscalCalendarPolicy` | period plan 생성 규칙; 두 번째 variant 때 도입 |
| `provision_company_fiscal_year` | 한 회사/연도를 멱등 생성 |
| `verify_fiscal_calendar_plan` | gap, overlap, bounds, count 검증 |
| `resolve_company_period_v2` | 회사+회계일의 정확히 한 기간 반환 |
| `PeriodControl` | open/closed/reopened 상태와 승인/audit |
| onboarding orchestrator | 현재연도+익년 provision 요청 |
| rollover cron | 익년 provision command 실행과 coverage 경보 |

`create_fiscal_periods_for_year`의 월 계산 로직은 V1 strategy로 재사용할 수
있다. public 함수가 직접 저장하는 현재 계약은 private generator/persister로
분해한다.

## 5. 릴리스 순서

### Calendar 0 — Observe

- 현재 함수/trigger/ACL hash 저장
- 중복, gap, overlap, bounds, coverage check를 registry에 disabled 추가
- 모든 활성 회사의 current+next-year coverage 보고

Gate: query 오류 0, 기존 구조 위반 0, coverage 부족 회사 목록 승인.

### Calendar 1 — Prevention expand

- UNIQUE/CHECK를 NOT VALID 또는 안전한 순서로 추가
- overlap/bounds deferred constraint 추가
- 기존 generator 옆에 owner-only idempotent provision helper 추가
- 기존 trigger와 writer 경로는 아직 바꾸지 않음

Gate: 동시 20회 provision에도 fiscal year 1개, period 12개.

### Calendar 2 — Provision missing coverage

- V1 calendar-year 정책을 사용하는 회사만 명시적으로 승인
- 현재/익년이 없는 회사에 idempotent provision 실행
- 생성 전후 schema/data snapshot과 rollback 대상 ID 저장

Gate: 모든 허용 회사/회계일에 정확히 한 후보, 신규 overlap/gap 0.

### Calendar 3 — Onboarding and rollover

- company trigger가 새 private provision command를 호출하도록 adapter 교체
- onboarding에서 현재연도+익년 준비
- annual rollover cron 추가
- coverage monitoring과 alert 연결

Gate: 새 회사 생성, 연말 재실행, cron 동시 실행이 모두 멱등.

### Calendar 4 — Writer switch

- canonical writer와 mirror가 `resolve_company_period_v2` 사용
- date-only global `ORDER BY ... LIMIT 1` 제거
- missing/ambiguous/closed period는 fail closed

Gate: 신규 cross-company period 0, missing-period 업무 중단 0.

### Calendar 5 — Contract

- public legacy generator 호출 telemetry 0 확인
- authenticated/service_role의 불필요한 EXECUTE와 table DML 제거
- 외부 참조 0 확인 후 unused UTC boundary columns 제거

Gate: 승인된 onboarding/rollover만 calendar를 변경할 수 있음.

## 6. 검증방안

### 구조 검증

- 회사/연도 중복 0
- fiscal year/period `start <= end`
- 한 회사 fiscal year끼리 겹침 0
- period가 parent fiscal year 밖으로 나감 0
- 같은 fiscal year period gap/overlap 0
- V1 fiscal year는 정확히 12개 period

### 멱등성과 동시성

- 같은 company/year 순차 2회
- 같은 company/year 동시 20회
- trigger와 rollover cron 동시 실행
- timeout 후 재시도
- 일부 period INSERT 직후 강제 실패 및 전체 rollback

### 시간 경계

- 12월 31일/1월 1일
- 윤년 2월 29일
- UTC 자정과 회사 local date가 다른 입력
- backdate 허용 최소일과 future-date 최대일

### 보안

- anon/authenticated 직접 provision 실패
- service role의 임의 table DML은 최종 단계에서 실패
- 승인된 onboarding/rollover identity만 성공
- 다른 회사의 fiscal year ID에 period 주입 실패

### 회계 회귀

- period_id 교정은 debit/credit/account/store/currency를 바꾸지 않음
- 기간별 TB/BS/P&L 변화는 사전 impact report와 일치
- 닫힌 기간의 이력 교정은 별도 승인과 audit mapping을 가짐

## 7. TODO

- [x] live fiscal schema, functions, trigger, ACL 조사
- [x] 353 fiscal years/4,236 periods 구조 품질 baseline 확보
- [x] 2026 coverage 부족과 원인 확인
- [x] DATE를 calendar SSOT로 결정할 근거 확보
- [ ] V1을 `CALENDAR_MONTHLY_12`로 제한한다는 제품/회계 승인
- [ ] 실제 회사 5개의 2026 calendar provision 승인
- [ ] current+next-year coverage read-only gate를 integrity registry에 추가
- [ ] idempotent private provision helper 초안
- [ ] UNIQUE/CHECK/overlap/bounds 예방 제약 초안과 rollback
- [ ] company onboarding adapter 전환안
- [ ] annual rollover cron schedule, owner, alert 정책
- [ ] accounting timestamp -> accounting date 정책 확정
- [ ] 과거 period_id 교정 impact 및 rollback mapping
- [ ] 외부 앱/Edge/BI의 UTC boundary column 참조 조사

## 8. 승인 결정

구현 전에 다음 세 가지가 명시적으로 승인되어야 한다.

1. 현재 제품은 V1에서 1월~12월, 월별 12기간만 지원하는가?
2. accounting date는 UTC date인가, 회사 timezone date인가, 사용자가 명시한
   document date인가?
3. 실제 회사 5개의 누락된 2026 calendar를 생성해도 되는가?

이 결정 없이 writer를 새 resolver로 전환하거나 2026 기간을 일괄 생성하면
안 된다.

