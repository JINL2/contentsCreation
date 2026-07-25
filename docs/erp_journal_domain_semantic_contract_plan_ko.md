# ERP Journal Domain 의미 계약·의존성 이관 플랜

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-24  
> 상태: 운영 catalog·함수·trigger·cron 읽기 전용 감사 완료, 변경 미적용  
> 범위: debt · prepaid/deferred · payroll · fixed asset/depreciation

## 1. 결론

보조원장 의미는 테이블 컬럼만으로 결정되지 않는다. 실제 의미는 다음 네
계층에 흩어져 있다.

```mermaid
flowchart TD
    A["업무 RPC / cron"] --> B["금액·계정·기간 계산"]
    B --> C["공개 writer 또는 core 직접 호출"]
    C --> D["journal_entries + journal_lines"]
    C --> E["domain table"]
    D --> F["cancel/recover trigger"]
    E --> F
    G["scheduler / source key"] --> A
```

따라서 컬럼·함수·trigger 중 하나만 먼저 바꾸면 다음 문제가 생긴다.

- 앱 RPC signature가 깨진다.
- cron은 성공해도 보조부 UPDATE가 빠질 수 있다.
- 취소 trigger가 새 상태를 이해하지 못해 원장과 보조부가 갈라진다.
- 같은 기간 상각이 중복 생성될 수 있다.
- legacy engine과 신규 engine이 같은 자산을 이중 처리할 수 있다.

목표는 함수 하나에 모든 로직을 합치는 것이 아니다.

- 공개 Command Boundary: `insert_journal_with_everything_utc`
- Aggregate persistence: `_journal_write_core`
- domain 의미: 승인된 `PostingContract`
- 정기 실행 멱등성: durable schedule/source identity
- 사후 대사: reconciliation view/registry

## 2. 확인된 실제 실행 구조

### 공통 writer

| 객체 | 역할 | 직접 journal DML | domain DML |
|---|---|---:|---:|
| `public.insert_journal_with_everything_utc` | 사용자 공개 boundary | 아니오 | 아니오 |
| `public.insert_journal_system` | system boundary | 아니오 | 아니오 |
| `private._journal_write_core` | aggregate persister | 예 | debt/fixed asset/prepaid 생성 |
| `public.create_mirror_journal_for_counterparty_utc` | 상대회사 mirror | 예 | debt 생성 |

`_journal_write_core`는 9개 trailing default 인자를 갖는다. 따라서 짧은
signature로 호출하는 system wrapper는 현재 유효하다. 이 default를 먼저
제거하면 wrapper와 cron이 즉시 깨질 수 있다.

### Domain별 현재 의미

| domain | 현재 계산·전기 의미 | 현재 lifecycle |
|---|---|---|
| debt | 생성 시 `original = remaining = amount`; line 금액은 `max(debit, credit)` | settled/cross-company debt는 취소 guard, journal 삭제 시 비활성 |
| prepaid | 최초 `Dr prepaid / Cr cash`; 월별 `Dr expense / Cr prepaid` | schedule posting 후 processed 증가, 종료 시 잔액 상각 후 inactive |
| deferred | 최초 `Dr prepaid expense / Cr cash`; 월별 `Dr expense / Cr prepaid` | initial journal 취소 trigger가 inactive 처리 |
| payroll | `net = gross + bonus - deduction - tax`; 현재월·과거월·원천세·지점간 흐름 분기 | salary soft-delete guard, 취소 함수 연계 |
| fixed asset | 취득원가, 처분 장부가, 손익, 손상, 월 감가상각 계산 | 처분·손상·취소·복구와 두 감가상각 engine 공존 |

### Cron

| job | command | canonical 후보 |
|---:|---|---|
| 50 | `post_due_depreciation()` | 예 |
| 51 | `post_due_prepaid_amortization()` | 예 |
| 67 | `post_due_deferred_amortization()` | 예, 실행 이력 rehearsal 필요 |

legacy `process_all_depreciation()`은 cron에서 호출되지 않지만 direct
`journal_entries/journal_lines` DML을 수행한다. runtime 사용 0을 증명하기
전에는 삭제할 수 없고, 동시에 신규 경로로도 인정할 수 없다.

## 3. 문제 → 왜 문제인지 → 해결방안 → 검증방안 → TODO

### 문제 1 — Debt가 원금 원장과 결제 원장의 중간 상태에 머물러 있음

#### 왜 문제인지

`debt_payments`에는 debt와 journal FK가 있지만 함수·trigger·cron에서 이
테이블을 쓰는 경로가 발견되지 않았다. 반면 debt 생성·mirror·취소·복구
경로는 여러 개다. 읽기 전용 의미 감사 결과는 더 명확하다.

| 항목 | 현재 결과 |
|---|---:|
| debt rows | 2,559 |
| `original_amount = remaining_amount` | 2,559 |
| original/remaining 합계 | 각각 701,385,592,320.20 |
| remaining이 original보다 작거나 큰 행 | 0 / 0 |
| `debt_payments` rows | 0 |
| status | `unpaid` 2,558 / NULL 1 |
| 관련 active-finalized journal 0/1/복수 | 142 / 2,389 / 28 |
| 복수 journal이면서 cancellation-linked | 28 / 28 |
| deleted related journal | 142 |

따라서 현재 `remaining_amount`는 결제 이벤트로부터 계산되는 잔액 SSOT가
아니다. 모든 행에서 원금과 같고, 결제 행도 없으므로 현재로서는
`original_amount`의 중복 저장값 또는 아직 사용되지 않은 캐시에 가깝다.
그러나 적어도 20개 함수가 remaining을 참조하므로 바로 삭제할 수 없다.

현재 `remaining_amount`가 어느 경로에서 어떻게 줄어드는지, payment row와
journal이 원자적으로 생성되는지 catalog 증거가 없다. 이 상태에서
`remaining_amount = original - payments` 제약을 바로 추가하면 기존 앱의
직접 table write 또는 누락된 외부 caller를 차단할 수 있다.

권한·runtime 추가 감사에서는:

