# ERP Journal 동시성·Fault Injection·Cron Rehearsal 실행 명세

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-24  
> 상태: 실행 명세 작성, 운영 실행 금지  
> 목적: canonical writer와 모든 domain posting이 exactly-once·원자성·
> deadlock-free 조건을 만족하는지 비운영 복제 환경에서 증명

## 1. 결론

현재 운영 구조는 회계 균형은 유지하지만 일반 posting request의
exactly-once를 증명하지 못한다.

| 현재 증거 | 결과 |
|---|---:|
| 관련 write/call-path 함수 | 51 |
| journal/opening direct DML 함수 | 27 |
| advisory lock | 0 |
| row-lock signal | 10 |
| `ON CONFLICT` signal | 1 |
| active-finalized source tuple | 78 / 41,850 |
| cancellation pair | 98, 현재 비대칭 0 |

따라서 운영 데이터에 동시 INSERT를 실행해보는 방식은 허용하지 않는다.
비운영 clone에서 두 개 이상의 독립 DB session을 실제로 겹쳐 실행하고,
의도된 각 fault point에서 transaction을 실패시켜 잔여 데이터가 0인지
증명해야 한다.

## 2. 문제 → 왜 문제인지 → 해결방안 → 검증방안

### 문제 1 — 순차 retry 테스트는 concurrency를 증명하지 못함

#### 왜 문제인지

한 session에서 같은 RPC를 여러 번 호출하면 두 transaction이 동시에
unique check를 통과하는 race, lock wait, deadlock을 재현하지 못한다.

#### 해결방안

runner는 최소 두 개, 기본 20개의 독립 connection을 사용한다.

```text
prepare fixture
  └─> session 1..20 BEGIN
       └─> barrier READY
            └─> simultaneous RPC
                 └─> barrier BEFORE COMMIT
                      └─> commit/rollback policy
                           └─> invariant verification
```

각 session은 같은 request key와 동일 payload, 같은 key와 다른 payload,
서로 다른 key를 별도 case로 실행한다.

#### 검증방안

- 같은 key·같은 payload: aggregate 1개, 모든 caller가 같은 result identity
- 같은 key·다른 payload: 최초 1개, 나머지는 deterministic conflict
- 다른 key: 불필요한 상호 blocking 없이 모두 성공
- deadlock 0, lock timeout 0

### 문제 2 — SQL exception만으로 외부 side effect rollback을 보장할 수 없음

#### 왜 문제인지

DB transaction은 table write를 rollback하지만 HTTP/Edge/알림 호출은
자동 rollback하지 않는다. 운영에서 fault test를 실행하면 테스트
notification이나 webhook이 외부로 전송될 수 있다.

#### 해결방안

비운영 clone은 다음 조건을 먼저 만족해야 한다.

- cron 전부 pause 또는 별도 database로 격리
- HTTP/Edge/webhook trigger는 stub endpoint로 교체
- email·FCM·결제·OCR 등 외부 side effect 차단
- production credential 없음
- fixture company/store/user는 synthetic ID만 사용
- test 종료 시 schema/database 폐기 가능

fault injection은 production 함수에 임의 sleep을 넣지 않는다. 비운영
test adapter가 transaction-local test setting을 읽어 명시된 지점에서
exception을 발생시킨다.

```text
AFTER_REQUEST_CLAIM
AFTER_HEADER
AFTER_FIRST_LINE
AFTER_ALL_LINES
AFTER_DOMAIN_EVENT
AFTER_SCHEDULE_CLAIM
AFTER_REVERSAL
BEFORE_AUDIT
BEFORE_COMMIT
```

#### 검증방안

각 fault point마다 다음 잔여가 모두 0이어야 한다.

- incomplete request claim
- header-only journal
- 일부 line
- schedule-only occurrence
- journal 없는 domain event
- projection만 갱신된 domain row
- 한쪽만 존재하는 mirror/reversal link
- rollback되지 않은 audit row

### 문제 3 — workflow마다 lock 순서가 다르면 deadlock이 생김

#### 왜 문제인지

취소는 journal을 먼저 잠그고 settlement는 debt를 먼저 잠그는 식으로
서로 다른 순서를 사용하면 두 workflow가 교차할 때 deadlock이 발생한다.

#### 해결방안

모든 PostingContract가 다음 순서를 공유한다.

1. durable request/source claim
2. company·period policy 확인
3. aggregate root lock
   - journal cancellation이면 original journal
   - domain posting이면 debt/asset/contract/salary/opening staging
4. 연관 aggregate는 `(object_type, object_id)` 정렬 순서
5. schedule/payment/domain occurrence claim
6. journal header와 lines
7. domain event와 projection
8. relationship link와 audit

cross-company mirror는 두 company/source key를 UUID 정렬 순서로 claim한다.
한 transaction에서 여러 asset/debt를 처리할 때도 ID 정렬 후 lock한다.

#### 검증방안

- cancel↔settlement, impairment↔depreciation, disposal↔depreciation 경쟁
- opening commit↔staging update 경쟁
- mirror A→B와 B→A 동시 실행
- payroll group↔salary cancel 경쟁
- 100회 반복에서 deadlock·unstable error 0

## 3. 필수 시나리오

