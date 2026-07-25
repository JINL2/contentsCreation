# ERP Journal NormalizedPostingCommand / Hash v1 플랜

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-24  
> 상태: 운영 catalog·함수·aggregate 읽기 전용 감사, 변경 미적용  
> 목적: 모든 writer가 동일한 입력 의미·반올림·분류·멱등성 계약을 사용

## 1. 결론

hash는 하나가 아니라 두 개여야 한다.

```text
InputHash
  동일 identity의 요청 payload가 정말 같은가?
  idempotency conflict 판정에 사용

ExecutionPlanHash
  당시 어떤 기간·분류·통화정책·domain effect로 실행했는가?
  shadow/audit/reconciliation에 사용
```

기간, event catalog, 통화정책이 변경된 후 같은 과거 request를 retry해도
기존 결과를 반환해야 한다. 따라서 현재 정책으로 다시 계산한
`ExecutionPlanHash`가 달라졌다는 이유로 과거 retry를 conflict 처리하면 안
된다.

`InputHash`가 같으면 기존 committed result를 반환하고,
`InputHash`가 다르면 `IDEMPOTENCY_PAYLOAD_CONFLICT`다. 과거 claim의
`ExecutionPlanHash`는 변경하지 않는다.

## 2. 운영 근거

| 항목 | 확인 결과 |
|---|---:|
| `_journal_write_core`의 `p_base_amount` 본문 사용 | 0회 |
| 실제 header `base_amount` | line debit 합계 |
| exchange rate가 1이 아닌 journal | 0 |
| currency precision/scale 정책 컬럼 | 0 |
| active VND journal | 41,603 |
| active VND line | 83,243 |
| 소수 금액 VND line | 6,630 |
| active USD journal | 66 |
| 소수 금액 USD line | 22 |
| line 최대 저장 scale | 2 |
| active ERP event mapping | 29 |
| active journal currency NULL | 176 |
| company base와 다른 non-NULL journal currency | 4 |
| base currency NULL이면서 active journal이 있는 회사 | 4 |

현재 writer는 회사의 base currency를 선택하고 `exchange_rate=1`을 저장한다.
라인에는 unconstrained `numeric`을 사용한다. VND에도 소수 금액이 있으므로
ISO cash minor unit만으로 기존 금액을 반올림하면 회계 결과가 바뀐다.

또한 현재 core에는 다음과 같은 time-dependent default가 있다.

- debt `issue_date` 누락 시 `CURRENT_DATE`
- domain `created_at`에 `NOW()`
- prepaid timezone 누락 시 `Asia/Ho_Chi_Minh`
- period 선택 시 회사 조건 없는 date-only `LIMIT 1`

같은 입력이 실행 시각·DB 상태에 따라 다른 결과를 만들 수 있으므로, hash
전에 server가 결정값을 확정해야 한다.

## 3. 문제 → 왜 문제인지 → 해결 → 검증 → TODO

### 문제 1 — Input과 실행계획을 하나의 payload hash로 비교

#### 왜 문제인지

같은 request라도 다음 값은 시간이 지나면 바뀔 수 있다.

- 회계일에 대응하는 fiscal period
- event catalog가 결정하는 detail type
- 회사별 ledger rounding policy
- domain effect contract version

이를 idempotency hash에 직접 섞으면 정책 변경 후 정상 retry가 conflict가
된다.

#### 해결

```text
PostingClaim
  input_hash_version
  input_hash
  plan_hash_version
  execution_plan_hash
```

- `InputHash`: caller가 보낸 업무 의도와 server-derived actor만 포함
- `ExecutionPlanHash`: resolved period/classification/currency/effects 포함
- replay conflict는 InputHash로만 판정
- plan hash 차이는 신규 request의 shadow 비교와 감사에 사용

#### 검증

- 동일 입력 + catalog version 변경 → 기존 결과 replay
- 동일 key + 금액/계정/날짜/설명 변경 → conflict
- 신규 key + 새 catalog version → 새 plan version으로 실행
- 과거 claim의 plan hash 불변

#### TODO

- [ ] PostingClaim draft를 dual-hash 구조로 수정
- [ ] input/plan version lifecycle 승인
- [ ] 과거 version normalizer 유지기간 승인

### 문제 2 — 통화 정밀도 SSOT가 없음