- `authenticated`는 `debt_payments`와 `debts_receivable`에 SELECT만 가능
- `service_role`은 두 table 모두 전체 DML 가능
- `debt_payments` retained DML statement signal은 0
- `debts_receivable`은 INSERT 228회, UPDATE 246회 신호가 있음

따라서 일반 앱의 direct table settlement 가능성은 낮아졌지만
service-role Edge caller 가능성은 남는다. Edge source를 보지 않고
“settlement 기능이 없다”고 확정하지 않는다.

#### 해결방안

먼저 두 의미를 분리한다.

- `original_amount`: 생성 후 바뀌지 않는 최초 채권·채무 원금
- `debt_payments`: 정산과 정산 취소의 append-only 사건 원장
- `remaining_amount`: 사건 원장에서 계산되는 projection/cache
- `status`: 계산된 잔액으로부터 결정되는 projection/cache

`remaining_amount`와 `status`를 유지하더라도 SSOT로 취급하지 않는다.
각 write transaction에서 계산값과 캐시를 함께 갱신하고, reconciliation이
항상 둘의 일치를 검증한다.

그 위에 `DebtSettlementCommand` 계약을 확정한다.

```text
debt_id
payment/source identity
posting date / company period
settlement amount and currency
cash/bank or offset account
journal source identity
remaining-before / remaining-after
partial/full settlement state
reversal identity
```

하나의 transaction에서 다음을 처리한다.

1. debt row `FOR UPDATE`
2. 원금·통화·현재 effective settlement를 다시 계산
3. durable payment/source key로 중복 검사
4. canonical writer로 settlement journal 생성
5. `debt_payments` append
6. remaining/status projection 갱신
7. audit event 기록

정산 취소는 payment row를 UPDATE/DELETE하지 않는다.
`reverses_payment_id`를 가진 반대 사건과 reversal journal을 같은
transaction에서 만든다. 초과 정산은 별도 credit/advance 정책이 승인되기
전까지 거부한다.

#### 검증방안

- 부분·완납·초과납·0·음수 payment
- 같은 payment의 순차·동시 retry
- settlement 중 취소 경쟁
- journal 실패 시 payment/remaining 잔여 0
- `original - effective settlements + reversals = remaining`
- `remaining = 0 -> paid`, `0 < remaining < original -> partial`,
  `remaining = original -> unpaid`
- cross-company debt의 양쪽 settlement 대칭
- 원금·payment journal·projection·status의 company/currency 일치
- 기존 2,559건은 shadow식에서 전부 현재 remaining과 같고 지문이 불변

#### TODO

- [ ] 실제 앱/Edge에서 debt settlement caller 검색
- [ ] `remaining_amount` UPDATE 함수·직접 DML runtime trace
- [ ] payment allocation·currency·rounding 정책 승인
- [ ] settlement reversal과 mirror 정책 승인
- [x] 기존 debt 2,559건의 원금·잔액·journal·취소 cohort 읽기 전용 대사
- [x] debt 의미 preflight 8/8 실행 및 지문 확보
- [ ] 기존 cohort를 단일 REPEATABLE READ READ ONLY transaction에서 재승인
- [ ] `DebtSettlementCommand` fixture와 상태 전이표 회계 승인

### 문제 2 — Prepaid와 deferred가 유사하지만 identity가 다름

#### 왜 문제인지

두 영역은 같은 monthly/last 분할식을 사용하지만 생성 identity와 취소
lifecycle이 다르다.

- prepaid는 core 등록 경로와 종료 함수가 있다.
- deferred는 별도 생성 함수와 initial-journal cancel hook이 있다.
- periodic posting은 `scheduled_journal_posting` PK를 멱등성 fence로 사용한다.
- deferred `source_ref_id` 자체에는 확인된 unique/index가 없다.
- 금액을 `round(total / months, 0)`으로 계산해 currency precision이 고정 0이다.
- 현재 schedule journal 52건은 모두 `journal_entries.source_ref_id`가 NULL이다.
- `schedule_id`는 source table을 가리키지만 FK가 없는 polymorphic reference다.

겉보기에 같은 코드를 합치면 취소·종료 의미를 잃고, 그대로 복제하면 DRY
위반과 반올림 차이가 남는다.

읽기 전용 의미 감사 결과는 다음과 같다.

| 항목 | 현재 결과 |
|---|---:|
| prepaid rows | 8 (`active` 6 / `inactive` 2) |
| deferred rows | 0 |
| prepaid stored formula 일치 | 8 / 8 |
| prepaid total amount | 1,441,058,900 |
| prepaid schedule rows / amount | 4 / 125,045,833 |
| processed projection / schedule amount | 125,550,012 / 125,045,833 |
| projection-schedule delta | 504,179 |
| processed count/amount mismatch | 각각 2 rows |
| inactive complete지만 schedule 미대사 | 2 rows |
| schedule missing domain/journal | 0 / 0 |
| schedule company/store/amount mismatch | 0 / 0 / 0 |
| initial prepaid journal source identity | 0 / 8 |
| periodic prepaid journal source identity | 0 / 4 |

완료된 2개 prepaid row는 `months_processed=period_months`지만
`scheduled_journal_posting` 합계로 설명되지 않는다. 초기 journal 취소나
현재 관찰되는 별도 tagged termination journal로도 설명되지 않아 historical
debt로 분리해야 한다. 원인을 추정해 자동 수정하면 안 된다.

lineage도 일관되지 않다.

- initial prepaid 8 journal의 active line은 14개이고 정확히 matching
  `prepaid_rent_id`가 붙은 line은 7개다.
- 8개 initial journal 중 7개가 일부 또는 전부 untagged다.
- periodic 4 journal의 8 line 중 matching tag는 6개이며 1 journal이
  partially tagged다.
- initial/periodic journal 모두 `source_ref_id`, `source_ref_type`,
  `erp_event_kind`가 없다.

즉 현재 `prepaid_rent_id`는 journal 전체 lineage가 아니라 일부 line-side
표식으로 사용되어 왔다. 기존 line 모두에 FK를 강제하거나 미태그를 즉시
오류로 만들면 과거 cohort를 깨뜨린다.

