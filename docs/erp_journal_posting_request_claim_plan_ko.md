# ERP Journal PostingRequestClaim 설계·이관 플랜

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-24  
> 상태: 운영 catalog·데이터 읽기 전용 감사 완료, 변경 미적용  
> 목적: 사용자 retry와 업무 source 중복을 journal 저장 전에 원자적으로 차단

## 1. 결론

`journal_entries`의 기존 source unique index만으로는 ERP 전체의
exactly-once를 보장할 수 없다.

- 사용자 request ID를 보호하지 않는다.
- `source_ref_type`이 unique key에 없다.
- `is_deleted=false` partial index라 soft-delete 후 같은 업무 source를 다시
  생성할 수 있다.
- journal이 여러 개인 payroll/mirror/closing group을 표현하지 못한다.
- header를 저장한 뒤 unique violation이 발생하면 비싼 domain 계산과
  trigger가 이미 실행될 수 있다.

목표는 journal에 임시 컬럼을 계속 추가하는 것이 아니라, posting command의
identity를 journal보다 먼저 claim하는 별도 aggregate다.

```mermaid
flowchart LR
    A["PostingCommand"] --> B["normalize + hash"]
    B --> C["claim identity keys"]
    C --> D["validate period/classification/lines"]
    D --> E["persist journal aggregate"]
    E --> F["persist domain effects"]
    F --> G["link result journals"]
    G --> H["mark claim committed"]
```

모든 단계는 같은 PostgreSQL transaction이다.

## 2. 현재 증거

| 항목 | 현재값 |
|---|---:|
| active-finalized journals | 41,850 |
| `source_ref_id` 있음 | 78 |
| `source_ref_type` 있음 | 78 |
| `erp_event_kind` 있음 | 78 |
| ID만 있고 type 없음 | 0 |
| type만 있고 ID 없음 | 0 |
| source ID만 있고 event 없음 | 0 |
| active source tuple duplicate | 0 |
| deleted 포함 `(company,event,type,id)` duplicate | 0 |

현재 index:

```text
idx_je_erp_idempotency
  UNIQUE(company_id, erp_event_kind, source_ref_id)
  WHERE source_ref_id IS NOT NULL AND is_deleted=false
```

별도 범용 request/claim/command table은 없다. `inventory_invoice`와 `stores`에
개별 client-request unique index가 있지만 journal 전체의 공통 계약은 아니다.

## 3. 문제 → 왜 문제인지 → 해결방안 → 검증방안 → TODO

### 문제 1 — Request identity와 business source identity는 다른 개념

#### 왜 문제인지

한 사용자의 같은 버튼 retry는 `request_id`로 막아야 하고, 서로 다른
request가 같은 invoice/asset-month/payment를 가리키는 경우에는 source
identity로 막아야 한다. 둘 중 하나만 사용하면 다음 race를 놓친다.

- 같은 request ID, payload 변경
- 다른 request ID, 같은 업무 사건
- 하나의 업무 사건이 여러 journal을 만드는 posting group

#### 해결방안

claim 하나에 여러 identity key를 연결한다.

```text
PostingClaim
  claim_id
  company_id
  operation_kind
  operation_contract_version
  actor_mode / actor_id
  input_hash / input_hash_version
  execution_plan_hash / plan_hash_version
  identity_set_hash
  state: claimed | committed

PostingClaimKey[]
  request: namespace=caller_scope, value=request_id
  source:  namespace=event_kind + source_type, value=source_id
  namespace_contract_version

PostingClaimJournal[]
  claim_id
  journal_company_id
  journal_id
  result_role
  ordinal
```

같은 operation은 request key와 source key를 동시에 가질 수 있다. key의
전역 uniqueness는 `(company_id, key_kind, key_namespace, key_value)`다.
`operation_kind/result_role`은 승인된 operation contract version이
cardinality와 cross-company 허용 여부를 결정한다. claim과 key에는 사용한
계약 버전을 snapshot하여 이후 registry가 교체·retire되어도 과거 retry와
감사 기준이 바뀌지 않게 한다.

#### 검증방안

- same request + same payload는 기존 결과 반환
- same request + different payload는 `IDEMPOTENCY_PAYLOAD_CONFLICT`
- different request + same source는 기존 결과 또는 source conflict
- 하나의 key가 두 claim에 연결되는 경우 0
- 한 claim이 payroll/mirror의 여러 journal을 순서·role과 함께 반환

#### TODO

- [ ] caller_scope·event/source namespace 목록 승인
- [ ] request와 source를 모두 요구하는 workflow 목록 승인
- [ ] multi-journal result role 목록 승인

### 문제 2 — Input hash와 execution plan hash를 섞으면 정상 retry가 conflict

#### 왜 문제인지

