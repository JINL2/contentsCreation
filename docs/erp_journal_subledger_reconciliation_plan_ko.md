# ERP Journal 보조원장 Reconciliation 이관 플랜

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-24  
> 상태: 운영 DB catalog·aggregate 읽기 전용 감사 및 preflight 12/12 실행 완료, 변경 미적용  
> 범위: debt · cash · fixed asset · prepaid/deferred · inventory · payroll

## 1. 결론

GL의 차변·대변이 맞는 것과 보조원장이 맞는 것은 별개다. 현재 GL 자체의
불균형·고아 line은 0이지만, 보조원장 연결에는 다음 기존 부채가 있다.

- cash GL line 7건에 journal stock-flow가 없다.
- cash stock-flow 31개 location, 159개 전이의 running balance chain이 맞지 않는다.
- fixed asset acquisition 연결 1건의 금액 차이가 있다.
- active journal line 168건이 soft-deleted salary record를 참조한다.
- inventory GL/cost layer/cache reconciliation 차이가 광범위하다.
- debt·prepaid·payroll은 현재 column만으로 하나의 GL 비교 금액을
  결정할 수 없다.

따라서 writer를 먼저 강제하거나 FK/UNIQUE를 먼저 추가하면 정상 업무를
중단하거나 기존 오류를 영구화할 수 있다. 보조원장별 순서는:

```text
의미 계약 확정
  -> 기존 부채 cohort 동결
  -> 명백한 orphan/ownership 오류 repair
  -> 신규 write strict-zero 차단
  -> historical backfill
  -> canonical writer로 persistence 수렴
  -> direct DML/FK/UNIQUE 강화
```

## 2. 실제 보조원장 구조

| 영역 | 핵심 table | 감사 snapshot row |
|---|---|---:|
| debt | `public.debts_receivable` | 2,559 |
| debt payment | `public.debt_payments` | 0 |
| cash location | `public.cash_locations` | 749 |
| journal cash flow | `public.journal_amount_stock_flow` | 35,084 |
| legacy cash entry | `public.cash_amount_entries` | 9,105 |
| fixed asset | `public.fixed_assets` | 81 |
| asset impairment | `public.asset_impairments` | 0 |
| depreciation log | `public.depreciation_process_log` | 103 |
| prepaid | `public.prepaid_rent` | 8 |
| deferred | `public.deferred_expense` | 0 |
| inventory impairment | `public.inventory_impairments` | 4 |
| inventory cost ledger | `public.inventory_cost_ledger` | 10,480 |
| inventory cost layers | `public.inventory_cost_layers` | 5,796 |
| inventory invoice | `public.inventory_invoice` | 12,507 |
| payroll record | `public.employee_record_salary` | 189 |

### journal line dimension 사용량

| dimension | active line | distinct target | missing | inactive/deleted | cross-company |
|---|---:|---:|---:|---:|---:|
| `debt_id` | 2,445 | 2,417 | 0 | 90 | 0 |
| `cash_location_id` | 35,097 | 179 | 0 | 3,318 | 12 |
| `fixed_asset_id` | 461 | 36 | 0 | 32 | 0 |
| `prepaid_rent_id` | 13 | 7 | 0 | 2 | 0 |
| `inventory_impairment_id` | 6 | 3 | 0 | 미정 | 0 |
| `employee_record_salary_id` | 798 | 160 | 0 | 168 | 0 |
| `counterparty_id` | 2,447 | 82 | 0 | 0 | 1 |
| `store_id` | 83,917 | 52 | 0 | 8 | 18 |
| `account_id` | 83,927 | 57 | 0 | 19 | 0 |

`inactive/deleted`는 무조건 오류라는 뜻이 아니다. 과거 확정 전표가 이후
비활성화된 master를 계속 참조하는 것은 회계 이력 보존일 수 있다. 그러나
신규 writer가 inactive target을 사용하는 것은 차단해야 하며, historical
row는 별도 cohort로 동결해야 한다.

## 3. SSOT 판단