구조적으로 deferred는 더 약하다. 현재 row가 0이라 운영 충돌은 없지만,
table은 PK 외에 prepaid에 존재하는 날짜·금액 CHECK, 회사/store/account/
journal FK, source uniqueness가 없다. 함수 계약을 우회하면 잘못된 deferred
row를 저장할 수 있다.

#### 해결방안

공통 `AmortizationSchedule` 값 객체와 domain policy를 분리한다.

```text
Schedule:
  schedule_id, total, start_month, period_count
  currency, currency_precision, rounding_mode
  regular_amount, final_amount, processed_periods
  lifecycle_state

Policy:
  prepaid | deferred
  initial posting accounts
  periodic posting accounts
  cancellation/termination behavior
  source identity
```

공통 calculator만 공유하고 persistence 순서는 하나로 통일한다.

1. occurrence row를 `INSERT ... ON CONFLICT`로 먼저 claim
2. claim 성공한 transaction만 canonical system boundary로 journal 생성
3. journal에 deterministic occurrence source identity 저장
4. schedule row에 journal 연결
5. domain projection(`months_processed`, `is_active`)을 schedule에서 재계산
6. 하나라도 실패하면 claim, journal, projection 전체 rollback

현재 prepaid의 claim-first가 기준 후보이고, deferred의
journal-first→schedule-insert는 이 순서로 이관한다. `months_processed`는
SSOT가 아니라 durable schedule 사건의 projection으로 취급한다.

`scheduled_journal_posting(schedule_type, schedule_id, period_month)`을 정기
상각의 SSOT idempotency key로 유지하고, journal source key와 1:1로 연결한다.

canonical writer에는 raw `schedule_id`를 그대로 `source_ref_id`로 보내면 안
된다. 같은 자산/선급 항목에서 여러 월이 같은 ID를 공유하므로 journal의
`(company, event, source_ref_id)` unique와 충돌한다. 다음 occurrence identity가
필요하다.

```text
posting_occurrence_id =
  deterministic_uuid(schedule_type, schedule_id, period_month)
```

장기적으로는 `PostingSchedule` registry를 공통 부모로 두고 asset/prepaid/
deferred가 이를 1:1 참조하게 하면 polymorphic orphan을 FK로 제거할 수 있다.

lineage는 journal occurrence가 소유한다.

```text
source_ref_type = schedule_type
source_ref_id = deterministic_uuid(schedule_type, schedule_id, period_month)
```

`journal_lines.prepaid_rent_id`는 필요하다면 조회 편의 projection으로
유지하되, journal-level occurrence identity와 대사되어야 한다. 신규
journal은 두 line 모두 같은 domain allocation을 갖거나 별도
`posting_effect_id`를 참조하게 한다.

#### 검증방안

- 모든 기간 합계 = total
- 0·1·다기간, 나누어떨어지지 않는 금액, 통화 소수 자릿수
- 월말·연말·윤일·timezone
- 같은 cron 중복 실행에서 journal 정확히 1개
- journal 생성 직후 schedule insert 실패 fault injection에서 잔여 journal 0
- scheduler PK와 journal occurrence identity가 정확히 1:1
- `months_processed = effective schedule occurrence count`
- processed amount = effective schedule amount 합계
- 중간 종료 시 remaining만 1회 전기
- initial journal 취소 시 schedule/journal 상태 일관성
- 신규 initial/periodic journal의 source identity 누락 0
- 신규 line lineage partial-tag 0
- deferred row의 회사/store/account/journal FK와 금액·기간 CHECK PASS

#### TODO

- [ ] currency별 precision과 rounding mode 승인
- [ ] prepaid/deferred 공통 schedule calculator golden test
- [x] prepaid 8건·schedule 4건 formula/lineage/processed cohort 감사
- [x] amortization 의미 preflight 8개 statement 개별 실행 PASS
- [ ] inactive complete prepaid 2건 / delta 504,179 원인 조사·회계 승인
- [ ] initial 7 journal·periodic 1 journal partial/untagged lineage 정책 승인
- [ ] deferred additive CHECK/FK/index/unique 초안 작성
- [ ] deferred `source_ref_id`의 역할과 unique 필요성 확정
- [ ] deterministic posting occurrence identity 규격 승인
- [ ] additive `PostingSchedule` registry 도입 여부 결정
- [ ] deferred journal-first path를 claim-first shadow와 golden 비교
- [ ] cron 51/67 overlap·retry·catch-up rehearsal
- [ ] cancel과 terminate 상태 전이표 승인
- [ ] 전체 preflight를 단일 REPEATABLE READ READ ONLY transaction에서 재승인

### 문제 3 — Payroll 금액 구성과 journal allocation 계약이 불완전함

#### 왜 문제인지

salary record는 gross, bonus, deduction, tax, net, payable을 모두 가진다.
하나의 salary가 여러 journal line에 연결되므로 단순 line 금액 비교는
틀리다. 현재 함수에는 현재월/과거월, accrued wage, withholding,
inter-branch 흐름이 섞여 있다.

또한 row-level partial unique는 있지만 company-wide monthly duplicate
방지는 함수 로직에 의존한다. 우회 write나 동시 실행 시 같은 보장을 하지
못할 수 있다.

읽기 전용 의미 감사에서 다음이 확인됐다.

| 항목 | 현재 결과 |
|---|---:|
| salary rows | 189 |
| active / deleted | 134 / 55 |
| `net = gross + bonus - deduction - tax` | 189 / 189 |
| 음수 금액 행 | 0 |
| `payable_amount` NULL / non-NULL | 185 / 4 |
| non-NULL payable = tax | 4 / 4 |
| active non-draft linked salary / journal / line | 160 / 399 / 798 |
| 정확히 2-line인 linked journal | 399 / 399 |
| 균형인 linked journal | 399 / 399 |
| company mismatch line | 0 |
| salary-store와 line/journal-store mismatch | 각각 238 |
| active line이 deleted salary를 참조 | 168 lines / 27 salaries |
| 위 deleted-salary line 중 cancellation-linked | 168 / 168 |

