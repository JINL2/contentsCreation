# Release 2 — Canonical Writer 분해 및 안전 전환 설계

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-23  
> 상태: 운영 DB 읽기 전용 조사 완료, 변경 미적용

## 1. 결론

`public.insert_journal_with_everything_utc`를 유일한 공개 전기 진입점으로 두는
방향은 맞다. 그러나 현재 이 함수는 회사 접근만 확인한 뒤 약 460줄의
`private._journal_write_core`에 모든 책임을 넘긴다. 코어는 기간 선택, 라인
검증, 헤더/라인 저장, 채권·채무, 고정자산, 선급비용, 상대회사 mirror,
최근 템플릿 생성까지 동시에 수행한다.

따라서 목표는 “거대한 함수 하나”가 아니라 다음 두 가지를 동시에 만족하는
구조다.

1. 외부에서는 하나의 Posting Command Boundary만 보인다.
2. 내부에서는 권한, 정규화, 기간, 분류, 검증, 저장, 보조원장을 SRP
   컴포넌트로 분리한다.

현재 운영 데이터에서 회사가 다른 회계기간 참조가 대량 확인되었으므로,
Release 2의 첫 단계는 리팩터링이 아니라 신규 오류 확산 차단이다.

## 2. 현재 실행 구조

```mermaid
flowchart TD
    A["앱 / 업무 함수 / cron"] --> B["insert_journal_with_everything_utc<br/>15개 인자 호환 RPC"]
    B --> C["verify_company_access"]
    B --> D["_journal_write_core<br/>약 460줄"]
    E["insert_journal_system"] --> D
    F["급여 함수"] --> D
    G["기초잔액 함수"] --> D
    D --> H["기간 선택"]
    D --> I["라인·차원·균형 검증"]
    D --> J["journal_entries / journal_lines"]
    D --> K["debts / fixed assets / prepaid"]
    D --> L["counterparty mirror"]
    D --> M["recent template"]
    J --> N["라인 INSERT별 분류·flow·audit trigger"]
```

공개 wrapper와 코어는 모두 `SECURITY DEFINER`다. wrapper는
`verify_company_access(p_company_id)`만 수행한다. 이 검증은 현재
`auth.uid()`가 회사 역할을 갖는지만 확인하며, 입력된 `p_created_by`가
실제 세션 사용자와 같은지는 확인하지 않는다.

`_journal_write_core`는 기본 ACL 때문에 `PUBLIC`, `anon`, `authenticated`,
`service_role`에 효과적 EXECUTE가 있다. 현재 `private` schema USAGE가
일반 역할에는 없어 직접 실행은 막히지만 `service_role`은 직접 실행할 수
있다. schema 권한이 바뀌면 일반 역할에도 우회가 열릴 수 있으므로 최종적으로
명시적 revoke가 필요하다. 단, 기존 system/cron 호출자를 먼저 이관해야 한다.

## 3. P0 — 회사 범위를 잃은 회계기간 선택

### 문제

현재 코어와 counterparty mirror는 다음 의미의 쿼리로 기간을 선택한다.

```sql
SELECT fp.period_id
FROM public.fiscal_periods fp
WHERE fp.start_date <= p_entry_date_utc::date
  AND fp.end_date >= p_entry_date_utc::date
ORDER BY fp.start_date DESC
LIMIT 1;
```

`fiscal_periods`에는 `company_id`가 없고 `fiscal_years.company_id`를 통해
회사에 속한다. 그런데 현재 선택기는 `fiscal_years`를 조인하지 않는다.
같은 날짜를 포괄하는 다른 회사 기간들 중 하나를 선택하며, 동률을 깨는
안정적 정렬도 없다.

### 읽기 전용 실측

활성·확정 전표 기준 결과는 다음과 같다.

| 구분 | 전체 | 올바른 회사 기간 | 다른 회사 기간 | 기간 NULL | 날짜 범위 밖 |
|---|---:|---:|---:|---:|---:|
| 실제 회사 | 40,427 | 9 | 37,700 | 2,718 | 25 |
| 테스트 회사 | 1,415 | 32 | 1,339 | 44 | 0 |
| 합계 | 41,842 | 41 | 39,039 | 2,762 | 25 |

현재 선택 알고리즘을 활성 전표의 서로 다른 1,159개 회사/일자 조합에
재현한 결과는 `correct = 0`, `wrong = 1,159`, `no_period = 0`이다.