원본 JSON text를 그대로 hash하면 key order, 숫자 표현, line order,
legacy sentinel 차이로 같은 회계 명령이 다른 hash가 될 수 있다. 반대로
금액·회사·계정 같은 중요 필드를 hash에서 빼면 다른 명령을 같은 retry로
오인한다.

또한 fiscal period, event catalog, 통화정책 같은 resolved 값까지 하나의
hash에 섞으면 정책 변경 뒤 동일한 과거 request가 conflict가 된다.

#### 해결방안

두 hash를 분리한다.

- `InputHash`: 안정화된 업무 입력과 server-derived actor. retry conflict용.
- `ExecutionPlanHash`: resolved period·classification·currency policy와
  EffectPlan. shadow/audit용.

외부 payload가 아니라 server가 만든 canonical object만 hash한다.

포함:

- company/store/accounting timestamp
- actor mode와 server-derived actor
- event/manual detail/source
- 정책과 무관하게 exact-value 정규화된 금액
- 모든 line account·debit·credit·dimension
- lifecycle operation과 reversal target
- domain effect version

정규화:

- UUID는 canonical lowercase text
- timestamp는 UTC
- InputHash numeric은 `trim_scale`로 표기만 정규화
- 승인 currency precision과 rounding은 ExecutionPlan에만 적용
- JSON object key는 정렬
- line은 의미가 같은 경우 canonical dimension/account/amount 순으로 정렬
- 완전히 동일한 duplicate line은 multiplicity를 보존

description을 저장 결과에 포함한다면 hash에도 포함한다. 표시 문구를 retry
중 바꿀 수 있게 하려면 별도 mutable metadata 계약을 먼저 승인해야 한다.

`input_hash_version`과 `plan_hash_version`을 각각 저장한다. 과거 retry는
InputHash만 비교하고, 현재 재계산한 plan이 다르더라도 기존 committed
result를 반환한다. plan 차이는 telemetry로만 관찰한다.

#### 검증방안

- JSON key order permutation hash 동일
- `100`, `100.0`, currency-normalized `100.00` hash 동일
- line order permutation hash 동일
- duplicate line 수가 바뀌면 hash 다름
- company/account/dimension/amount/description 변경 시 hash 다름
- hash version별 golden vector
- catalog/period/currency policy 변경 뒤 과거 retry 성공
- 동일 input의 과거 execution plan hash 불변

#### TODO

- [ ] canonical command serializer 명세
- [ ] 통화 precision/rounding SSOT 연결
- [ ] description 포함 정책 승인
- [ ] input/plan hash v1 golden vector 작성

### 문제 3 — Unique index만 뒤에서 확인하면 비싼 race가 남음

#### 왜 문제인지

두 transaction이 domain 계산과 validation을 끝낸 후 journal unique index에서
충돌하면 correctness는 지켜도 불필요한 lock·trigger·외부 준비 작업이
반복된다. 여러 key를 서로 다른 순서로 claim하면 deadlock도 가능하다.

#### 해결방안

모든 identity key를 canonical 문자열로 만든 뒤 hash 순서로
`pg_advisory_xact_lock`한다. advisory lock은 early serialization이고,
table unique constraint는 correctness의 최종 방어선이다.

순서:

1. keys 정규화·중복 제거
2. key hash 오름차순 transaction advisory lock
3. 기존 claim/key `FOR UPDATE`
4. identity set·payload hash 비교
5. 없으면 claim+keys INSERT
6. period/classification/line/domain validation
7. journal/domain persistence
8. journal result link
9. claim committed

exception이 발생하면 claim과 모든 결과가 함께 rollback된다. 별도
`FAILED_RETRYABLE` row를 같은 transaction 밖에 남기지 않는다.

#### 검증방안

- 20-session same-key 동시 실행 aggregate 1개
- 두 key를 반대 순서로 보낸 요청에서 deadlock 0
- claim 이후 모든 fault point에서 잔여 claim 0
- unrelated company/source는 불필요하게 block되지 않음
- advisory hash collision이 있어도 unique constraint로 correctness 유지

#### TODO

- [ ] advisory namespace seed 승인
- [ ] lock timeout과 retry backoff 정책
- [ ] C01–C03/C06/C07/C10/C11/C14 실행

### 문제 4 — Claim state를 journal lifecycle과 섞으면 재전기 위험

#### 왜 문제인지

원전표가 취소·soft-delete돼도 “그 업무 사건을 이미 처리했다”는 사실은
사라지지 않는다. claim을 active journal partial index처럼 취급하면 같은
source가 새로운 원전표로 다시 생성될 수 있다.

#### 해결방안

- claim은 append-retained identity fact다.
- journal 취소는 새 reversal event/claim으로 기록한다.
- soft-delete가 claim key를 해제하지 않는다.
- 원전표 재작성은 새 승인 event/source identity를 요구한다.
- 잘못된 request를 운영자가 삭제해 재시도하는 방식을 금지한다.
- 개인정보가 payload hash에 직접 포함되지 않도록 normalized payload
  원문은 claim table에 저장하지 않는다.