현재 모든 급여 금액식은 맞지만 table에는 이를 강제하는 CHECK/generated
column이 없다. 식은 writer 함수에만 있다. 더 큰 문제는 저장되는 원화/거래
통화 금액과 journal에 전달되는 `net_base`, `tax_base` 사이의 환율·반올림
등식이 함수에 없다. caller가 서로 다른 값을 보내도 salary row와 GL이
각각 내부적으로는 유효해 보일 수 있다.

writer도 중복되어 있다.

- `insert_employee_record_salary`: salary row만 생성하는 현재 후보 SSOT
- `insert_salary_with_journals`: 위 함수를 재사용하지 않고 검증·INSERT를 복제
- `pay_employee_salary_all`: row 함수는 재사용하지만 journal은 직접 core 호출
- 두 aggregate writer 모두 canonical 공개 writer를 거치지 않고
  `_journal_write_core`를 직접 호출
- 별도 request/idempotency key와 salary row `FOR UPDATE`가 없음

238개의 store mismatch는 임의 분산이 아니다. 전부 다음 두 계정쌍에만
집중되어 있다.

| account-side signature | journal | store mismatch journal | 의미 |
|---|---:|---:|---|
| `Dr 1360 / Cr 1000` | 105 | 105 | 지점간 급여자금 funding |
| `Dr 1000 / Cr 1360` | 14 | 14 | 위 흐름의 취소·역방향 |

소스에서 `1360`은 inter-branch receivable, `1000`은 cash로 사용된다.
salary row의 store는 급여 귀속 매장이고 journal store는 돈을 내는 매장일
수 있다. 따라서 모든 급여 line에 `salary.store_id = line.store_id`를
강제하면 정상 지점간 급여 흐름 119개 journal을 차단한다.

#### 해결방안

`PayrollPostingCommand`와 그 하위 값 객체를 만든다.

```text
PayrollFact:
  company / employee / salary-period / salary-store
  salary currency
  gross / bonus / deduction / withholding-tax / net-paid

BaseCurrencySnapshot:
  rate / rate-source / rate-time / rounding-mode
  net-base / tax-base

PostingMode:
  current-period | backdated-accrual

FundingEffect:
  salary-store / paying-store / cash-location
  inter-branch receivable amount

PostingGroup:
  durable request/group identity
  salary fact + expense + cash + wage-payable + tax + funding journals
```

불변식은 다음과 같다.

```text
earning = gross + bonus
net-paid = earning - deduction - withholding-tax
payable = withholding-tax when withholding-tax > 0, otherwise NULL
net-base = round(net-paid * approved-rate, base-currency precision)
tax-base = round(withholding-tax * approved-rate, base-currency precision)
```

현재월은 `Dr 6010 / Cr 1000`, 과거월은
`Dr 6010 / Cr 2120` 후 `Dr 2120 / Cr 1000`으로 표현한다. 세금이 있으면
`Dr 6010 / Cr withholding-tax liability`를 별도 effect로 둔다.

`Dr 1360 / Cr 1000`은 일반 salary line이 아니라 명시적
`InterBranchFundingEffect`로 분리한다. 이 effect에 한해서만
salary-store와 paying-store 차이를 허용하고, 양쪽 store와 cash owner를
검증한다. 다른 payroll effect의 store mismatch는 신규 데이터에서 0이어야
한다.

salary row와 모든 journal을 하나의 `PostingGroup` transaction으로 묶는다.
업무 orchestrator는 canonical writer에 command를 제출하고 직접 core를
호출하지 않는다. `insert_salary_with_journals`의 중복 검증·INSERT는
호환 adapter로 남긴 뒤 단일 salary factory로 수렴시킨다.

#### 검증방안

- earning = net cash + deduction destinations + tax/payable 조정
- 현재월/과거월 결과의 경제적 합계 동일
- salary amount와 base amount가 승인된 환율·반올림으로 연결됨
- 일반 payroll effect의 company/store mismatch 0
- inter-branch funding에서 salary-store, paying-store, cash owner가 명시적으로 일치
- 동일 직원·store·period 동시 요청 exactly-once
- timeout 후 같은 group/request 재시도 exactly-once
- 취소 후 group 전체 journal reversal과 salary lifecycle 일치
- deleted salary historical cohort 지문 불변
- tax paid/status/timestamp 상태 전이 일치
- line 하나 또는 domain update 실패 시 salary/group journal 잔여 0

#### TODO

- [x] salary 189건 금액식·lifecycle·journal allocation 읽기 전용 감사
- [x] payroll 의미 preflight 8/8 실행 및 지문 확보
- [x] 238 store mismatch를 `1000↔1360` funding journal로 cohort 분리
- [ ] `net_paid_amount↔net_base`, `tax_amount↔tax_base` 환율 계약 승인
- [ ] deduction의 상대 계정/수취 주체 의미 확정
- [ ] tax paid/payable 상태 전이 확정
- [ ] 현재월·과거월·inter-branch journal allocation fixture
- [ ] reciprocal inter-branch payable/equity leg 존재 여부 전수 감사
- [ ] company-wide duplicate guard를 durable group/request key로 전환
- [ ] `insert_salary_with_journals` 중복 row logic을 단일 factory로 수렴
- [ ] direct `_journal_write_core` 호출을 canonical boundary로 이관
- [ ] deleted salary 55건과 audit metadata 누락 53건 historical 정책 승인
- [ ] payroll preflight를 단일 REPEATABLE READ READ ONLY transaction에서 재승인

### 문제 4 — Fixed asset에는 두 감가상각 engine이 공존함

#### 왜 문제인지

cron 50은 `post_due_depreciation()`을 호출하지만 legacy
`process_all_depreciation()`도 남아 있다. 두 함수는 이름만 다른 같은
구현이 아니다.