| 영역 | 현재 확정 가능한 SSOT | 아직 확정할 수 없는 의미 |
|---|---|---|
| debt | `original_amount`, `remaining_amount` | 어느 GL line/side가 원금·잔액인지 |
| cash | `journal_amount_stock_flow.flow_amount/balance_after` | legacy cash flow와의 우선순위 |
| fixed asset | `fixed_assets.acquisition_cost` | 누적 감가상각 balance SSOT |
| prepaid | total/monthly/last schedule amount | 현재 미상각 잔액 |
| deferred | total/monthly/last + source fields | 운영 row가 없어 실제 lifecycle 미검증 |
| inventory | cost ledger event amount, cost layer current state | GL account mapping별 calibration 정책 |
| payroll | gross/tax/net/payable 개별 금액 | 하나의 journal-basis amount |

금액 의미가 미정인 영역은 임의 비교식을 만들지 않는다. 먼저
`ReconciliationContract`를 승인하고 그 계약으로 historical shadow를
실행해야 한다.

## 4. 현재 proven reconciliation

### Cash

| check | 현재값 |
|---|---:|
| active cash GL lines | 35,097 |
| custom line→stock-flow missing | 7 |
| 존재하는 flow 금액 mismatch | 0 |
| missing line 절대금액 합 | 10,107,957 |
| balance-chain mismatch locations | 31 |
| balance-chain mismatch transitions | 159 |
| balance-chain 절대 delta | 506,107,246,101.60 |
| flow company mismatch | 12 |
| flow store mismatch | 73 |

전용 view `v_cash_lines_without_stock_flow`와 custom active-finalized join 결과가
현재 다르다. view는 0인데 custom join은 7이다. 따라서 view의 filter scope가
활성·확정 기준과 같은지 먼저 통일해야 한다.

### Fixed asset

| check | 현재값 |
|---|---:|
| linked assets | 37 |
| missing linked line | 0 |
| acquisition amount mismatch | 1 |
| absolute delta | 777 |
| deleted journal을 가리키는 related line | 7 |
| scheduled depreciation | 48개월 / 20자산 / 98,314,349 |
| 7100 차변 / 1600 대변 누계 | 각각 1,215,147,017 |
| 누계 reader mismatch / over-depreciated | 0 / 0 |
| schedule source identity 누락 | 48 / 48 |

현재 7100 차변과 1600 대변 누계는 일치하지만 이것만으로 SSOT 승인이 된
것은 아니다. canonical occurrence projection과 4개 depreciation view의
정의를 golden 비교한 후 하나만 승인 reader로 고정한다.

### Inventory

| check | 현재값 |
|---|---:|
| company reconciliation rows | 13 |
| non-zero company gaps | 13 |
| company gap absolute total | 26,235,226,472.11 |
| store rows | 16 |
| mismatching stores | 16 |
| finance-product absolute delta | 13,338,100 |
| negative-stock rows | 40 |
| invoice recon rows | 11,934 |
| invoice mismatches | 3,471 |
| sales diff absolute total | 569,372,835.86 |
| cost-ledger missing source tuple | 10,365 |
| cost-layer missing source ID | 5,760 |

inventory는 이미 전용 reconciliation view를 갖고 있으므로 새 산식을
만들기보다 view의 contract와 hash를 보호해야 한다.

### Debt·Prepaid·Payroll

- debt: 기존 2,559건 모두 `original = remaining`이고 `debt_payments`는
  0건이다. 2,389건은 active-finalized GL 원금과 일치하며, 142건은 관련
  active journal이 없고 28건은 cancellation-linked 복수 journal cohort다.
  따라서 remaining은 현재 settlement SSOT가 아니라 projection/cache
  후보이며 정산 사건 계약은 아직 미정이다.
- prepaid: live domain row는 8건이고 schedule occurrence는 4건이다.
  저장된 월할식은 8/8 일치하지만 완료된 inactive 2건 때문에
  `months_processed` projection과 schedule amount 사이에 504,179 차이가
  있다. initial 7/8 journal과 periodic 1/4 journal은 line lineage가
  일부 또는 전부 untagged다.
- deferred: live row와 schedule occurrence가 모두 0이라 실제 posting
  golden 증거가 없다. table은 함수가 전제하는 FK/CHECK보다 구조적으로
  약하므로 신규 row 생성 전 additive constraint shadow가 필요하다.
- payroll: 189건 모두
  `net = gross + bonus - deduction - tax`를 만족한다. active non-draft
  연결은 160 salary / 399 journal / 798 line이며 모든 journal이 정확히
  2-line·균형이다. 238 store-mismatch line은 전부 `1000↔1360` 지점간
  funding 119 journal에 집중된다. 금액식과 계정 흐름은 확인됐지만
  `net/tax amount↔base amount` 환율·반올림 계약은 아직 미정이다.