| ID | workflow | 병렬도 | fault/retry | 통과 조건 |
|---|---|---:|---|---|
| C01 | canonical user posting | 20 | same key/same payload | journal 1, result ID 1 |
| C02 | canonical user posting | 20 | same key/different payload | success 1, conflict 19 |
| C03 | canonical writer | 1×모든 지점 | line/domain 강제 실패 | aggregate 잔여 0 |
| C04 | cancel | 20 | same original | reversal 1, link 1:1 |
| C05 | opening commit | 20 | same store/version | commit group 1 |
| C06 | mirror | 20 | same source | 양사 pair 1, debt 대칭 |
| C07 | depreciation | 20 | same asset/month | occurrence/journal 1 |
| C08 | prepaid amortization | 20 | same contract/month | occurrence/journal 1 |
| C09 | deferred amortization | 20 | same contract/month | occurrence/journal 1 |
| C10 | debt settlement | 20 | same payment key | payment/reversal projection 일치 |
| C11 | payroll group | 20 | same employee/period | salary/group journal 1 |
| C12 | impairment↔depreciation | 10+10 | same asset | 승인 lock 순서, 이중 측정 0 |
| C13 | disposal↔depreciation | 10+10 | same asset | 처분 후 posting 0 |
| C14 | year-end close | 20 | same company/period/kind | CloseRun 1 |
| C15 | unrelated companies | 20 | distinct keys | 불필요한 serialization 0 |
| C16 | network timeout retry | 2단계 | commit response 유실 | 기존 result 반환 |

## 4. 시나리오별 회계 assertion

모든 case는 성공 여부와 별개로 다음 공통 assertion을 실행한다.

### Strict zero

- active journal orphan header/line = 0
- active line 수 2 미만 journal = 0
- journal debit-credit imbalance = 0
- header total-line debit mismatch = 0
- duplicate business/source/request key = 0
- cancellation relationship·currency·dimension antisymmetry mismatch = 0
- schedule row와 journal missing/company/store/amount mismatch = 0
- domain event와 journal orphan = 0

### Exact count

```text
request claim       expected 1
posting aggregate   expected 1
journal header      expected N(contract)
active journal line expected N(contract)
domain occurrence   expected 1
audit outcome       expected 1 final result
```

### Non-regression

- company/account/store/currency fingerprint 예상 외 변화 0
- period·detail/event bucket은 fixture manifest에 선언된 delta만 허용
- 기존 production-derived historical debt는 clone baseline보다 증가하지 않음

## 5. Cron rehearsal

### Job 41 — year-end closing

현재 성공 이력이 0이므로 다음 fixture가 필수다.

- 12개월 open period와 year-end period
- 수익·비용·owner withdrawal 잔액
- 이미 closing된 company
- closing marker가 일부만 있는 실패 복구 상태
- 같은 company/year 동시 20회 실행

통과 조건:

- CloseRun identity 1개
- closing journal 집합 정확히 1개
- 재실행 신규 journal 0
- 다음 회계연도 opening 영향이 승인 fixture와 일치
- closed period 우회 0

### Job 50/51/67 — monthly schedules

각 domain에 다음 contract fixture를 둔다.

- 아직 미도래
- 이번 달 1회 도래
- 여러 달 catch-up
- 마지막 잔액
- 이미 posting됨
- 취소됨
- inactive/disposed/impaired
- 동일 월 overlap 20회

job 67은 운영 성공 이력이 0이고 deferred 운영 row도 0이므로 synthetic
golden fixture 없이는 배포 승인할 수 없다.

통과 조건:

- 미도래 신규 posting 0
- 도래 occurrence 정확히 1
- catch-up month별 정확히 1
- 재실행 신규 posting 0
- 마지막 잔액 이후 posting 0
- schedule↔journal↔domain projection 일치

## 6. Runner artifact

한 실행은 다음 metadata와 결과를 하나의 외부 release artifact에 저장한다.
운영 DB maintenance table에 test payload를 저장하지 않는다.

```text
run_id
source commit / migration set
database clone identity
catalog hash manifest
fixture manifest hash
scenario ID
connection count
barrier timestamps
result identity set
SQLSTATE/error class set
lock wait/deadlock count
strict-zero results
eight accounting fingerprints
approved delta manifest
cron command hashes
reviewer / approval
```

## 7. 구현 순서

| 단계 | 작업 | 통과 조건 |
|---|---|---|
| T0 | disposable Supabase branch/clone 준비 | 외부 side effect 0 |
| T1 | synthetic company/calendar/account fixture | production ID 0 |
| T2 | two-session barrier runner | C01 smoke 재현 |
| T3 | transaction-local fault adapter | 모든 fault point 동작 |
| T4 | request/source claim 구현 | C01–C03 PASS |
| T5 | workflow lock order 적용 | C04–C16 deadlock 0 |
| T6 | cron dry-run adapter | 41/50/51/67 rehearsal PASS |
| T7 | pre/post fingerprint artifact | 승인 외 delta 0 |
| T8 | CI gate 연결 | 실패 시 배포 차단 |

## 8. TODO

- [x] 현재 lock·unique·source coverage 읽기 전용 감사
- [x] strict-zero·fingerprint·cron baseline 20/20 재실행
- [x] 동시성/fault/cron 시나리오와 assertion 확정
- [ ] disposable branch/clone 생성 권한과 lifecycle 승인
- [ ] 외부 HTTP/notification stub 정책 확정
- [ ] synthetic accounting fixture 작성
- [ ] two-session barrier runner 구현
- [ ] transaction-local fault adapter 구현
- [ ] `PostingRequestClaim` schema/retention 승인
- [ ] workflow별 source key와 lock namespace 승인
- [ ] C01–C16 실행
- [ ] job 41/67 synthetic rehearsal
- [ ] release artifact와 CI blocking gate 연결

현재 운영 함수는 C01–C03의 durable user-request claim 조건을 충족하지
않으므로 테스트를 실행하기 전부터 release readiness는 FAIL이다. 이는
현재 데이터가 손상됐다는 뜻이 아니라, 동시 retry에서 중복되지 않는다는
증거가 아직 없다는 뜻이다.
