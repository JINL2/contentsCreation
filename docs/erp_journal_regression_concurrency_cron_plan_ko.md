# ERP Journal 회귀 지문·동시성·Cron 배포 게이트

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-24  
> 상태: 운영 DB catalog·aggregate 읽기 전용 감사 완료, 변경 미적용  
> 목적: 함수·trigger·컬럼 이관 중 회계 결과·원자성·예약 작업을 보존

## 1. 결론

`journal_type`이나 중복 매핑을 삭제하기 전에 “참조가 없다”만 확인해서는
안 된다. 함수나 trigger가 정상적으로 compile되더라도 다음 회귀가 생길 수
있다.

- 같은 업무 사건이 두 번 전기됨
- header만 남거나 line 일부만 저장됨
- 취소·mirror·기초·결산이 동시 실행에서 중복됨
- 금액은 같지만 회사·기간·계정·store·통화 bucket이 이동함
- 월간 cron은 다음 달까지 실패를 발견하지 못함
- 기존 기간 오류가 신규 회귀와 섞여 원인을 판별할 수 없음

따라서 배포 게이트는 네 종류로 분리한다.

| 게이트 | 판정 |
|---|---|
| Strict zero | orphan, 불균형, 취소 비대칭, 중복은 즉시 0 |
| Non-regression | 기존 기간 오류는 baseline보다 증가하면 실패 |
| Exact fingerprint | 데이터 변경 없는 release는 모든 지문 완전 일치 |
| Approved delta | 데이터 변경 release는 승인 bucket만 변화 |

배포 순서는 catalog freeze → cron freeze → data baseline → fingerprint →
concurrency test → deploy → 즉시 재검증 → 다음 cron window 관찰 순이다.

## 2. 현재 운영 기준선

### 2.1 회계 원장

| 항목 | 현재값 | 목표 |
|---|---:|---:|
| 활성·확정 journal | 41,850 | 기준값 |
| 활성 line | 83,933 | 기준값 |
| orphan header | 0 | 항상 0 |
| orphan line | 0 | 항상 0 |
| active line 2개 미만 journal | 0 | 항상 0 |
| 차변·대변 불균형 journal | 0 | 항상 0 |
| 절대 불균형 합계 | 0 | 항상 0 |
| header와 line-side 금액 불일치 | 0 | 항상 0 |
| 취소 관계 불일치 | 0 | 항상 0 |
| 취소 line 역대칭 불일치 | 0 | 항상 0 |
| 취소 통화 불일치 | 0 | 항상 0 |
| 동일 원전표 중복 취소 | 0 | 항상 0 |

### 2.2 기간

| 항목 | 현재값 | 배포 게이트 |
|---|---:|---|
| `period_id` 있음 | 39,088 | 기준값 |
| `period_id` NULL | 2,762 | 신규 증가 0 |
| journal 회사와 period 회사 일치 | 41 | 감소 금지 |
| 타사 period 참조 | 39,047 | 신규 증가 0, 별도 교정 |
| 회사·전기일 period 후보 0 | 34,733 | 신규 증가 0, 별도 calendar release |
| 회사·전기일 period 후보 2개 이상 | 0 | 항상 0 |

기간 baseline은 정상 상태가 아니다. 기존 39,047건과 34,733건을 이번
구조 변경에 섞어 자동 교정하면 보고 bucket이 대규모로 이동한다. 신규
write부터 차단하고 과거 교정은 승인 cohort와 rollback을 가진 별도 release로
수행한다.

### 2.3 멱등성

활성·확정 41,850건 중 full ERP source tuple
`(company_id, erp_event_kind, source_ref_id)`가 채워진 전표는 78건뿐이다.

현재 unique index:

- `idx_je_erp_idempotency(company_id, erp_event_kind, source_ref_id)`
- `idx_cancel_target_unique(cancels_journal_id)`
- `idx_one_cancel_per_journal(cancellation_journal_id)`