## 5. 문제 → 왜 문제인지 → 해결방안 → 검증방안 → TODO

### 문제 1 — line dimension에 FK가 있다고 reconciliation이 되는 것은 아님

#### 왜 문제인지

target row가 존재해도 금액 방향, lifecycle, 회사·store, source lineage가
맞는지 알 수 없다. 특히 하나의 debt/salary/prepaid가 여러 line에 걸쳐
있으면 단순 `line amount = object amount` 비교가 틀릴 수 있다.

#### 해결방안

각 domain에 명시적 `ReconciliationContract`를 둔다.

```text
domain
source identity
eligible journal events/details
eligible accounts and debit/credit side
amount formula
currency/base-currency rule
company/store ownership
active/deleted historical policy
rounding tolerance
```

#### 검증방안

- 계약 없는 domain은 strict amount gate를 활성화하지 않는다.
- 승인된 fixture에서 GL→subledger와 subledger→GL 양방향 합계가 같다.
- multi-line, reversal, partial settlement를 포함한다.
- 같은 계약을 writer와 reconciliation view가 공유한다.

#### TODO

- [ ] debt original/remaining/payment GL contract
- [x] payroll gross/net/tax/payable 기본식과 journal account-flow cohort 확정
- [ ] payroll transaction/base-currency·inter-branch reciprocal contract
- [x] prepaid/deferred 공통 monthly/residual 계산식과 현재 cohort 확정
- [ ] prepaid historical delta·lineage 및 deferred live fixture 승인
- [x] fixed-asset 두 누계 reader와 schedule current cohort 대사
- [ ] fixed-asset canonical accumulated depreciation projection 승인

### 문제 2 — Cash에는 두 flow 계열과 view scope 차이가 있음

#### 왜 문제인지

`journal_amount_stock_flow`는 journal line과 직접 연결되지만
`cash_amount_stock_flow`와 legacy entry 계열도 존재한다. 또한 built-in
missing-flow view 0과 active-finalized custom join 7이 다르다.

#### 해결방안

- 신규 journal cash movement SSOT를 `journal_amount_stock_flow`로 확정
- view와 writer가 같은 active/finalized/deleted 기준 사용
- flow는 `line_id` unique identity를 가져야 함
- location balance chain은 `(cash_location_id, created_at_utc, flow_id)`의
  deterministic order 사용
- legacy flow는 cutover 시점과 read-only compatibility 범위를 명시

#### 검증방안

- active cash line마다 flow 정확히 1개
- flow마다 active journal line 정확히 1개
- company/store/account/location 일치
- flow amount와 승인된 signed GL amount 일치
- 모든 location의 `previous.balance_after = current.balance_before`

#### TODO

- [ ] missing 7건 원인과 view scope 차이 조사
- [ ] company mismatch 12건·store mismatch 73건 repair
- [ ] balance-chain mismatch 31개 location·159개 전이 repair 승인
- [ ] line_id partial unique와 source key 설계

### 문제 3 — Historical inactive reference와 신규 오류를 분리해야 함

#### 왜 문제인지

과거 전표가 현재 inactive asset/cash/salary/master를 참조하는 것이 항상
오류는 아니다. master를 삭제한 뒤 과거 journal까지 바꾸면 감사 trail이
손상될 수 있다.

#### 해결방안

- historical inactive cohort는 ID hash/count로 동결
- 신규 journal은 active target만 허용
- soft-deleted business record는 immutable snapshot 또는 archival state 유지
- finalized journal의 FK를 임의로 detach하지 않음
- 잘못 연결된 경우 reversal/correction event로 수정

#### 검증방안

- cutover 이후 신규 inactive reference 0
- historical cohort 수와 fingerprint 예상 외 변화 0
- master lifecycle 변경이 GL 금액을 바꾸지 않음
- 복구/재활성화가 audit event로 남음

#### TODO

- [ ] domain별 inactive historical policy
- [ ] cutoff와 cohort artifact
- [ ] 신규 writer target-state validation
- [ ] master hard-delete 제한

### 문제 4 — Inventory는 현재 가장 큰 reconciliation 부채임