#### 검증방안

- 취소 후 original source retry는 새 original을 만들지 않음
- reversal은 original과 다른 source identity
- journal soft-delete 후 key uniqueness 유지
- claim hard-delete 권한은 일반 앱·service role에 없음

#### TODO

- [ ] claim retention/archival 기간 승인
- [ ] reversal source namespace 승인
- [ ] operator repair 절차와 dual approval

## 4. 객체 책임

| 객체 | 책임 | 금지 |
|---|---|---|
| `private.posting_claims` | command identity aggregate | business payload 저장 |
| `private.posting_claim_keys` | request/source unique keys | journal 계산 |
| `private.posting_claim_journals` | 결과 journal FK | polymorphic raw ID |
| `private.posting_identity_namespaces` | versioned request/source admission | 승인행 수정·삭제 |
| `private.posting_operation_contracts` | operation 계약 version aggregate root | role 일부만 활성화 |
| `private.posting_result_roles` | 계약 version별 cardinality·cross-company | finalized role 수정 |
| `private.claim_posting_identity_v1` | lock·compare·claim | journal INSERT |
| `private.complete_posting_claim_v1` | result link·commit state | domain 계산 |
| canonical writer | command orchestrator | client actor/source 신뢰 |
| integrity views | orphan/conflict 사후 탐지 | commit-time 예방 대체 |

## 5. 정확한 이관 순서

| Release | 작업 | 통과 조건 |
|---|---|---|
| C0 Audit | 현재 source/request/index/caller 동결 | duplicate 0 |
| C1 Schema | private claim/key/journal-link additive 설치 | 앱 영향 0 |
| C2 Shadow | 기존 command로 hash/key만 계산 | 충돌·불안정 hash 설명 |
| C3 Dual claim | source-ready cohort가 claim 후 기존 writer 호출 | 회계 결과 동일 |
| C4 Result | journal link와 committed result 반환 | timeout retry 동일 ID |
| C5 Enforce | cohort별 claim 필수화 | 신규 unclaimed posting 0 |
| C6 Coverage | payroll/cron/opening/closing/mirror 확장 | workflow coverage 100% |
| C7 Harden | claim ACL·core/table 권한 축소 | 우회 negative test PASS |
| C8 Journal index | 전체 이력 source unique 강화 검토 | deleted 포함 duplicate 0 |
| C9 Cleanup | legacy request/source 중복 로직 제거 | runtime 참조 0 |

`journal_type`, 기존 RPC signature, line classification trigger는 이 단계에서
삭제하지 않는다. Claim 이관은 분류·lifecycle 호환 계약보다 먼저 안전하게
추가할 수 있지만, caller 전환은 period·classification shadow와 함께 한다.

## 6. 검증과 중단 조건

즉시 중단:

- 같은 key가 두 claim에 연결
- same-key/same-payload가 다른 result 반환
- payload conflict가 기존 결과를 덮어씀
- header/line/domain partial commit
- claim 도입 후 회계 지문 예상 외 변화
- 기존 앱 RPC 반환형·오류형 변화
- cron/opening/payroll/mirror 정상 호출 실패

통과:

- 신규 cohort request/source coverage 100%
- unlinked committed claim 0
- linked journal missing/deleted 의미 불일치 0
- lock timeout/deadlock 0
- duplicate business source 0
- C01–C16 관련 시나리오 PASS

## 7. TODO

- [x] 기존 범용 claim 객체 부재 확인
- [x] current source tuple completeness·duplicate 0 확인
- [x] request/source 다중 key 모델 결정
- [x] soft-delete와 독립된 append-retained identity 정책 결정
- [x] InputHash와 ExecutionPlanHash 책임 분리
- [x] schema/helper additive draft SQL 작성 및 outer SQL parse
- [x] read-only preflight 9/9 운영 실행
- [x] canonical serializer/hash v1 초안과 synthetic golden vector
- [x] claim에 operation/namespace contract version snapshot 반영
- [ ] canonical serializer/hash v1 회계·운영 승인
- [ ] disposable clone에 C1 schema 설치
- [ ] inventory source-ready cohort shadow
- [ ] production 적용 전 exact rollback rehearsal

관련 실행물:

- `erp_journal_release2c_posting_claim_draft.sql`
- `erp_journal_posting_claim_preflight_readonly.sql`
- `erp_journal_normalized_command_hash_v1_plan_ko.md`
- `erp_journal_normalized_command_preflight_readonly.sql`
- `erp_journal_release2b_policy_registry_draft.sql`
- `erp_journal_hash_v1_golden_vectors_readonly.sql`

초안은 운영에 적용하지 않았다. 외부 SQL과 핵심
claim/complete PL/pgSQL 본문은 parser 검사를 통과했지만, 실제 catalog
설치·deferred trigger·동시성 동작은 disposable clone에서 검증해야 한다.