이 수치는 전표 금액 자체가 틀렸다는 뜻은 아니다. 그러나 기간별 재무제표,
마감 통제, 권한 경계, 기간 조정의 기준키가 다른 회사에 귀속되어 있어
회계 및 멀티테넌트 무결성 위반이다.

### 선행조건 — 회사별 기간 달력 coverage

회사 범위로 다시 찾으면 활성·확정 전표 41,842건 중:

| 구분 | 정확히 1개 후보 | 후보 없음 | 겹침 | 현재값 유지 | 후보로 변경 |
|---|---:|---:|---:|---:|---:|
| 실제 회사 | 6,592 | 33,835 | 0 | 9 | 6,583 |
| 테스트 회사 | 525 | 890 | 0 | 32 | 493 |
| 합계 | 7,117 | 34,725 | 0 | 41 | 7,076 |

원인은 주로 2026년 달력 coverage다.

- 2025년 실제 회사 전표 6,460건은 모두 coverage가 있다.
- 2026년 실제 회사 전표 33,967건 중 132건만 coverage가 있다.
- 활성 전표가 있는 실제 회사 9개 모두 기간 레코드는 있지만, 조사일
  `2026-07-23`을 포괄하는 회사는 4개뿐이다.
- 테스트 회사는 19개 중 18개에 기간이 있고, 조사일을 포괄하는 회사는
  3개뿐이다.

따라서 resolver를 live writer에 즉시 연결하면 현재 날짜 coverage가 없는
회사의 신규 업무가 fail closed 된다. 올바른 순서는 회사별 fiscal calendar
정책 확정 및 기간 선생성, coverage 검증, writer 전환이다. 기간이 없을 때
writer가 임의로 달력을 만들면 회계연도 정책과 전기 책임이 결합되므로
금지한다.

### 해결방안

신규 전기는 반드시 회사가 소유한 하나의 기간만 선택해야 한다.

```sql
SELECT fp.period_id
FROM public.fiscal_periods fp
JOIN public.fiscal_years fy
  ON fy.fiscal_year_id = fp.fiscal_year_id
WHERE fy.company_id = p_company_id
  AND fp.start_date <= p_entry_date_utc::date
  AND fp.end_date >= p_entry_date_utc::date;
```

결과가 정확히 1건이 아니면 다음과 같이 fail closed 한다.

- 0건: `POSTING_PERIOD_NOT_FOUND`
- 2건 이상: `POSTING_PERIOD_AMBIGUOUS`
- 닫힌 기간: `POSTING_PERIOD_CLOSED`

회사 생성 시 당해 fiscal year/period를 원자적으로 provision하고, 연말 전에
다음 회계연도를 선생성하는 별도 calendar workflow를 둔다. 달력은 단순히
1~12월을 가정하지 않고 회사의 승인된 fiscal-year template에서 생성한다.
writer는 달력을 생성하지 않고 존재와 상태만 검증한다.

기존 39,039건을 바로 일괄 UPDATE하지 않는다. 먼저 보고서와 보조원장이
현재 `period_id`를 어떻게 사용하는지 조사하고, 회사+전기일자로 계산한
후보기간을 별도 진단 결과로 만든다. 금액 지문이 변하지 않더라도 이미
마감된 보고서의 기간 귀속이 바뀌므로 회계 책임자의 승인과 감사 로그가
필요하다.

### 검증방안

- 각 회사/날짜에 해당하는 기간은 정확히 1개다.
- 저장된 기간의 fiscal year 회사와 전표 회사가 항상 같다.
- 전기일은 저장된 기간의 시작일과 종료일 사이에 있다.
- 기간이 없거나 겹치면 임의 선택하지 않고 전체 transaction이 실패한다.
- 회사 A와 B가 같은 달력을 가져도 서로의 period_id가 선택되지 않는다.
- mirror는 원전표 날짜와 동일한 회계일 및 상대회사 기간 정책을 사용한다.

### TODO

- [ ] P0 신규 전기 차단 패치를 별도 additive release로 설계
- [ ] 2026년 coverage가 없는 실제 회사 5개의 회계연도 정책 확인
- [ ] company onboarding과 annual rollover의 기간 선생성 workflow 설계
- [ ] 현재/익년 100% coverage 후에만 fail-closed writer 전환
- [ ] 기존 39,039건의 후보 기간과 변경 전/후 보고 영향 산출
- [ ] 기간 NULL 2,762건의 원인과 의도된 예외 여부 분류
- [ ] 날짜 범위 밖 25건의 timezone·수동수정·레거시 원인 확인
- [ ] 기간별 보고서, 마감, 세무 export의 `period_id` 의존성 조사
- [ ] 회계 승인 후 별도 backfill migration과 복원 매핑 작성