#### 왜 문제인지

`currency_types`에는 소수 자릿수 정책이 없다. ISO minor unit은 현금 결제
단위이지 원가배부·환산·감가상각 계산 정밀도와 같지 않다. 현재 VND line도
최대 scale 2이며 6,630개가 소수다.

#### 해결

다음 둘을 분리한다.

```text
CompanyCurrencyAccountingPolicy
  company_id
  currency_id
  policy_version
  ledger_scale
  settlement_scale
  exchange_rate_scale
  rounding_mode
  effective_from / effective_to
```

- `ledger_scale`: 원장·배부 계산 정밀도
- `settlement_scale`: 현금/지급 결제 정밀도
- `exchange_rate_scale`: 환율 정밀도
- `rounding_mode`: half_up 등 명시값

기존 데이터를 보고 기본값을 추측해 바로 강제하지 않는다. 회사·통화별 승인
policy가 없는 경우 신규 strict writer는 fail-closed한다.

기존 통화 NULL 176건과 non-NULL mismatch 4건은 신규 writer policy 설치와
같은 배포에서 수정하지 않는다. 신규 오류 예방 cohort와 역사 교정 cohort를
분리하고, 과거 전표는 원거래 통화 증빙이 확인된 경우에만 회계 승인으로
교정한다.

#### 검증

- 기존 VND/USD golden command의 금액 지문 동일
- `1`, `1.0`, `1.00`은 정책과 무관한 exact numeric 정규화 후 같은 InputHash
- 승인 scale을 초과한 입력은 ExecutionPlan 단계에서 명시 오류 또는 승인 rounding
- line debit 합계, credit 합계, header base amount가 같은 scale
- settlement rounding delta는 지정 계정과 명시적 line으로만 기록

#### TODO

- [ ] company/currency별 현재 사용 scale 보고서
- [ ] ledger/settlement/exchange policy 회계 승인
- [ ] policy version table additive draft
- [ ] VND 소수 6,630 line의 발생 workflow 분류
- [ ] currency NULL 176건과 mismatch 4건의 원거래 통화 증빙 확인

### 문제 3 — Legacy JSON shape와 server default가 hash 전에 남아 있음

#### 왜 문제인지

현재 line payload는 flat key와 nested block이 혼재한다.

```text
flat:
  account_id, debit, credit, description, fixed_asset_id, prepaid_rent_id

nested:
  cash, debt, fix_asset, prepaid_rent
```

`fix_asset`은 오탈자가 공개 계약처럼 남았고, `''`, `'null'`, JSON null이
모두 사용된다. debt issue date가 없으면 실행일 `CURRENT_DATE`가 사용된다.
원본 JSON text를 hash하면 같은 의미가 다른 hash가 된다.

#### 해결

legacy adapter와 canonical object를 분리한다.

```text
LegacyPayload
  -> parse/normalize/resolve
  -> NormalizedPostingCommandV1
  -> InputHash + ExecutionPlan
```

규칙:

- `''`, `'null'`, JSON null을 canonical null로 통합
- UUID는 lowercase canonical text
- timestamp는 UTC microsecond 고정 문자열
- date는 ISO `YYYY-MM-DD`
- InputHash numeric은 값 자체를 바꾸지 않고 trailing zero만 제거
- 승인 policy scale의 `round`는 ExecutionPlan에만 적용
- description은 저장되는 정확한 text를 포함하고 임의 trim하지 않음
- `fix_asset`은 adapter에서 `fixed_asset_effect`로 변경
- debt issue date, prepaid timezone 등 default를 hash 전에 명시값으로 resolve
- server-generated journal/line/domain UUID와 created-at clock은 InputHash 제외
- 업무 결과를 바꾸는 account/dimension/date/amount는 모두 포함

#### 검증

- null sentinel permutation hash 동일
- UUID 대소문자 차이 hash 동일
- UTC offset이 다른 같은 instant hash 동일
- numeric 표기만 다른 값 hash 동일
- omitted issue date를 다른 날짜에 실행해도 resolved input 동일
- unknown legacy key는 무시하지 않고 오류 또는 versioned allowlist 처리

#### TODO

- [ ] legacy adapter key allowlist
- [ ] time-dependent default 전수 제거
- [ ] hash v1 golden vectors