| 비교 | `post_due_depreciation` | `process_all_depreciation` |
|---|---|---|
| 대상 | active·store 존재·미손상·내용연수/원가 유효 | enabled recurring template |
| 월 | 완전히 경과한 월, 월말 전기 | 현재월, 월초 전기 |
| 계산 | `(원가-잔존가)/(연수×12)`, 0자리 반올림, 마지막 잔액 cap | trigger가 미리 저장한 template 금액 |
| 누계 | 7100 감가상각비 차변 합계 | 누계 재계산 없음 |
| 멱등성 | asset/month schedule을 먼저 claim | 회사·설명·월로 journal 존재 검사 |
| writer | `insert_journal_system` | journal header/line 직접 INSERT |
| 상태 | active cron | cron 연결 없음, retained statement-name signal 1 |

legacy 함수는 현재 존재하지 않는 `journal_entries.entry_date`를 참조한다.
따라서 호출되면 정상 감가상각이 아니라 hard schema-drift 오류가 날 수 있다.
또한 회사 단위 description 검사라 한 매장 전표가 존재하면 다른 자산까지
skip할 수 있고, 자산/월 durable identity가 없다.

2026-07-24 읽기 전용 shadow 결과는 다음과 같다.

| 항목 | 결과 |
|---|---:|
| fixed assets | 81 (`active` 27 / `inactive` 54) |
| active인데 store 없음 | 0 |
| nonpositive cost / useful life | 1 / 1 |
| 양수 상각기초지만 월액이 0으로 반올림 | 1 |
| 7100 차변 누계 / 1600 대변 누계 | 각각 1,215,147,017 |
| 두 누계 reader가 다른 자산 | 0 |
| 과다상각 자산 | 0 |
| depreciation schedule | 48 asset-month / 20 assets / 98,314,349 |
| schedule missing/deleted/draft journal | 0 / 0 / 0 |
| schedule company/store/amount shape mismatch | 0 / 0 / 0 |
| schedule journal source identity 누락 | 48 / 48 |

최근 완전히 경과한 2026-06 월을 같은 조건으로 비교하면:

| 집합 | 자산 | 회사 | store | 월 금액 |
|---|---:|---:|---:|---:|
| canonical 후보 | 20 | 4 | 9 | 94,554,180 |
| legacy recurring template | 26 | 7 | 12 | 94,722,096 |

- 두 집합 공통 20, legacy-only 6, canonical-only 0, neither 1이다.
- legacy-only 6건은 모두 기준 월초 이후 취득이다.
- neither 1건은 양수 상각기초가 있지만 현재 0자리 반올림에서 월액이 0이다.
- canonical 후보 20건은 모두 6월 schedule이 이미 있어 runnable은 0이다.
- 현재 함수와 동일한 7100 누계 산식으로 계산한 20건의 잔존 상각기초는
  2,219,016,282다. 앞선 탐색 요약의 1,012,670,490은 재현되지 않아
  기준값에서 제외한다.

취득 lineage도 완전하지 않다.

| 항목 | 결과 |
|---|---:|
| `related_journal_line_id`가 있는 자산 | 37 |
| 취득원가와 line 금액 일치 | 36 |
| 금액 mismatch | 1건 / 절대차 777 |
| deleted acquisition journal/line 연결 | 7 |
| account/company/store mismatch | 0 / 0 / 0 |
| 같은 related line 중복 | 0 |

구조적으로 `fixed_assets`에는 원가 양수, 잔존가 범위, 내용연수 양수,
손상·처분 상태 조합 CHECK가 없다. `disposal_journal_id`에도 journal FK가
없다. `asset_impairments`는 현재 0건이라 golden evidence가 없고,
금액·날짜 CHECK 및 자산/손상사건 uniqueness도 없다.

회계 의미도 아직 승인되지 않았다.

- 취득월을 전액 상각할지, 익월 개시할지, 일할 계산할지 불명확하다.
- 현재 canonical 함수는 취득일이 월 중간이어도 취득월 전체를 계산한다.
- 손상 발생 시 이후 감가상각을 전부 중단하지만 수정 내용연수·수정
  상각기초를 생성하지 않는다.
- 비활성화 trigger는 recurring line을 제거하지만 재활성화가 template을
  재구성한다는 보장이 없다.
- 누계는 저장 컬럼이 아니라 journal/view projection이므로 어느 reader가
  승인된 정의인지 고정해야 한다.

두 engine을 계속 허용하면 이중상각 위험이 있고, usage 증거 없이 legacy를
먼저 삭제하면 숨은 앱/Edge caller가 깨진다.

#### 해결방안

`post_due_depreciation`의 asset/month claim-first 구조를 canonical 후보로
삼되 현재 함수 자체를 최종 계약으로 승인하지 않는다. 먼저
`FixedAssetPostingContract`를 다음 객체로 분해한다.

```text
AssetMeasurement:
  acquisition cost, salvage, useful life, method
  effective date, currency precision, rounding, proration

AssetOccurrence:
  asset_id, event_kind, effective_month/date
  deterministic request/source identity
  original/reversal occurrence

AssetPostingEffect:
  acquisition | depreciation | impairment | disposal
  company/store, debit/credit accounts, amount
  before/after carrying amount

AssetLifecycle:
  active | impaired-with-revised-plan | disposed
  allowed transitions and lock order
```

DRY는 공통 calculator와 occurrence identity에서 달성하고, 업무별 계정·상태
정책은 별도 effect로 둬 SRP를 지킨다. `insert_journal_system`은 독립
회계 writer가 아니라 신뢰된 system-context 호환 adapter로 축소하고,
최종적으로 모든 전표 생성은 `insert_journal_with_everything_utc`가 사용하는
동일 canonical orchestrator/persister를 통과시킨다. cron과 domain 함수는
journal table을 직접 쓰지 않는다.

SSOT는 다음처럼 나눈다.

- 자산 측정의 SSOT: 승인된 자산 사건과 measurement terms
- 월별 exactly-once SSOT:
  `scheduled_journal_posting('depreciation', asset_id, period_month)`
- 전표 SSOT: active journal header/lines와 reversal 관계
- 누적감가상각 reader: active posted depreciation occurrence를 합산하는
  승인된 단일 projection