system source tuple이 있는 일부 경로와 취소 1:1 관계에는 DB 보호가 있지만
일반 사용자 request, 기초 commit, mirror, 일부 상각·감가상각·결산에는
durable request claim이 없다.

### 2.4 함수 동시성 표면

| 항목 | 현재값 |
|---|---:|
| 관련 write/call-path 함수 | 51 |
| journal/opening direct DML 함수 | 27 |
| advisory lock 사용 | 0 |
| row lock 사용 신호 | 10 |
| `ON CONFLICT` 사용 신호 | 1 |
| source/idempotency 참조 신호 | 15 |

검색 신호가 존재한다고 안전성이 증명되는 것은 아니다. 예를 들어 source
column을 단순 기록하는 것과 unique claim을 transaction 첫 단계에서
획득하는 것은 다르다.

### 2.5 Cron

| job | schedule | 범주 | 실행 이력 |
|---:|---|---|---|
| 41 | `0 0 1 1 *` | 연말 closing | 성공 이력 없음 |
| 46 | `0 21 * * *` | journal integrity | 성공 31 |
| 50 | `0 0 1 * *` | depreciation | 성공 1 |
| 51 | `10 0 1 * *` | amortization | 성공 1 |
| 67 | `20 0 1 * *` | deferred amortization | 성공 이력 없음 |

다섯 job은 모두 active이며 최근 30일 failure 이력은 0이다. 그러나 job 41과
67은 성공 이력이 없으므로 “실패 0”이 정상 실행을 증명하지 않는다.

## 3. 현재 회계 지문

검증 완료된 `erp_journal_regression_preflight_readonly.sql`에서 다음 여덟
scope의 deterministic grouped hash를 확보했다.

| scope | group rows | 기준 hash |
|---|---:|---|
| classification/global | 97 | `90235d5325500d8b93b671cf1ae7fe1e` |
| company | 28 | `97201450cbf3cea48dc47453bcd5f7d6` |
| company + accounting date | 1,159 | `166600db51c266799f7ac34a64ca7bb0` |
| company + period | 553 | `7f4c4bf5d1bd3a86e8b7157fe62c14df` |
| company + account | 256 | `18c693e64defd5bb19652f7f06366f45` |
| company + store | 61 | `c255c2378c35cd975c62a7116eda7d35` |
| company + currency | 38 | `8339c8d5c1a9420566231d8b129ec17b` |
| detail + event + lifecycle | 87 | `d558279bcc22543c4ea5477d599d1694` |

이 값은 2026-07-24 최신 독립-statement 재검증 시점의 관측값이다. 정상
운영 write로 최초 기준선보다 journal 3건과 line 6건이 증가해 hash가
바뀌었다.
따라서 한 release에서는 반드시 동일 SQL 파일을 하나의
`REPEATABLE READ, READ ONLY` transaction 안에서 실행해 같은 DB snapshot을
사용한다.

```sql
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
-- 이 transaction 안에서 preflight의 20개 SELECT를 순서대로 실행
COMMIT;
```

transaction 제어문은 배포 runner가 담당하고 preflight 파일에는 의도적으로
포함하지 않았다.

지문에서 제외할 값:

- `created_at_utc`, audit timestamp
- description, AI description
- 무작위 journal/line UUID의 row order
- JSON field order
- 승인과 무관한 최근 template metadata

지문에 포함할 값:

- 회사, 회계일, period
- 계정, store, 통화
- detail, event, origin, flow, 취소 상태
- journal/line 수
- 차변, 대변, 순액, gross activity, header amount

## 4. 문제 → 왜 문제인지 → 해결방안 → 검증방안 → TODO

### 문제 1 — 단일 합계만 비교하면 bucket 이동을 놓침

#### 왜 문제인지

전체 차변과 대변은 회사·기간·계정이 잘못 바뀌어도 동일할 수 있다.
`journal_type`을 `journal_detail_type`으로 이관하다가 분류 bucket만
달라져도 trial balance 총합은 변하지 않는다.