### 문제 4 — 하나의 업무 operation이 여러 journal을 만듦

#### 왜 문제인지

invoice는 sale/COGS/emergency journal을, payroll·closing·mirror는 여러 회사와
store의 journal을 만들 수 있다. journal 하나만 hash하면 operation 전체의
exactly-once를 표현하지 못한다.

#### 해결

```text
NormalizedPostingInputV1
  stable business intent
  requested lines/effects
  request/source identity

Planner
  -> ExecutionPlanV1
     normalized_journals[]
       result_role / ordinal
       company/store/date
       classification
       lines[]
       domain_effects[]
```

root claim은 operation 하나를 소유하고 결과 journal은
`result_role + ordinal`로 연결한다.

#### 검증

- invoice retry가 sale만 재작성하지 않음
- payroll 일부 store journal 실패 시 전체 rollback
- mirror pair 중 한 회사 실패 시 양쪽 rollback
- result role/ordinal 중복 0

#### TODO

- [ ] workflow별 result role registry
- [ ] invoice/payroll/closing/mirror group golden vectors

## 4. Canonical object v1

```text
NormalizedPostingCommandV1
  schema_version: 1
  operation_kind
  actor
    mode: user | system
    principal
    actor_id?
  identity
    request_scope?
    request_id?
    source_namespace?
    source_id?
  input
    company_id
    store_id
    accounting_instant_utc
    accounting_date
    description
    counterparty_id?
    invoice_id?
    employee_salary_record_id?
    requested_cash_location_id?
    requested_mirror_cash_location_id?
    template_id/version?
    lines[]
    workflow_specific_intent?
```

```text
ExecutionPlanV1
  input_hash
  operation_contract_version
  identity_namespace_contract_versions[]
  resolved_period_id
  resolved_currency_policy_id/version
  ledger_scale / settlement_scale / rounding_mode
  resolved_erp_event_kind
  resolved_journal_detail_type
  classification_source
  normalized_journals[]
    result_role
    result_ordinal
    company_id
    store_id
    accounting_instant_utc
    currency_id
    normalized_lines[]
  domain_effect_plan[]
  mirror_plan?
```

Release 2B의 `normalize_posting_input_v1`은 기존 단일-journal RPC를 위한
compatibility adapter다. invoice/payroll/closing/mirror처럼 여러 journal을
만드는 workflow는 이 함수를 업무 오케스트레이터로 재사용하지 않고,
각자의 versioned adapter가 같은 상위 canonical 계약을 만든 뒤 공통 planner와
persister를 사용한다.

`journal_type`, generated UUID, `created_at`, AI description, recent template는
canonical input에 포함하지 않는다. 사용자가 입력해 실제 저장되는
`description`은 포함한다.

## 5. Line canonicalization

canonical line:

```text
account_id
debit
credit
description?
store_id
counterparty_id?
cash_location_id?
fixed_asset_id?
debt_id?
prepaid_id?
employee_salary_record_id?
inventory_impairment_id?
requested_effect?
```

현재 journal line에는 ordinal이 없으므로 line 순서는 회계 의미가 아니다.
각 line을 canonical JSON으로 만든 뒤 그 fingerprint 순으로 정렬한다.
완전히 같은 duplicate line은 제거하지 않고 multiplicity를 보존한다.

향후 line order가 보고·업무 의미를 갖게 되면 `line_role + ordinal`을 명시
필드로 추가하고 schema/hash version을 올린다.

## 6. Identity namespace 초안

namespace는 client가 자유 문자열로 정하지 않는다. 승인 registry와 trusted
adapter가 결정한다.