- integrity table/view: 위 SSOT 간 차이를 탐지하는 관측 계층

`integrity` 객체는 오류를 발견하지만 잘못된 write를 원자적으로 막지
못한다. 따라서 금액·회사·store·기간·상태 검증은 canonical transaction의
commit-time guard로 두고, integrity는 동일 규칙의 사후 대사에 사용한다.

정확한 domain 이관 순서는 다음과 같다.

1. 함수·trigger·view·cron·constraint hash와 현재 지문 동결
2. 취득월/일할, 반올림, 손상 후 재측정, 처분 정책 회계 승인
3. 공통 calculator와 누계 projection을 compare-only로 설치
4. deterministic asset/month source identity를 additive하게 저장
5. canonical writer 기반 신규 depreciation effect를 shadow 실행
6. 금액·계정·상태·취소 delta가 0인 cohort부터 cron 50 전환
7. legacy 호출 instrumentation 후 runtime·앱·Edge 참조 0 확인
8. 승인된 777 mismatch·deleted lineage만 별도 repair
9. CHECK/FK/UNIQUE를 NOT VALID 또는 신규 strict-zero로 단계 강화
10. recurring fixed-asset trigger/template와 legacy 실행권 회수 후 삭제

마지막 단계 전까지 legacy 함수·컬럼·`journal_type` 호환 surface를 제거하지
않는다.

#### 검증방안

- 원가·잔존가·내용연수·통화 정밀도별 월액 및 마지막 잔액 fixture
- 월초·월중·월말 취득과 leap year의 proration fixture
- 같은 asset/month 순차·동시 retry exactly-once
- claim 성공 후 journal 실패 시 schedule/journal 잔여 0
- 같은 자산의 감가·손상·처분·취소 경쟁에서 승인된 lock order
- 손상 전후 상각기초와 남은 내용연수의 prospective 계산
- 감가상각 누계가 depreciable base를 초과하지 않음
- 마지막 기간 금액이 정확히 remaining base를 흡수
- 처분 전 장부가, 현금/미수금, gain/loss journal이 역산 일치
- 취소/recover가 원전표와 자산 사건을 역대칭으로 복구
- schedule amount = 해당 journal의 자산별 7100 차변 = 1600 대변
- canonical 누계 projection과 승인된 보고 view의 자산별 delta 0
- legacy와 신규 shadow의 대상·금액 차이가 승인 목록 외 0
- 신규 active 자산의 company/store/account ownership mismatch 0

#### TODO

- [x] 두 engine 대상·공식·source key 읽기 전용 shadow
- [x] fixed-asset 의미 preflight 8/8 실행 및 지문 확보
- [x] schedule 48건 journal·ownership·금액 shape 대사
- [x] 취득 linkage 37건 및 mismatch 1건/777 cohort 분리
- [x] 7100/1600 누계 reader 현재 delta 0 확인
- [ ] 취득월 전액/익월/일할 정책 승인
- [ ] currency precision·rounding 및 월액 0 자산 정책 승인
- [ ] 손상 후 재측정·상각 재개 정책 승인
- [ ] disposal/impairment/reversal 상태 전이표 승인
- [ ] `process_all_depreciation` 외부/runtime caller zero 증명
- [ ] canonical accumulated depreciation projection 승인
- [ ] 4개 depreciation view와 canonical projection golden 비교
- [x] `disposal_journal_id` current orphan/duplicate cohort 0 확인
- [ ] acquisition mismatch 1건/777 및 deleted lineage 7건 원인 승인
- [ ] fixed asset/impairment additive CHECK·FK·UNIQUE 설계
- [ ] deterministic asset/month journal source identity 설계
- [ ] reactivation recurring-template 누락 여부 상태 전이 시험
- [ ] cron 50 overlap·catch-up·월말 rehearsal
- [ ] fixed-asset preflight를 단일 REPEATABLE READ READ ONLY transaction에서 재승인

### 문제 5 — 취소·복구가 domain마다 다르게 구현됨

#### 왜 문제인지

debt는 cancellation guard와 soft-delete cascade가 있고, deferred는 initial
journal cancel hook이 있으며, payroll은 salary delete guard가 있고,
fixed asset은 별도 recover 함수가 있다. 공개 cancel 함수만 바꾸고 trigger를
그대로 두면 한 domain만 이전 상태로 남을 수 있다.

#### 해결방안

`CancellationPlan`을 먼저 계산하고 한 transaction에서 적용한다.

```text
original journal
reversal journal
domain effects
block reasons
relationship updates
audit result
```

각 domain hook은 독립적인 무제한 writer가 아니라 plan validator/effect
handler로 수렴시킨다.

#### 검증방안

- debt settled/cross-company block
- prepaid/deferred initial·periodic·terminated 조합
- payroll paid/tax-paid/deleted 조합
- asset acquired/depreciated/impaired/disposed 조합
- 어느 hook 실패에서도 journal/domain 상태 전체 rollback
- 두 동시 cancel 요청에서 reversal 정확히 1개

#### TODO

- [ ] domain별 상태 전이표
- [ ] cancel/recover trigger 실행 순서 snapshot
- [ ] trigger side effect를 명시적 effect로 옮기는 shadow
- [ ] 모든 domain fault injection

## 4. 정확한 이관 순서

| Release | 작업 | 통과 조건 | 중단 조건 |
|---|---|---|---|
| D0 Freeze | 함수·trigger·cron·constraint hash 동결 | 예상 외 drift 0 | source hash 변화 |
| D1 Meaning | 네 domain PostingContract 승인 | 금액·계정·상태 미정 0 | 임의 의미 추측 필요 |
| D2 Shadow | 신규 calculator/effect를 compare-only 실행 | 차이 전부 설명 | 운영 row UPDATE |
| D3 Identity | durable request/schedule/payment key 추가 | retry exactly-once | 기존 duplicate 충돌 |
| D4 Caller | 앱→RPC→writer와 cron을 순차 이관 | legacy usage 감소 | 정상 업무/cron 실패 |
| D5 Repair | 승인된 historical cohort만 교정 | GL fingerprint 불변 | 설명 못 한 금액 변화 |
| D6 Enforce | 신규 strict-zero, FK/UNIQUE/ACL 강화 | 신규 위반 0 | existing debt로 배포 실패 |
| D7 Contract | legacy engine/trigger/인자 제거 | DB·앱 runtime 참조 0 | caller 1건 이상 |