#### 해결방안

최소 여덟 scope를 함께 비교한다.

1. classification/global
2. company
3. company + accounting date
4. company + period
5. company + account
6. company + store
7. company + currency
8. detail + event + lifecycle

각 scope는 canonical key order, NULL sentinel, UTC date, numeric text 규칙을
고정한다.

#### 검증방안

- 데이터 변경 없는 함수/trigger release는 여덟 hash가 모두 같다.
- 기간 교정 release는 company/account/store/currency hash가 같고
  company/period hash만 승인 cohort대로 변한다.
- 분류 release는 금액 scope hash가 같고 승인된 detail/event bucket만 변한다.
- line 순서를 바꿔도 hash가 같다.

#### TODO

- [ ] pre/post 결과를 같은 release artifact에 저장
- [ ] 승인된 delta bucket manifest 형식 확정
- [ ] accounting reviewer sign-off column 추가
- [ ] hash SQL version을 artifact에 기록

### 문제 2 — 기존 기간 오류와 신규 회귀를 구분해야 함

#### 왜 문제인지

현재 cross-company period 39,047건과 candidate 0인 전표 34,733건이 있다.
절대 0을 배포 조건으로 두면 모든 release가 실패하고, 무시하면 신규 오류도
통과한다.

#### 해결방안

기간 항목은 cohort ledger를 사용한다.

- 기존 journal ID 집합의 baseline hash와 count 동결
- 배포 시점 이후 신규 journal의 위반은 0
- 기존 cohort 위반 count 증가 금지
- 교정 release는 승인된 journal ID manifest만 변경
- 교정 전후 금액·계정·store·currency 지문 불변

#### 검증방안

- 신규 cross-company/zero-candidate journal 0
- 기존 cohort 외 period 변경 0
- period-only release의 GL 금액 지문 변화 0
- period report redistribution이 승인 manifest와 정확히 일치

#### TODO

- [ ] baseline cohort snapshot 저장소 승인
- [ ] 신규 write cutoff timestamp/transaction ID 정의
- [ ] 기존 period 교정 cohort별 승인
- [ ] 2026 calendar coverage 선행

### 문제 3 — 일반 posting request의 durable idempotency가 없음

#### 왜 문제인지

canonical writer와 core에는 advisory lock이나 일반 request unique claim이
없다. client timeout 뒤 재시도하거나 두 탭에서 동시에 저장하면 payload가
같아도 두 journal이 생길 수 있다.

`description`, reference text, 최근 거래 내용은 business key가 아니므로
멱등성 근거로 사용하면 안 된다.

#### 해결방안

`PostingRequestClaim` 책임을 persistence보다 먼저 둔다. request와 source는
서로 대체 관계가 아니므로 claim 하나에 여러 key를 연결한다.

```text
PostingClaim
  company_id + input_hash + execution_plan_hash + identity_set_hash
  state: CLAIMED -> COMMITTED

PostingClaimKey[]
  request: caller_scope + request_id
  source: event_kind/source_type + source_id

PostingClaimJournal[]
  journal_id + result_role + ordinal
```

- 같은 key + 같은 payload는 기존 결과 반환
- 같은 key + 다른 payload는 conflict
- policy 변경으로 execution plan만 달라진 과거 retry는 기존 결과 반환
- 여러 key는 canonical lock order로 선점하고 unique constraint로 최종 방어
- claim과 journal aggregate·domain effect·result link는 같은 transaction
- 오류가 나면 claim을 포함해 전체 rollback하며 실패 row를 따로 남기지 않음
- claim은 journal soft-delete·취소 뒤에도 identity fact로 보존
- client가 임의로 system source를 주장하지 못함

#### 검증방안

- 순차 10회 재시도에서 journal 하나
- 동시 20회 재시도에서 journal 하나
- 같은 key·다른 payload는 명시 오류
- commit 후 network timeout 재시도는 기존 journal 반환
- 강제 line 실패 시 claim과 모든 side effect rollback