| workflow | request key | source key | result group |
|---|---|---|---|
| invoice v8 | `rpc:inventory.invoice.create:v8` + client request | `inventory:invoice:post:v1` + invoice ID | sale/cogs/emergency |
| inventory count submit | optional request | `inventory:counting-session:settle:v1` + session ID | gain/loss |
| inventory rollback | optional request | `inventory:counting-session:rollback:v1` + session ID | gain/loss |
| cost layer | caller request 권장 | allowlisted source type + source ID | normal/emergency |
| inventory import | 신규 request ID | 신규 import batch ID | import journal |
| refund | 신규 request ID | 신규 refund batch ID | refund/cogs |
| impairment | 신규 request ID | impairment occurrence ID | impairment/emergency |
| draft confirm | optional request | `journal:draft:confirm:v1` + draft ID | confirmed |
| template execution | 필수 request ID | 없음 | created |
| past expense | client request | expense occurrence ID 권장 | accrual/payment |
| deferred creation | client request | deferred occurrence ID | initial |
| unearned revenue | 신규 request ID | receipt occurrence ID | receipt |
| payroll accrual | 필수 request ID | payroll posting group ID | store roles |
| payroll payment | 필수 request ID | payroll payment run ID | funding/store roles |
| amortization/depreciation | cron run ID | schedule occurrence ID | occurrence |
| impairment/disposal | request ID | asset event occurrence ID | asset event |
| opening | request ID | opening staging version ID | opening roles |
| closing | close-run request | CloseRun ID | company roles |
| mirror | parent request | PostingPair ID | source/mirror roles |

`event_kind`, arbitrary description, current date, first generated cost-ledger row는
단독 request identity로 사용하지 않는다.

## 7. Hash 생성 규칙

1. hash는 DB server만 계산한다.
2. versioned adapter가 legacy payload를 canonical object로 바꾼다.
3. JSON object key는 고정되고 arrays는 의미 규칙으로 정렬한다.
4. InputHash numeric은 `trim_scale`로 표기만 정규화하고 값은 바꾸지 않는다.
5. ExecutionPlan numeric은 승인 policy scale과 rounding mode를 적용한다.
6. SHA-256은 canonical JSONB text의 UTF-8 bytes에 적용한다.
7. `input_hash_version`과 `plan_hash_version`을 각각 저장한다.
8. hash 원문 payload는 claim table에 저장하지 않는다.

클라이언트가 계산한 hash를 신뢰하지 않는다.

## 8. Release 순서

| 단계 | 작업 | Gate |
|---|---|---|
| H0 Evidence | current writer/scale/default/keys 동결 | fingerprint 확보 |
| H1 Policy | currency·actor·namespace 정책 승인 | 미결정값 0 |
| H2 Adapter | legacy → canonical pure adapter | golden vectors PASS |
| H3 Dual hash | input/plan hash shadow 계산 | unexplained drift 0 |
| H4 Claim | claim에 dual hash 저장 | retry/conflict PASS |
| H5 Group | multi-journal result roles 연결 | partial group 0 |
| H6 Cohort | caller 순차 이관 | cohort coverage 100% |
| H7 Enforce | unknown key/default/direct writer 차단 | bypass 0 |
| H8 Cleanup | dead parameter/legacy shape 제거 | runtime 참조 0 |

## 9. 즉시 중단 조건

- 같은 identity + 다른 InputHash가 기존 결과를 반환
- 같은 identity + 같은 InputHash가 새 journal을 생성
- 정책 변경 뒤 과거 정상 retry가 conflict
- VND/USD 기존 회계 지문 변화
- line permutation으로 hash가 변함
- duplicate line multiplicity가 사라짐
- time-dependent default가 hash 이후 실행됨
- journal group 일부만 commit

## 10. TODO

- [x] writer header/line 입력·저장 mapping 감사
- [x] `p_base_amount` dead parameter 확인
- [x] currency precision SSOT 부재 확인
- [x] 통화별 현재 line scale baseline 확인
- [x] active event catalog 29개 확인
- [x] workflow identity 성숙도 조사
- [x] PostingClaim dual-hash draft 반영
- [x] canonical-command read-only preflight 10/10 운영 실행
- [x] currency accounting policy additive draft 설계
- [x] namespace/result-role registry additive draft 설계
- [ ] currency policy와 namespace/result-role seed 회계·운영 승인
- [x] canonical adapter SQL 초안
- [x] hash v1 synthetic golden vector 6/6 운영 read-only 실행
- [ ] disposable clone C01–C16 실행

읽기 전용 검증:
`erp_journal_normalized_command_preflight_readonly.sql`

synthetic golden vectors:
`erp_journal_hash_v1_golden_vectors_readonly.sql`

운영 미적용 registry 초안:
`erp_journal_release2b_policy_registry_draft.sql`

운영 미적용 legacy compatibility adapter 초안:
`erp_journal_release2b_canonical_adapter_draft.sql`