## 5. 현재 승인하면 안 되는 변경

- `journal_type` 또는 호환 RPC 인자 삭제
- `_journal_write_core` trailing default 제거
- `process_all_depreciation` 즉시 삭제
- `debt_payments`를 증거 없이 remaining SSOT로 강제
- 모든 통화를 소수 0자리로 고정한 상각식 확정
- 기존 duplicate/orphan 확인 전 UNIQUE/FK validation
- cancel trigger를 effect migration 없이 비활성화

## 6. 완료 조건

- [ ] 네 domain PostingContract가 fixture와 함께 승인됨
- [ ] 모든 신규 posting이 canonical boundary를 통과함
- [ ] debt settlement writer와 reversal이 원자적임
- [ ] prepaid/deferred schedule 합계·멱등성·취소가 일치함
- [ ] payroll allocation 합계와 lifecycle이 일치함
- [ ] fixed asset engine이 하나이며 disposal/impairment/depreciation이 대사됨
- [ ] 모든 cancel/recover effect가 transaction 원자성을 가짐
- [ ] 함수·trigger·cron·constraint 및 회계 지문 회귀 PASS
- [ ] legacy runtime usage와 DB·앱 참조가 0임

## 7. 읽기 전용 dependency preflight 결과

실행 파일:
`erp_journal_domain_dependency_preflight_readonly.sql`

schedule/occurrence 실행 파일:
`erp_journal_schedule_occurrence_preflight_readonly.sql`

debt 의미 실행 파일:
`erp_journal_debt_semantic_preflight_readonly.sql`

payroll 의미 실행 파일:
`erp_journal_payroll_semantic_preflight_readonly.sql`

상각 의미 실행 파일:
`erp_journal_amortization_semantic_preflight_readonly.sql`

고정자산 의미 실행 파일:
`erp_journal_fixed_asset_semantic_preflight_readonly.sql`

| 항목 | 결과 |
|---|---|
| SQL 실행 | 8/8 PASS |
| 대상 table 구조 hash | 9/9 확보 |
| 관련 FK edge | 67 |
| 관련 trigger | 27 |
| 관련 함수 | 48 (`public` 39, `private` 9) |
| direct journal header/line INSERT signal | 각각 4 |
| row-lock signal | 6 |
| advisory-lock signal | 0 |
| domain cron | 3개 모두 active |
| core/public writer signature compatibility | PASS |

### 명시적 gate

| gate | 결과 | 의미 |
|---|---|---|
| journal ERP idempotency index | PASS | journal source identity 제약 존재 |
| scheduled posting PK | PASS | 정기 상각 schedule identity 제약 존재 |
| salary active period unique | PASS | 직원/store/period 활성 중복 제약 존재 |
| deferred source-ref unique | FAIL | domain row 자체 source uniqueness 없음 |
| fixed-asset disposal journal FK | FAIL | disposal link referential constraint 없음 |

추가 중단 신호:

- debt payment writer count: 0
- depreciation engine count: 2
- legacy depreciation direct journal DML: 1

### Existing-debt cohort

| 범위 | 현재 결과 |
|---|---:|
| fixed assets | 81 |
| non-null disposal journal link | 0 |
| deferred rows | 0 |
| scheduled depreciation | 48 / 98,314,349 |
| scheduled prepaid amortization | 4 / 125,045,833 |
| scheduled deferred | 0 |
| missing/deleted schedule journal | 0 |
| schedule cross-company | 0 |
| cross-type occurrence collision | 0 |
| schedule journal with source_ref_id NULL | 52 |

현재 `schedule_id` mapping은 join 결과로는
`depreciation -> fixed_assets` 48/48,
`prepaid_amortization -> prepaid_rent` 4/4가 맞지만 catalog FK는 없다.

누적감가상각은 `fixed_assets`에 저장되지 않는다. 현재 파생 surface는:

| object | row | 상태 |
|---|---:|---|
| `v_depreciation_summary` | 81 | accumulated depreciation 제공 |
| `v_depreciation_schedule` | 0 | schedule projection은 현재 비어 있음 |
| `v_fa_over_depreciated` | 0 | 현재 과다상각 탐지 0 |
| `v_monthly_depreciation_summary` | 28 | 월별 집계 |

따라서 `v_depreciation_summary`는 현재 후보 reader이지 아직 승인된 SSOT가
아니다. 두 engine의 대상·금액·취소 결과와 golden 비교한 후 확정한다.

### Domain table API/ACL surface

감사한 8개 domain table은 모두 RLS enabled, forced=false다. column-level
grant는 없으며 권한 분포는 다음과 같다.

| role | 권한 |
|---|---|
| `anon` | 8개 모두 없음 |
| `authenticated` | 7개 SELECT-only, scheduler는 권한 없음 |
| `service_role` | 8개 모두 SELECT/INSERT/UPDATE/DELETE |

retained DML 신호:

| table | INSERT calls | UPDATE calls |
|---|---:|---:|
| `debts_receivable` | 228 | 246 |
| `deferred_expense` | 0 | 2 |
| `employee_record_salary` | 0 | 17 |
| `fixed_assets` | 0 | 49 |
| `prepaid_rent` | 0 | 17 |
| `debt_payments` | 0 | 0 |
| `asset_impairments` | 0 | 0 |
| `scheduled_journal_posting` | 0 | 0 |

양수 신호는 사용 증거지만 0은 statement eviction 때문에 lifetime 미사용
증거가 아니다. 또한 service-role DML은 RLS를 우회하므로 Edge source audit와
ACL 회수는 caller migration 이후에 수행해야 한다.

실행 결과 digest:
`9e7c354800cec4c2aa32cee48edf45e602765ecb6266bab8cf98d6c7d9a073bb`