#### TODO

- [ ] user request ID 계약과 retention 확정
- [ ] source별 deterministic key 정책표
- [x] claim/key/result-link unique constraint·state machine 설계
- [ ] canonical writer v2에 additive 적용

상세 설계:
`erp_journal_posting_request_claim_plan_ko.md`

운영 미적용 초안:
`erp_journal_release2c_posting_claim_draft.sql`

읽기 전용 검증:
`erp_journal_posting_claim_preflight_readonly.sql`

canonical hash 계약:
`erp_journal_normalized_command_hash_v1_plan_ko.md`

canonical hash 읽기 전용 검증:
`erp_journal_normalized_command_preflight_readonly.sql`

policy/identity/result-role registry 운영 미적용 초안:
`erp_journal_release2b_policy_registry_draft.sql`

hash v1 synthetic golden vectors:
`erp_journal_hash_v1_golden_vectors_readonly.sql`

### 문제 4 — 취소는 unique index가 있어도 workflow race가 남음

#### 왜 문제인지

취소 1:1 unique index는 두 reversal row가 commit되는 것을 막을 수 있다.
그러나 두 transaction이 동시에 원전표와 자산·부채·선급·급여 side effect를
검사하면 한쪽이 늦게 unique violation으로 실패하기 전 불필요한 작업과
서로 다른 오류가 발생할 수 있다.

#### 해결방안

- 원전표 row를 먼저 `FOR UPDATE`
- 이미 취소되었으면 기존 reversal 반환 또는 명시 conflict
- block reason을 lock 이후 같은 snapshot에서 평가
- reversal aggregate와 양방향 FK, subledger side effect를 한 transaction
- unique index는 최종 방어선으로 유지

#### 검증방안

- 동시 취소에서 reversal 하나
- 양방향 link 1:1
- line 금액·차원 역대칭
- currency 동일
- 실패 transaction의 audit/subledger 잔여 0

#### TODO

- [ ] cancellation lock order 확정
- [x] 98 active pair 읽기 전용 golden baseline
- [ ] subledger별 cancellation fault injection
- [ ] unique violation을 domain result로 변환

### 문제 5 — 기초·mirror·상각·결산에 workflow lock이 없음

#### 왜 문제인지

현재 relevant function 중 advisory lock 사용은 0이다.

| workflow | 현재 hole | 목표 lock/unique key |
|---|---|---|
| opening commit | staging version/commit lock 없음 | `store_id` + staging version |
| mirror | source 1:1 claim 없음 | source journal 또는 company+source tuple |
| depreciation | description/예외 처리 의존 | company+asset/schedule+period |
| prepaid amortization | 동시 claim 없음 | company+prepaid contract+period |
| deferred amortization | description 중복 검사 | company+deferred contract+period |
| year-end closing | description marker | company+period+close kind |

#### 해결방안

- durable unique key가 business truth를 보장한다.
- row/advisory lock은 비싼 workflow가 중복 수행되는 것을 앞에서 막는다.
- lock key 생성은 한 private helper에서 namespace를 고정한다.
- 여러 object를 잠글 때 company → period → source 순서를 고정해 deadlock을
  방지한다.
- description은 표시용으로만 남긴다.

#### 검증방안

- 각 workflow 동시 20회 실행 결과 aggregate 하나
- retry는 동일 result identity
- 다른 company/source는 불필요하게 서로 차단하지 않음
- lock timeout과 deadlock이 없음
- 월·연 경계와 catch-up 실행에서 누락·중복 0

#### TODO

- [ ] workflow별 lock namespace와 key collision test
- [ ] opening optimistic version column 설계
- [ ] mirror pair unique constraint
- [ ] asset/contract/period source key 승인
- [ ] CloseRun unique identity 승인

### 문제 6 — Cron 성공 이력 없음과 실패 없음은 다름

#### 왜 문제인지