## 4. 나머지 핵심 문제

### 4.1 작성자 위조 가능성

사용자 모드에서 권한 증명은 `auth.uid()`인데 저장 attribution은
`p_created_by`다. 두 값의 동일성을 강제하지 않아 회사 권한이 있는 사용자가
다른 UUID를 작성자로 기록할 수 있다.

해결은 user mode에서 actor를 `auth.uid()`로 서버가 결정하고
`p_created_by`를 무시하거나 동일성 검증하는 것이다. system mode는
클라이언트 인자가 아니라 allowlist된 DB 실행 주체와 업무 종류로 승인한다.

### 4.2 멱등성 부재

`source_ref_type`과 `source_ref_id`가 있지만 부분 NULL 금지와 active
unique 제약이 없다. timeout 재시도, cron 중복, 동시 요청이 동일 전표를
두 번 만들 수 있다.

해결은 command ID와 source identity를 별도 claim 단계에서 원자적으로
확보하는 것이다. 같은 key와 같은 payload는 기존 journal을 반환하고,
같은 key와 다른 payload는 `IDEMPOTENCY_CONFLICT`로 실패한다.

### 4.3 라인 shape 검증의 빈틈

코어는 전체 차변·대변 합계는 비교하지만 다음을 명시적으로 거부하지 않는다.

- 유효 라인 1개;
- 음수 debit/credit;
- 한 라인에서 debit과 credit가 모두 양수;
- debit과 credit가 모두 0;
- 통화별 소수 정밀도 초과.

현재 활성 데이터에서 이 다섯 가지 위반은 0건이지만, 깨끗한 데이터는 예방
제약의 대체물이 아니다.

### 4.4 보조원장과 mirror 결합

코어는 라인 반복 중 채권·채무, 고정자산, 선급비용을 만들고 일부 라인을
사후 UPDATE한다. mirror는 canonical writer를 우회하고, 기간 선택 오류를
공유하며, 원전표의 첫 debt/첫 non-debt 라인만 사용한다. debt 라인이
여러 개면 코어가 같은 전체 `p_lines`를 넘겨 mirror를 반복 생성할 가능성도
있다.

mirror는 일반 line side effect가 아니라 두 회사에 걸친 별도 aggregate
workflow다. 원전표와 상대전표의 1:1 관계, 계정 mapping, 날짜, 통화, source,
재시도 정책을 명시한 뒤 독립 이관한다.

### 4.5 헤더 분류의 반복 mutation

헤더를 먼저 저장하고 line을 하나씩 넣을 때마다 AFTER trigger가
`journal_detail_type`을 다시 계산한다. 분류는 완성된 command에서 한 번
결정해 헤더 INSERT에 포함하고, 기존 trigger는 shadow compare-only를 거쳐
제거해야 한다.

## 5. 목표 내부 구조

```mermaid
flowchart TD
    A["Compatibility RPC / PostingCommand v2"] --> B["authorize_posting_actor"]
    B --> C["normalize_posting_command"]
    C --> D["resolve_company_period"]
    C --> E["resolve_posting_detail_v2"]
    C --> F["validate_normalized_lines"]
    D --> G["claim_posting_idempotency"]
    E --> G
    F --> G
    G --> H["persist_journal_aggregate"]
    H --> I["persist_debt_effects"]
    H --> J["persist_asset_effects"]
    H --> K["persist_prepaid_effects"]
    H --> L["build_recent_template"]
    H --> M["mirror workflow command"]
```

| 컴포넌트 | 단일 책임 | 부작용 |
|---|---|---|
| `authorize_posting_actor` | user/system actor와 company scope 승인 | 없음 |
| `normalize_posting_command` | 15개 wire 인자를 typed command로 변환 | 없음 |
| `resolve_company_period` | 회사+회계일의 유일한 기간 및 상태 결정 | 없음 |
| `resolve_posting_detail_v2` | event/manual/inference 우선순위 결정 | 없음 |
| `validate_normalized_lines` | line shape, 잔액, 차원, 통화 정밀도 검증 | 없음 |
| `claim_posting_idempotency` | request/source 동시성 claim | claim row |
| `persist_journal_aggregate` | 검증된 header와 lines 저장 | journal facts |
| subsidiary helpers | 승인된 extension으로 보조원장 저장 | 각 보조원장 |
| mirror workflow | 상대회사 command를 한 번 생성 | 두 번째 aggregate |
| `build_recent_template` | 저장 완료 aggregate의 템플릿 생성 | template snapshot |