schedule/occurrence preflight도 8/8 실행 PASS했다.

| 구조 지문 | hash |
|---|---|
| schedule columns | `f05e3968d412719380c272b1b843111e` |
| schedule constraints | `d4a018d4a4c3529c3f85f1c1c359eb90` |
| schedule indexes | `b5523dc6fd68aaccece6c010c77fb783` |

SQL 실행 PASS와 domain release readiness는 다르다. schedule 52건의
source mapping·journal FK·금액은 현재 일치하지만 journal occurrence
source identity가 52/52 NULL이므로 canonical writer 이관 전 identity
설계 gate는 FAIL이다.

debt 의미 preflight도 8/8 실행 PASS했다.

| debt 의미 gate | 결과 | 의미 |
|---|---:|---|
| debt rows | 2,559 | 기존 cohort 동결 대상 |
| original = remaining | 2,559 / 2,559 | remaining은 현재 독립 정산 SSOT가 아님 |
| debt payment rows | 0 | append-only settlement 원장 미가동 |
| one active-finalized journal match | 2,389 | 최초 원금과 GL 연결 가능 cohort |
| zero / multiple journal refs | 142 / 28 | deleted/cancellation lifecycle 별도 처리 |
| raw derived remaining match | 2,559 / 2,559 | 현 데이터 shadow baseline PASS |
| remaining 참조 함수 | 20 | 캐시/컬럼 즉시 삭제 금지 |
| debt update / payment mutation 함수 신호 | 3 / 0 | 외부 service caller 감사 필요 |

debt cohort fingerprint는
`9763b3b4ca104d6f326779b7b5637245`다. 함수 source aggregate는 배포 drift
검출용으로 별도 보존하되, overload와 함수 변경 가능성 때문에 매 실행 시
현재 preflight 결과를 기준으로 다시 산출한다.

payroll 의미 preflight도 8/8 실행 PASS했다.

| payroll 의미 gate | 결과 | 의미 |
|---|---:|---|
| salary formula | 189 / 189 PASS | 현재 데이터는 함수식과 일치 |
| table CHECK/generated formula | 없음 | 우회 write 예방 불가 |
| linked journal balance | 399 / 399 PASS | linked journal 자체 균형 |
| linked journal two-line shape | 399 / 399 | 현재 업무 패턴 |
| company mismatch | 0 | 회사 소유권 기준선 PASS |
| store mismatch | 238 lines / 119 journals | 전부 `1000↔1360` funding cohort |
| deleted salary active linkage | 168 lines / 27 salaries | 전부 cancellation-linked |
| negative amount | 0 | 현재 cohort PASS |
| durable request key | 없음 | concurrent/retry exactly-once 미증명 |
| direct core payroll writer | 2개 경로 | canonical boundary 이관 필요 |

payroll cohort fingerprint는
`5c7361e725c8cd0155428aababe995c1`, 8개 statement 전체 결과 hash는
`2426b408e55d61583bad31eca1ded2c1`이다.

prepaid/deferred 상각 의미 preflight도 컬럼명 교정 후 8개 statement가
개별 실행 PASS했다.

| amortization 의미 gate | 결과 | 의미 |
|---|---:|---|
| prepaid stored calculator | 8 / 8 PASS | 현재 round-0/residual 공식 일치 |
| deferred live cohort | 0 | 실데이터 golden 증거 없음 |
| processed count/amount mismatch | 2 / 2 rows | projection과 schedule SSOT 불일치 |
| projection-schedule delta | 504,179 | historical 원인 승인 필요 |
| schedule domain/journal/amount mismatch | 0 / 0 / 0 | 현재 4 occurrence 자체는 정상 |
| occurrence source identity | 0 / 4 | canonical 이관 전 FAIL |
| initial source identity | 0 / 8 | 기존 생성 lineage 약함 |
| initial partial/untagged journal | 7 / 8 | 과거 cohort 분리 필요 |
| periodic partial/untagged journal | 1 / 4 | 신규 strict-zero 전 repair/shadow 필요 |
| deferred structural constraints | PK 외 미확인 | additive FK/CHECK 필요 |

prepaid cohort fingerprint는 `78e419b46507d6ce65661931c836192c`,
전체 schedule fingerprint는 `2bed1cdd5ee4d12d7072ce82814043de`다.

fixed-asset 의미 preflight도 교정 후 8개 statement가 개별 실행 PASS했다.

| fixed-asset 의미 gate | 결과 | 의미 |
|---|---:|---|
| active assets | 27 / 81 | 현재 canonical/legacy 대상 모집단 |
| scheduled depreciation | 48개월 / 20자산 / 98,314,349 | occurrence 자체는 정상 |
| schedule journal source identity | 0 / 48 | canonical 이관 전 FAIL |
| 7100/1600 누계 | 각각 1,215,147,017 | 현재 reader delta 0 |
| over-depreciated | 0 | 현재 cohort PASS |
| June canonical/legacy target | 20 / 26 | engine 의미가 같지 않음 |
| canonical/legacy overlap | 20 / 20 | legacy-only 6 |
| canonical projected monthly | 94,554,180 | 20자산 |
| legacy template monthly | 94,722,096 | 26자산 |
| acquisition amount mismatch | 1건 / 777 | historical review 필요 |
| deleted acquisition linkage | 7 | cancellation cohort 분리 필요 |
| legacy hard schema drift | `entry_date` 참조 | 호출 전 제거가 아니라 먼저 차단·이관 |

fixed-assets fingerprint는 `b49a913a8f8e68240a73223955bd4b9e`,
depreciation schedule fingerprint는 `e6ee3d68f90e4b669c70adb0028c8bd9`,
빈 impairment cohort fingerprint는 `d41d8cd98f00b204e9800998ecf8427e`다.

이번 MCP 검증은 각 파일의 statement별 독립 실행이다. SQL·객체 검증에는
유효하지만 release baseline은 각 preflight 전체를 하나의
`REPEATABLE READ, READ ONLY` transaction에서 다시 실행해 승인해야 한다.