연 1회 job 41과 신규/미실행 job 67에는 성공 이력이 없다. 최근 failure 0은
실행되지 않았기 때문일 수 있다. 코드를 변경한 뒤 다음 연말이나 월초까지
기다리면 발견이 늦다.

#### 해결방안

- cron command hash·schedule·active·database·username을 배포 전후 비교
- 실제 cron 함수와 동일 command adapter를 dry-run 가능한 runner로 분리
- 연간 job은 비운영 fixture와 승인된 simulation date로 검증
- 월간 job은 다음 scheduled window까지 release 관찰
- cron overlap, retry, timeout, catch-up을 필수 시나리오로 둠
- job run history가 없는 경로는 production 변경 전 synthetic rehearsal 필수

#### 검증방안

- 관련 job metadata 예상 외 drift 0
- job 46 daily success timestamp가 계속 증가
- 50/51/67 다음 월간 window 성공
- 41은 연말 전 rehearsal PASS
- 같은 accounting period 재실행 시 신규 posting 0

#### TODO

- [ ] job 41 year-end simulation fixture
- [ ] job 67 첫 성공 전 deferred path release 차단
- [ ] cron command adapter별 owner와 alert
- [ ] run history retention·failure message 보안정책

### 문제 7 — 함수만 비교하면 trigger drift를 놓침

#### 왜 문제인지

현재 `journal_entries`에는 12개, `journal_lines`에는 10개의 trigger가 있다.
분류, flow, balance, audit, soft delete, opening/closed-period guard가
INSERT/UPDATE 순서에 얽혀 있다.

컬럼을 먼저 바꾸면 trigger body가 runtime에 실패할 수 있고, trigger를
재생성하면서 이름·timing·event order가 바뀌면 같은 함수라도 결과가 달라진다.

#### 해결방안

배포 artifact에 다음 hash를 포함한다.

- constraint definition
- index definition과 valid/unique 상태
- trigger definition과 enabled 상태
- trigger function definition
- write/call-path function definition
- cron command

approved change manifest에 없는 hash 변화는 중단한다.

#### 검증방안

- pre/post catalog diff가 manifest와 정확히 일치
- trigger 수·timing·events·enabled 상태 예상 외 변화 0
- column dependency scan 0 이후에만 drop
- old/new writer 양쪽 golden test 통과

#### TODO

- [ ] catalog snapshot artifact 포맷 확정
- [ ] approved object hash manifest
- [ ] trigger execution-order integration test
- [ ] `journal_type` dependency zero gate 연결

## 5. 배포 순서

### G0 — Freeze

- DB timezone, extension, schema version
- table/constraint/index/trigger/function/cron metadata hash
- active function calls와 cron run history

중단: 승인되지 않은 drift 또는 snapshot 누락.

### G1 — Accounting baseline

- 단일 `REPEATABLE READ, READ ONLY` snapshot
- strict-zero invariant
- existing-debt non-regression baseline
- 여덟 accounting fingerprint
- subledger reconciliation

중단: 설명되지 않은 non-zero 또는 fingerprint 생성 오류.

### G2 — Concurrency harness

- user/system retry
- cancellation
- opening
- mirror
- depreciation/amortization
- closing

중단: duplicate, partial commit, deadlock, unstable error.

### G3 — Cron rehearsal

- job metadata freeze
- job 41 simulation
- job 67 first-run rehearsal
- monthly overlap/catch-up

중단: 실행 이력 없는 변경 경로의 rehearsal 미완료.

### G4 — Additive deployment

- 새 claim/adapter/helper를 기존 경로 옆에 설치
- old/new shadow compare
- caller cohort canary

중단: catalog 예상 외 drift, golden/fingerprint 차이.

### G5 — Caller migration

- 앱, Edge, cron, DB caller를 release별 이관
- legacy usage 관찰
- 신규 source/idempotency coverage 확인

중단: legacy 호출자 미확인, duplicate 증가, 정상 cron 중단.

### G6 — Contract