`_journal_write_core`는 즉시 삭제하거나 통째로 교체하지 않는다. 기존 caller가
남아 있는 동안 compatibility adapter 역할을 유지하고, 순수 helper를 하나씩
추출한다. 최종 상태에서만 검증된 내부 command를 저장하는 persister가 된다.

## 6. 호환 PostingCommand

기존 15개 인자 RPC는 wire compatibility 때문에 유지한다. 내부에서는 다음
개념으로 정규화한다.

```text
PostingCommand
  command_id
  mode: user | system
  actor_id
  company_id
  scope: store | company
  store_id
  accounting_at_utc
  description
  event_kind
  manual_detail_type
  source: { type, id }
  lines[]
```

라인 extension은 현재 JSON key를 먼저 그대로 수용한다.

- 공통: `account_id`, `debit`, `credit`, `description`
- debt: `debt.counterparty_id`, `direction`, `category`, 이자/기일 필드
- cash: `cash.cash_location_id`
- fixed asset: 레거시 키 `fix_asset`와 `fixed_asset_id`
- prepaid: `prepaid_rent.*`와 `prepaid_rent_id`

`fix_asset` 같은 레거시 철자는 바로 제거하지 않고 adapter에서 canonical
`fixed_asset`으로 변환한다. 새 command version에서만 정식 키를 노출한다.

## 7. 의존성 순서

### Release 2A-0 — Fiscal calendar 준비

- 회사별 회계연도 시작일과 기간 생성 규칙의 SSOT를 확정한다.
- 활성 회사의 현재일, 허용 backdate 범위, 다음 회계연도 coverage를 만든다.
- onboarding과 annual rollover가 기간을 사전에 생성하게 한다.
- 상세 설계와 승인 결정은 `erp_fiscal_calendar_plan_ko.md`를 따른다.

Gate: writer가 허용하는 모든 회사/회계일에 후보가 정확히 1개다.

### Release 2A-1 — P0 기간 resolver shadow

- 회사 범위를 강제하는 순수 resolver를 추가한다.
- 현재 writer가 선택한 값과 새 resolver를 shadow 비교한다.
- 비운영 환경에서 missing/ambiguous fail-closed를 검증한다.

Gate: resolver가 cross-company period를 반환하지 않고 모든 차이를 설명한다.

### Release 2A-2 — Writer 기간 경로 전환

- canonical writer와 mirror가 새 resolver만 사용하게 한다.
- 기존 date-only `ORDER BY ... LIMIT 1` 선택기를 제거한다.
- 신규 전기에는 기간 NULL 또는 cross-company fallback을 허용하지 않는다.

Gate: 모든 신규 테스트 전표가 자기 회사 기간을 사용하고 기존 호출자의
회계 지문이 금액 기준으로 동일해야 한다.

### Release 2B — Pure validator expand

- actor, command normalization, line shape, dimension, balance, currency,
  classification helper를 추가한다.
- append-only company/currency accounting policy와 versioned identity
  namespace, operation-contract/result-role registry를 빈 additive 구조로
  먼저 추가한다.
- finalized 계약은 수정·삭제하지 않고 새 version으로 교체하며, claim은
  사용한 operation/namespace contract version을 snapshot한다.
- 승인 seed가 없는 회사·통화·operation은 strict writer에서 fail-closed한다.
- 운영 writer는 아직 바꾸지 않고 동일 입력에 대한 비교 결과만 수집한다.

Gate: 기존 정상 호출은 전부 통과하고, 알려진 잘못된 입력은 안정적 오류코드로
실패한다.

운영 미적용 초안:
`erp_journal_release2b_policy_registry_draft.sql`

### Release 2C — 멱등성 기반

- `private.posting_claims`, `posting_claim_keys`,
  `posting_claim_journals` aggregate를 additive로 추가한다.
- request key와 source key를 같은 claim에 동시에 연결한다.
- idempotency용 `InputHash`와 당시 resolved 정책 감사용
  `ExecutionPlanHash`를 분리한다.
- key를 정렬해 transaction advisory lock으로 먼저 직렬화하고,
  `(company, kind, namespace, value)` unique constraint를 최종 방어선으로 둔다.