#### 왜 문제인지

회사 reconciliation row 13/13, store 16/16, invoice 3,471건에 차이가 있고
negative-stock row도
40건이다. 이 상태에서 cost source를 강제하거나 writer를 교체하면 기존
차이와 신규 차이를 구분하기 어렵다.

#### 해결방안

1. built-in 세 reconciliation view의 definition hash 고정
2. company/store/invoice existing-debt cohort 저장
3. 신규 invoice/cost event mismatch 0 차단
4. negative stock 원인 분류
5. source tuple이 있는 신규 cost ledger/layer만 허용
6. historical source backfill은 증거가 있는 row만

#### 검증방안

- 신규 invoice recon mismatch 0
- 기존 gap count와 absolute delta 증가 0
- cost ledger/layer와 GL inventory account의 회사·store 합계 일치
- refund/reversal에서 cost event가 역대칭
- concurrent sale/refund에서 layer quantity가 음수가 되지 않음

#### TODO

- [ ] 13 company/16 store/3,471 invoice cohort 저장
- [ ] negative-stock 40건 분류
- [ ] cost event→journal source contract
- [ ] historical source tuple backfill 기준

### 문제 5 — deleted journal/subledger 연결이 존재함

#### 왜 문제인지

- debt related journal deleted: 142
- debt duplicate related-journal groups: 14
- fixed asset related line의 journal deleted: 7
- prepaid initial journal deleted: 1
- payroll active line→deleted salary: 168

FK가 존재해도 soft delete 상태는 막지 못한다. 반대로 unique constraint를
바로 추가하면 기존 14개 debt duplicate 때문에 배포가 실패한다.

#### 해결방안

- 각 row를 업무적으로 orphan인지 historical lineage인지 분류
- 잘못된 soft delete는 복구 또는 승인 correction
- 1:N이 합법이면 link aggregate/table로 모델링
- 실제 1:1만 partial unique로 강제
- 신규 writer에는 target state와 ownership 검증

#### 검증방안

- 신규 deleted-target reference 0
- 명시적 1:1 link duplicate 0
- 합법적 1:N은 group identity와 line allocation 합계 보유
- repair 전후 GL fingerprint 불변

#### TODO

- [ ] debt 142/14 cohort 회계 검토
- [ ] fixed asset 7건 lineage 검토
- [ ] prepaid 1건 복구/정정
- [ ] salary 168 line의 historical 보존 정책

## 6. 보조원장별 이관 순서

| 순서 | 영역 | 이유 |
|---:|---|---|
| 1 | Cash | writer와 flow가 직접 연결되고 산식이 가장 명확 |
| 2 | Fixed asset acquisition | acquisition amount는 명확, 작은 cohort |
| 3 | Inventory | 기존 view가 있으나 부채가 크므로 신규 차단 우선 |
| 4 | Prepaid/deferred | remaining-balance 계약을 먼저 확정 |
| 5 | Debt | partial settlement와 multi-line allocation 계약 필요 |
| 6 | Payroll | journal-basis amount와 multi-line allocation 계약 필요 |
| 7 | Depreciation | 누적 감가상각 SSOT 설계 후 fixed asset과 결합 |

각 영역은 expand → shadow → repair → enforce 순서로 독립 배포한다.

## 7. 추가 회귀 지문

| 영역 | fingerprint group |
|---|---|
| debt | company, debt, account, counterparty, store, journal/link count, debit/credit |
| cash | company, location, journal, line, account, store, flow amount, balance chain |
| fixed asset | company, asset, related line, account, store, acquisition/impaired/disposal |
| prepaid | company, prepaid, initial journal, prepaid/expense account, schedule totals |
| deferred | company, deferred, initial journal, source tuple, schedule totals |
| inventory | company, store, product, variant, event/source, quantity, cost |
| payroll | company, salary record, store, cash location, paid period, line allocation |

지문 결과에는 실제 entity ID 목록을 노출하지 않고 정렬된 grouped payload의
hash와 row count만 저장한다.

## 8. Strict-zero와 existing-debt

### 즉시 strict-zero

- missing hard target
- 신규 cross-company/store target
- 신규 deleted/inactive target
- 신규 subledger partial commit
- 신규 duplicate source/link
- 신규 cash line without flow
- 신규 inventory reconciliation gap