- 우회 writer와 넓은 권한 회수
- trigger/view/RPC legacy 의존 제거
- `journal_type` 신규 write 0
- 외부 caller 0

중단: 참조 또는 usage 한 건이라도 존재.

### G7 — Column removal

별도 maintenance release에서만 수행한다.

1. fresh G0/G1 snapshot
2. 앱·Edge·BI·cron dependency 0
3. 함수→trigger→view/RPC 순으로 새 계약 전환
4. old/new result shadow 일치
5. `journal_type` column drop
6. 모든 catalog/data/fingerprint/cron gate 재실행
7. 관찰 기간 종료 후 compatibility helper 제거

## 6. 배포 후 판정

### 데이터 변경 없는 release

- 모든 strict-zero 값 0
- period existing-debt count 동일
- 여덟 fingerprint exact match
- approved catalog object만 hash 변경
- cron metadata exact match

### 데이터 변경 release

- strict-zero 값 0
- 승인 manifest 밖 journal/line 변경 0
- company/account/store/currency 금액 지문 불변
- 승인된 period 또는 detail/event bucket만 변화
- audit row와 변경 row 1:1 설명

### 즉시 rollback

- imbalance/orphan/header mismatch가 1건 이상
- cancellation mismatch가 1건 이상
- unexpected fingerprint 변화
- unexpected trigger/function/index/cron hash 변화
- duplicate business source 또는 request
- partial journal/subledger commit
- 정상 앱/cron caller 권한 오류

## 7. 회귀 테스트 매트릭스

| 영역 | 필수 사례 |
|---|---|
| 원자성 | header 후 line 실패, line 후 subledger 실패, audit rollback |
| 균형 | 정상, 불균형, 1 line, debit+credit 동시, 음수, rounding |
| 멱등 | 순차 retry, 동시 retry, timeout 후 retry, key payload conflict |
| 회사 | 타사 period/account/store/cash/debt/asset 주입 |
| 기간 | 후보 0/1/2+, 연말, 윤일, UTC 경계, reopen |
| 취소 | 정상, 동시, 이미 취소, partial settlement, closed period |
| opening | 같은 store 동시 commit, stale staging version |
| mirror | 양사 calendar 차이, 동시 retry, debt side effect 실패 |
| cron | overlap, retry, timeout, catch-up, 월·연 경계 |
| 권한 | anon, authenticated, service, owner, core/table 직접 시도 |
| 호환성 | 기존 앱 positional RPC, 신규 adapter, Edge, BI/report |

## 8. TODO

### 즉시

- [x] 현재 catalog·trigger·function·cron aggregate 감사
- [x] strict-zero와 existing-debt 기준선 분리
- [x] 여덟 fingerprint scope 정의
- [x] read-only preflight SQL 20/20 실제 실행 검증
- [x] subledger table별 reconciliation 기준선과 read-only preflight 추가
- [x] C01–C16 concurrency/fault/cron 실행 명세 작성
- [ ] 실제 Storebase 앱·Edge source caller inventory

### 구현 전

- [x] PostingRequestClaim schema·retention 초안과 preflight 9/9 작성
- [ ] PostingRequestClaim schema·retention 회계/운영 승인
- [ ] workflow별 durable source key 승인
- [ ] lock order와 timeout 정책 승인
- [ ] cron 41/67 rehearsal
- [ ] concurrency test runner 준비
- [ ] approved catalog/delta manifest 포맷

### 컬럼 삭제 전

- [ ] DB 함수·trigger·view·RPC `journal_type` 참조 0
- [ ] 앱·Edge·BI/report 참조와 runtime usage 0
- [ ] 신규 `journal_type` write 0
- [ ] 모든 writer가 canonical command 경계 사용
- [ ] 모든 concurrency·fingerprint·cron gate PASS
- [ ] exact rollback artifact와 rehearsal PASS

상세 실행 명세:
`erp_journal_concurrency_fault_runner_spec_ko.md`