- claim, journal aggregate, domain effects, result link, committed 전환은
  반드시 같은 transaction에서 완료한다.
- 실패 상태를 따로 남기지 않고 전체 rollback한다.
- claim은 journal soft-delete·취소와 독립적으로 보존한다.
- source가 없는 허용된 수동 전표 정책을 분리한다.
- sequential retry와 concurrent retry를 시험한다.

Gate: 같은 key+payload는 한 journal, 같은 key+다른 payload는 conflict다.

상세 설계와 실행물:

- `erp_journal_posting_request_claim_plan_ko.md`
- `erp_journal_release2c_posting_claim_draft.sql`
- `erp_journal_posting_claim_preflight_readonly.sql`
- `erp_journal_normalized_command_hash_v1_plan_ko.md`
- `erp_journal_normalized_command_preflight_readonly.sql`
- `erp_journal_release2b_policy_registry_draft.sql`
- `erp_journal_hash_v1_golden_vectors_readonly.sql`

### Release 2D — 호환 wrapper 전환

- 기존 공개 signature가 내부 typed command를 만들도록 바꾼다.
- 반환형 변경이 필요하면 기존 UUID RPC는 adapter로 유지하고 v2 결과 RPC를
  별도로 추가한다.
- actor는 서버가 결정한다.

Gate: 기존 앱/업무 함수의 계약과 회계 지문이 유지된다.

### Release 2E — 코어 SRP 추출

- header/line persister와 subsidiary helper를 함수 단위로 추출한다.
- 고정자산·선급비용의 line 사후 UPDATE를 command-time dimension으로 옮긴다.
- 모든 단계는 한 PostgreSQL transaction 안에서 실패 원자성을 유지한다.

Gate: 각 side effect 직후 강제 exception을 발생시켜 잔여 row가 0임을 증명한다.

### Release 2F — 분류 mutation 제거

- 확정 분류를 header INSERT에 한 번 기록한다.
- line trigger를 compare-only로 전환한다.
- 관찰 기간에 설명되지 않은 차이가 0이면 mutation trigger를 제거한다.

Gate: N개 라인에서도 분류 write 1회, line 순서 permutation 결과 동일.

### Release 2G — Domain effect shadow

코어에서 debt·fixed asset·prepaid·payroll effect를 바로 떼어내지 않는다.
먼저 동일한 normalized command로 신규 `EffectPlan`을 계산하되 table write는
하지 않는다.

```text
EffectPlan
  posting classification
  journal header dimensions
  normalized journal lines
  debt events[]
  fixed-asset events[]
  prepaid/deferred events[]
  payroll events[]
  mirror command?
  template snapshot?
```

기존 writer 실행 결과와 신규 plan을 다음 단위로 비교한다.

- 생성된 domain row 수와 identity
- 회사·store·계정·통화
- 원금/원가/상각기초/급여 금액
- journal line FK와 source identity
- 취소·복구 시 반대 effect
- schedule/payment occurrence

compare 결과는 운영 업무 row를 UPDATE하지 않는다. release artifact 또는
operator-only telemetry에 `workflow`, `contract_version`, `match status`,
`difference class`, payload hash만 기록하고 description·이름·business
payload는 저장하지 않는다.

Gate:

- 신규 strict-zero cohort의 설명되지 않은 effect delta = 0
- 기존 historical debt는 승인 cohort와 정확히 분리
- 같은 command의 line order를 바꿔도 EffectPlan hash 동일
- effect 하나를 강제 실패시키면 journal/domain 전체 rollback

### Release 2H — Caller cohort migration

15개 canonical caller와 우회 workflow를 한 번에 전환하지 않는다. risk와
source identity 성숙도에 따라 다음 cohort로 나눈다.

읽기 전용 readiness matrix에서 확인한 현재 상태:

| cohort | 현재 identity/lock 증거 | 이관 전 보강 |
|---|---|---|
| inventory cost/post/session | source signal 있음, 일부 row lock | durable unique claim |
| inventory invoice v8 | client request + source | request payload conflict 처리 |
| inventory import/refund | source/request 누락 경로 존재 | deterministic import/refund key |
| past expense | request + source + unique signal | 동시 retry golden |
| draft/template | request/source 누락 | draft/template version key |
| deferred creation | request + source, unique claim 미확인 | contract creation claim |
| unearned revenue | request/source 없음 | receipt source key |
| payroll | core 직접 호출, request/source 없음 | PostingGroup key |
| prepaid/depreciation | schedule unique claim 있음 | journal source identity 연결 |
| deferred schedule | claim-first 신호 없음 | journal보다 occurrence 먼저 claim |
| impairment/disposal | asset row lock 있음, request/source 없음 | asset event identity |
| opening/closing | request/source/lock 없음 | staging version / CloseRun |
| mirror | 95 retained calls, request/source/lock 없음 | pair identity + ordered locks |