### 기존 부채로 동결

- cash missing flow 7
- cash balance-chain mismatch 31 locations / 159 transitions
- fixed-asset amount mismatch 1
- deleted salary refs 168
- deleted debt journal refs 142
- debt duplicate link groups 14
- inventory company/store/invoice gaps
- historical inactive master references

기존 부채는 자동 허용이 아니다. 신규 증가를 막고 repair release로 줄여야 한다.

## 9. 배포 완료 조건

- [ ] 각 domain의 ReconciliationContract 승인
- [ ] 신규 orphan/cross-company/deleted reference 0
- [ ] 신규 source/link duplicate 0
- [ ] cash line↔flow 1:1 및 balance chain PASS
- [ ] fixed asset acquisition PASS
- [ ] inventory built-in recon 신규 gap 0
- [ ] debt/prepaid/payroll amount semantics 확정 및 fixture PASS
- [ ] GL 여덟 지문과 subledger 지문 예상 외 변화 0
- [ ] cancellation/reversal이 보조원장에도 역대칭
- [ ] 모든 direct subledger DML caller가 canonical workflow로 이관

## 10. 읽기 전용 preflight 검증 결과

실행 파일:
`erp_journal_subledger_preflight_readonly.sql`

domain 의미 실행 파일:

- `erp_journal_debt_semantic_preflight_readonly.sql`
- `erp_journal_payroll_semantic_preflight_readonly.sql`
- `erp_journal_amortization_semantic_preflight_readonly.sql`
- `erp_journal_fixed_asset_semantic_preflight_readonly.sql`

검증 시 catalog에서 확인한 실제 물리 구조는 별도 domain schema가 아니라
`public.*`이다. `journal_lines`의 6개 보조부 FK도 각각
`public.cash_locations`, `public.debts_receivable`,
`public.employee_record_salary`, `public.fixed_assets`,
`public.inventory_impairments`, `public.prepaid_rent`를 참조한다.

초안의 잘못된 `debt.*`, `cash.*`, `fixed_asset.*`, `prepaid.*`,
`inventory.*`, `payroll.*` 한정자는 실제 catalog 기준으로 교정했다.
교정 후 12개 SELECT가 모두 실행 PASS했다. 이는 SQL 실행 가능성 PASS이며
reconciliation readiness PASS가 아니다.

이번 MCP 검증은 각 statement를 독립 실행했으므로 12개 결과 전체가 하나의
transaction-consistent snapshot이라는 뜻도 아니다. 운영 preflight runner는
반드시 전부를 하나의 `REPEATABLE READ, READ ONLY` transaction으로 감싸야
하며, 그 실행 결과만 release baseline으로 승인한다.

| gate | 결과 |
|---|---|
| SQL 실행 | 12/12 PASS |
| hard missing target | 0 |
| inactive/deleted target refs | 3,610 |
| cross-company target refs | 12 |
| cash line without flow | 7 |
| cash balance chain | FAIL: 31 locations / 159 transitions |
| fixed asset acquisition | FAIL: 1 amount mismatch |
| inventory company/store | FAIL: 13/13 company, 16/16 store |
| deleted salary refs | FAIL: 168 |

### 고정할 회귀 지문

| 범위 | row | fingerprint |
|---|---:|---|
| 전체 보조부 payload | 38,820 | `afe9834a60f8ef28a0821bba4b3e7f04` |
| cash | 35,097 | `a0e8ba33e5d3b72f2779ed054b1caf67` |
| debt | 2,445 | `7e6cffc2c7ea9333d065072e94b8ce04` |
| fixed asset | 461 | `865ae85adeb12ac5adb1fb0dac17b47c` |
| inventory impairment | 6 | `1c56bcf7336b5151fc1ea709ea1c7746` |
| payroll | 798 | `b3431328fdb24ea32d57ca1fbb321048` |
| prepaid | 13 | `716f5135c60c5d4ea7b095f53af38236` |
| reconciliation view definitions | 7 views | `f84bc8e5a9ee8342854e0db007abaee6` |

운영 write가 계속되므로 위 지문은 영구 상수가 아니라 감사 snapshot이다.
릴리스 비교는 같은 `REPEATABLE READ, READ ONLY` snapshot에서 before/after를
계산하고, 승인된 업무 증가분을 delta manifest로 분리해야 한다.