따라서 실제 전환 순서는:

1. source-ready inventory cost/post/session
2. request-ready invoice·past expense
3. key를 추가한 import/refund·draft/template·unearned/deferred creation
4. payroll PostingGroup
5. prepaid/depreciation schedule
6. deferred schedule
7. fixed-asset impairment/disposal
8. opening·closing
9. cross-company mirror

각 cohort는 기존 RPC signature를 유지한 채 adapter 내부만 바꾸고, 최소 한
업무 cycle과 해당 cron window에서 shadow·회계 지문·보조원장 대사를
통과해야 다음 cohort로 진행한다.

Gate:

- cohort의 old path usage 0
- compatibility response/error contract 동일
- 신규 request/source coverage 100%
- 승인되지 않은 direct core/journal DML 0

### Release 3 이후

direct core caller와 direct writer를 업무별로 이관한다. mirror는 마지막에
가깝게 별도 workflow로 이관한다. 모든 호출자가 이동한 뒤에만 core execute,
직접 journal DML, `insert_journal_system` 권한을 줄인다.

## 8. 검증 및 rollback

각 sub-release는 다음 artifact를 남긴다.

- 적용 전 함수 정의와 MD5;
- grant와 schema USAGE snapshot;
- direct writer/caller 목록;
- 회사/기간/account/store/currency 회계 지문;
- 보조원장 reconciliation;
- cron과 업무 흐름별 golden result;
- 적용 SQL과 정확한 역순 rollback SQL.

운영 전환의 즉시 중단 조건은 다음과 같다.

- 다른 회사 기간이 신규 생성됨;
- 설명되지 않은 금액 지문 변화;
- 부분 commit 또는 orphan 보조원장;
- 같은 source의 중복 journal;
- actor/company 우회 성공;
- 월말 cron 또는 결산 workflow 실패;
- 분류 shadow 차이의 신규 운영 발생.

기존 39,039건 정리는 writer 수정과 같은 배포에 포함하지 않는다. 예방 패치와
과거 데이터 교정은 rollback 성격과 회계 승인 절차가 다르므로 독립
release로 관리한다.

## 9. Release 2 TODO

- [x] 공개 wrapper, core, 권한, caller, trigger 구조 조사
- [x] 회계기간 회사 mismatch와 selector 재현 결과 확보
- [x] 현재 line shape 위반 baseline 확보
- [x] writer SRP 경계와 sub-release 순서 설계
- [x] `resolve_company_period` additive SQL 및 read-only verification 초안
- [x] domain EffectPlan shadow와 caller cohort 순서 설계
- [x] PostingRequestClaim 다중-key 객체와 Release 2C additive draft 설계
- [x] PostingRequestClaim read-only preflight 9/9 운영 실행
- [x] InputHash/ExecutionPlanHash와 canonical command v1 경계 설계
- [x] canonical-command/hash read-only preflight 10/10 운영 실행
- [x] currency/identity/result-role policy registry additive draft
- [x] InputHash/PlanHash synthetic golden vector 6/6 실행
- [ ] fiscal calendar template/SSOT와 연도 rollover 책임 확정
- [ ] 현재일 coverage 없는 실제 회사 5개에 승인된 2026 기간 준비
- [ ] actor/user/system 결정표와 허용 DB role 확정
- [ ] source별 멱등성 key 정책표 작성
- [x] canonical hash v1 synthetic golden vector 고정
- [ ] workflow 실 payload golden vector 승인
- [ ] company/currency accounting precision policy 승인
- [ ] 15개 canonical caller의 golden payload 수집
- [ ] workflow별 EffectPlan schema와 payload hash canonicalization
- [ ] operator-only shadow telemetry retention·권한 정책
- [ ] direct core caller별 호환 요구사항 수집
- [ ] mirror 다중 debt, 계정 mapping, 날짜 정책 테스트
- [ ] 비운영 프로젝트에서 Release 2A transaction test
- [ ] disposable clone에서 Release 2C install/rollback 및 C01–C16 실행
- [ ] 기존 기간 교정 영향 보고서와 승인 절차 작성
