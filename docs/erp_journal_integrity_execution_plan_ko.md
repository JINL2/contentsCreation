# Storebase 재무 무결성 실행 플랜

> 프로젝트: `atkekzwgukdvucqntryo`  
> 앱: `mystorecluade/myFinance_improved_V2`  
> 기준일: 2026-07-24  
> 상태: 운영 읽기 전용 조사와 실제 앱 호출자 감사 완료, 운영 DB 변경 없음

정확한 column → view → function → trigger → integrity registry → cron →
앱/Edge 의존성 그래프와 contract 배포 순서는
`erp_journal_dependency_dag_and_contract_order_ko.md`, 재실행 가능한 운영
읽기 전용 gate는 `erp_journal_dependency_dag_readonly.sql`을 기준으로 한다.
마지막 컬럼 contract 허용/중단 판정은
`erp_journal_contract_zero_gate_readonly.sql`을 기준으로 한다.
Supabase data-less branch replay 가능성은
`erp_supabase_branch_replay_preflight_readonly.sql`을 기준으로 한다.

## 1. 결론

`journal_type` 삭제가 첫 작업이 아니다. 먼저 모든 신규 전기를 하나의
논리적 command boundary로 모으고, 업무 상태와 장부를 같은 서버
트랜잭션에서 처리하며, 재시도가 같은 결과를 반환하도록 만들어야 한다.

목표 책임은 다음과 같다.

| 책임 | SSOT |
|---|---|
| 공개 장부 접수 | `insert_journal_with_everything_utc` |
| 검증된 Aggregate 저장 | `private._journal_write_core` |
| ERP 이벤트 → 상세 유형 | `erp_event_catalog` |
| 상세 유형 메타데이터 | `journal_detail_types` |
| 전기 시점 확정 분류 | `journal_entries.journal_detail_type` |
| 요청·업무 출처 멱등성 | private PostingRequestClaim |
| 즉시 commit 차단 | FK/CHECK/UNIQUE/constraint trigger + writer policy |
| 사후 drift 탐지 | `integrity_check_registry` + reconciliation/cron |

여기서 “writer 하나”는 거대한 함수 하나를 뜻하지 않는다.
공개 접수점과 실제 persister는 하나씩 유지하고, 정규화·권한·기간·분류·통화·
멱등성 검증은 SRP를 지키는 private 객체/함수로 분리한다.

### 1.1 검수기와 백필의 정확한 순서

검수기를 먼저 만드는 방향이 맞다. 다만 “백필 먼저”는 모든 row를 곧바로
UPDATE한다는 뜻이 아니다. 다음 순서를 지킨다.

1. **Evidence validator**: 현재 상태의 count/hash/dependency를 읽기 전용으로
   고정한다.
2. **Preventive validator**: 새 writer가 잘못된 row를 더 만들지 못하도록
   additive shadow 검증을 붙인다.
3. **Candidate classifier**: 자동 수정 가능, 회계 승인 필요, 불명확으로
   후보를 나눈다.
4. **Correction proposal**: 변경 전/후 값, 근거, 영향 row, 금액 hash,
   rollback key를 만든다.
5. **Approved backfill**: 격리 branch에서 먼저 실행하고, 운영에서는 승인된
   작은 batch만 적용한다.
6. **Writer/read cutover**: 신규 경로를 canonical contract로 전환한다.
7. **Observe**: legacy 신규 쓰기와 runtime read가 0인지 관찰한다.
8. **Contract**: 마지막 독립 release에서만 `DROP ... RESTRICT`를 실행한다.

현재 데이터별 판단:

| 대상 | 현재 | 백필 판단 |
|---|---:|---|
| active `journal_detail_type` 누락 | 0 | 대량 백필 불필요 |
| event/detail 불일치 | 테스트 회사 3건 | 원 생성 경로 검토 전 자동 수정 금지 |
| active legacy `journal_type` 값 | 131 | NULL 백필 금지; 해석 coverage와 신규 write 0이 gate |
| `journal_detail_types.erp_event_kind` | 2 | catalog에 이미 존재하므로 데이터 백필 없이 consumer 전환 |
| cross-company `period_id` | 39,047 | 별도 회계 승인 correction release |
| null `period_id` | 2,762 | 별도 회계 승인 correction release |

`journal_type`의 기존 131개 값은 과거 상태를 설명하는 evidence다. 컬럼 삭제
전에 억지로 NULL로 만들 이유가 없다. 필요한 것은 다음 세 가지다.

- 모든 과거 row가 canonical detail/lifecycle policy로 해석 가능할 것
- cutover 이후 신규 legacy write가 0일 것
- DB/app/Edge/BI/runtime reference가 0일 것

반대로 period, 통화, event/detail 불일치처럼 회계 결과를 바꾸는 수정은
컬럼 정리와 섞지 않고 별도 correction ledger와 승인을 거친다.

## 2. 실제 앱 의존성 기준선

### 2.1 공개 writer 호출자

앱에서 `JournalRpc.journalInsert`를 직접 호출하는 파일은 8개다.
`sales_journal_repository_impl.dart`는 매출과 COGS를 두 번 호출하므로
실제 call site는 9개다.

| 코호트 | 현재 형태 | 핵심 위험 | 목표 |
|---|---|---|---|
| create_transaction | 단일 writer | request/source/event 미전송 | 안정된 request UUID와 event 전송 |
| debt_control | 별도 debt line builder | create_transaction과 회계 규칙 중복 | 공통 PostingCommand/line VO 사용 |
| journal_input | 단일 writer | 명시 분류 없이 추론 의존 | manual detail 또는 명시적 inference provenance |
| cash_location | FX 조정 전표 | cash_ending과 구현 중복 | 공통 `cash.fx_translation` command |
| cash_ending | 30초 timeout | 서버 성공 후 client timeout 시 중복 재시도 | ending snapshot/command UUID로 replay |
| sale_product fallback | 매출 후 COGS 순차 전기 | 첫 전표만 commit될 수 있음 | invoice RPC 안에서 두 결과를 원자적 전기 |
| stock_count | 재고 반영 후 장부 별도 호출 | “stock applied, book missing”을 정상 설계로 허용 | submit RPC 내부에서 함께 commit |
| cost method/reconcile | store별 순차 전기 | 일부 store만 commit, 재실행 시 중복 가능; 현재 stable run UUID 없음 | DB가 발급한 reset/reconcile run UUID 단위 서버 orchestration |

앱의 `JournalRpcParams`는 현재 11개 key만 보낸다. 운영 함수는 이미
`p_erp_event_kind`, `p_source_ref_id`, `p_source_ref_type`을 포함한 15개
인자를 가진다. 따라서 우선순위는 새 overload를 만드는 것이 아니라 기존
함수 계약을 그대로 유지하면서 앱의 중앙 parameter object가 이 세 필드를
안전하게 보내도록 확장하는 것이다.

단, request UUID는 호출 직전에 매번 새로 만들면 안 된다. 사용자 command가
생성될 때 한 번 만들고 성공/실패가 확정될 때까지 같은 값을 재사용해야 한다.
이미 존재하는 `invoiceId`, `sessionId`는 새 UUID보다 우선하는 domain SSOT다.
원가 reset은 현재 timestamp만 반환하므로 DB가 stable `reset_run_id`를
발급·반환하도록 계약을 먼저 확장한다.

### 2.2 실제 reader

- transaction history와 finance dashboard는 `rpc_txn_history_list`의
  `detail_type`을 이미 소비한다.
- `v_txn_entry_summary`는 `journal_detail_type`을 사용한다.
- cash-location `JournalFlowModel`은 아직 JSON `journal_type`을 읽지만,
  현재 수동 검색에서 그 domain property를 실제 판단에 쓰는 코드는 없었다.
- `get_location_stock_flow_v2_utc`,
  `cash_ending_get_location_stock_flow`,
  `get_transaction_by_journal_id`,
  `rpc_txn_history_summary`는 DB 함수 본문에서 여전히 `journal_type`을
  읽는다.

따라서 앱 주 거래내역은 canonical detail 쪽으로 상당 부분 이동했지만,
cash-flow/detail/summary DB reader를 먼저 교체하지 않고 컬럼을 삭제하면
화면과 RPC가 깨진다.

### 2.3 테스트 계약

`journal_rpc_params_test.dart`는 wire key를 정확히 11개로 고정한다.
앱 contract를 14개 key로 확장할 때 이 테스트는 의도적으로 실패해야 하며,
DB 15-인자 signature와 함께 갱신해야 한다. 새 overload를 추가하면
PostgREST의 overload 선택 모호성이 생길 수 있으므로 금지한다.

## 3. 문제 → 왜 문제인지 → 해결방안 → 검증방안 → TODO

### 문제 P0-1 — 업무 반영과 장부 반영이 원자적이지 않음

#### 왜 문제인지

- 매출 fallback은 매출 전표 후 COGS 전표를 별도 RPC로 작성한다.
- stock count는 재고 submit 성공 후 장부를 별도 작성한다.
- 원가방식 변경과 재고 정산은 store별 전표를 순차 작성한다.
- 일부 실패를 catch하고 업무 성공을 유지하는 코드가 실제로 있다.

이는 재무 시스템에서 허용할 수 없는 partial commit을 정상 경로로 만든다.
사후 reconciliation은 최후의 탐지 통제이지 commit 원자성의 대체물이 아니다.

#### 해결방안

- invoice, stock-count, cost-reset 같은 업무 RPC가 같은 DB transaction 안에서
  private posting orchestrator를 호출한다.
- 다중 전표는 하나의 claim에 `sale`, `cogs`, `mirror`, `adjustment` 같은
  versioned result role로 묶는다.
- Flutter의 후속 journal 호출은 서버 응답의 `journal_posted/result_ids`를
  소비하는 compatibility fallback으로만 남겼다가 제거한다.
- attachment/storage 업로드는 DB transaction 밖이므로 별도 상태와 재시도
  outbox로 관리한다.

#### 검증방안

- 각 DML 지점 직후 fault injection을 넣어 업무 row와 모든 전표가 전부
  commit되거나 전부 rollback되는지 확인한다.
- 매출 전표 성공/COGS 실패, stock submit 성공/journal 실패 상태가
  생성 불가능해야 한다.
- 같은 invoice/session/reset run을 재시도하면 같은 journal set을 반환해야 한다.

#### TODO

- [ ] sale v8 server-posting 경로와 fallback 사용률 계측
- [ ] sale+COGS를 한 claim/result set으로 고정
- [ ] `inventory_submit_session_v5` 안으로 full-count 전기 이동
- [ ] cost reset/reconcile을 run UUID 단위 서버 RPC로 이동
- [ ] client의 “실패를 무시하고 성공 유지” 코드를 compatibility 기간 후 제거

### 문제 P0-2 — timeout·중복 클릭·재실행에 대한 멱등성이 없음

#### 왜 문제인지

`cash_ending`에는 30초 timeout이 있다. timeout은 DB rollback을 의미하지
않는다. 서버가 commit한 직후 응답만 유실되면 사용자는 다시 실행하고 같은
전표가 중복 생성될 수 있다. UI의 `isSubmitting`은 process 재시작, 네트워크
재시도, cron 중복 실행을 막지 못한다.

#### 해결방안

- current 15-arg writer의 `p_source_ref_type/id`를 먼저 사용한다.
- 앱 command마다 stable UUID를 생성하고 command 상태에 보관한다.
- invoice/session/reset 같은 domain row UUID는 source identity로 사용한다.
- PostingRequestClaim은 정규화된 input hash와 execution-plan hash를 별도로
  저장하고, 같은 identity+같은 input은 replay, 다른 input은 conflict 처리한다.
- namespace와 result-role contract는 version snapshot을 claim에 보존한다.

#### 검증방안

- 순차 2회, 동시 100회, timeout 후 재호출이 모두 같은 journal set을 반환한다.
- 같은 identity로 금액·라인·회사 중 하나를 바꾸면 안정된 conflict code로
  실패한다.
- registry contract가 retired된 뒤에도 과거 committed claim은 replay된다.

#### TODO

- [ ] 코호트별 `source_ref_type` namespace와 owner module 승인
- [ ] Flutter command/request UUID 생명주기 설계
- [ ] `JournalRpcParams`에 event/source 3필드 추가
- [ ] exact wire-key test를 14개 계약으로 갱신
- [x] 합성 payload claim/replay/conflict/16-session concurrency 통합 테스트

### 문제 P0-3 — fiscal period가 회사와 무관하게 선택될 수 있음

#### 왜 문제인지

활성 finalized journal 기준 조사에서 period company 일치는 41건뿐이고,
cross-company 39,047건, null 2,762건이었다. 현재 core의 period selector가
company 조건을 빠뜨린 것이 직접 원인 후보다. 잘못된 `period_id`는 결산,
재개방, 감사 trail의 회사 경계를 무너뜨린다.

#### 해결방안

- 신규 전기는 `(company_id, accounting_date)`로 단 하나의 open period를
  resolve한다.
- 0개/2개 이상이면 전기 전체를 실패시킨다.
- 과거 데이터는 자동 UPDATE하지 않고 correction proposal과 승인 ledger로
  분리한다.

#### 검증방안

- 신규 전표의 period company mismatch/null이 0이어야 한다.
- 경계일, timezone 자정, closed/locked/reopened period를 전수 시험한다.
- 과거 correction 전후 journal/line 금액 지문은 같아야 한다.

#### TODO

- [x] Release 2A company-aware period resolver를 로컬 PG18 격리 환경에 설치
- [ ] 현재 writer에 open/closed lifecycle guard와 함께 shadow 연결
- [ ] 39,047건 correction 후보를 회사·연도·기간별 집계
- [ ] 자동 수정 가능/회계 승인 필요/불명확 세 그룹으로 분류
- [ ] 승인 전 운영 row UPDATE 금지

### 문제 P1-1 — 분류 SSOT가 중복됨

#### 왜 문제인지

`journal_type`, `journal_detail_type`, `journal_detail_types.erp_event_kind`,
`erp_event_catalog`, line trigger inference가 동일하거나 겹치는 사실을
소유한다. `journal_type`은 lifecycle, 업무 분류, validation 예외를 한 컬럼에
섞어 SRP와 DRY를 모두 위반한다.

#### 해결방안

분류 우선순위를 고정한다.

1. ERP event가 있으면 `erp_event_catalog` 매핑을 강제한다.
2. 허용된 manual command는 명시 `journal_detail_type`을 보존한다.
3. 둘 다 없을 때만 완성된 전체 line 집합으로 한 번 추론한다.
4. 과거 전표의 stored detail은 이력 snapshot으로 보존한다.

`journal_detail_types`는 메타데이터만 소유하고 event mapping을 제거한다.
line별 header rewrite trigger는 compare-only 기간 후 제거한다.

#### 검증방안

- 활성 event마다 정확히 하나의 활성 detail이 결정된다.
- 같은 입력·라인 순서 permutation은 같은 detail/provenance를 만든다.
- 명시 manual detail은 line trigger가 덮어쓰지 않는다.
- 구/신 resolver shadow diff가 승인된 예외 외에는 0이다.

#### TODO

- [ ] event catalog-only resolver
- [ ] manual selectable detail policy
- [ ] provenance `event_catalog|manual_explicit|line_inference|legacy_snapshot`
- [ ] line trigger compare-only 전환
- [ ] `journal_detail_types.erp_event_kind` 참조 0 확인 후 제거

### 문제 P1-2 — `journal_type`을 먼저 삭제하면 live reader가 깨짐

#### 왜 문제인지

DB 함수와 view, trigger가 아직 legacy 컬럼을 읽는다. 앱에서도 cash-flow
parser가 key를 읽는다. property가 현재 UI 판단에 쓰이지 않는다는 사실은
DB 함수 본문 삭제 가능의 증거가 아니다.

#### 해결방안

- cash-flow/detail/summary reader에 canonical field를 additive로 추가한다.
- 앱 parser는 `journal_detail_type` 우선, legacy fallback 순서로 전환한다.
- compatibility projection은 private helper 하나만 사용한다.
- DB body, 앱, Edge, BI, runtime usage가 모두 0이 된 마지막 maintenance
  release에서만 `journal_type`을 삭제한다.

#### 검증방안

- 기존 JSON key/type/pagination golden payload가 유지된다.
- canonical/legacy reader의 journal ID·금액 집합이 같다.
- catalog scan과 source scan이 0이고 최소 월말 관찰 기간을 통과한다.

#### TODO

- [x] 25개 function/5개 view/trigger/registry/cron 의존성 기준선과 이관 코호트
- [ ] 각 routine의 owner와 구체 replacement 구현
- [ ] cash-flow parser additive 전환
- [ ] summary/detail RPC shadow compare
- [ ] Edge/BI/released client version usage 확인
- [ ] 별도 contract release에서만 column 제거

### 문제 P1-3 — 통화·금액 정책이 암묵적임

#### 왜 문제인지

core는 `p_base_amount`를 사용하지 않고 회사 base currency와 환율 1을 고정한다.
VND에도 소수 금액이 존재하고 회사 base currency가 null인 데이터도 있다.
앱은 `double`과 0.01 tolerance를 공통 사용하므로 VND/KRW/USD의 정책을
구분하지 못한다.

#### 해결방안

- 회사·통화·유효일·version별 accounting policy registry를 둔다.
- InputHash는 정책 반올림 전에 canonical raw numeric을 사용한다.
- ExecutionPlan에서만 ledger/settlement/exchange scale을 적용한다.
- 승인된 policy는 immutable하고 변경은 새 version으로 추가한다.

#### 검증방안

- VND/KRW/USD 및 음수/half tie/큰 수/아주 작은 수 golden vector
- debit=credit, source amount×rate=base amount reconciliation
- policy version 변경 후 과거 claim replay 결과 불변

#### TODO

- [ ] 회사별 base currency null 111건 정책 결정
- [ ] 통화별 scale/rounding 승인
- [ ] `p_base_amount` 제거 또는 실제 reconciliation 책임 확정
- [ ] Flutter money VO를 binary double에서 decimal string/value object로 전환

### 문제 P2-1 — schema history가 현재 checkout에서 재현되지 않음

#### 왜 문제인지

운영 `supabase_migrations`에는 canonical version 2,567건이 있으나 현재 앱
checkout의 migration SQL은 72개뿐이다. 운영 history의 statement payload는
약 6.28 MB다. 2026-07-24 두 번째 data-less 진단 branch는
`CREATING_PROJECT → RUNNING_MIGRATIONS → MIGRATIONS_FAILED`를 재현했고 즉시
삭제했다. CLI는 branch 접속정보와 최종 상태만 제공하고 실패 SQL은 제공하지
않았으며, in-app browser의 dashboard session은 다시 로그인이 필요한
상태였다.
이는 production schema와 repository migration history가 하나의 SSOT가
아니라는 배포 위험이다.

#### 해결방안

- 운영 migration history는 임의 repair하지 않는다.
- 먼저 schema-only baseline을 생성하고 민감 데이터 없는 로컬/격리 DB에서
  완전 재생한다.
- 2,567개 과거 migration을 data-less DB에 그대로 재생하는 경로와,
  검토된 schema-only baseline + 이후 migration 경로를 분리한다.
- 이후 모든 DDL은 timestamp migration 파일로만 관리한다.
- branch 생성이 green이 되기 전에는 branch merge/push를 사용하지 않는다.

#### 검증방안

- 빈 DB에서 baseline + 모든 후속 migration이 `ON_ERROR_STOP=1`로 통과한다.
- schema diff가 승인된 제외 목록 외에는 0이다.
- 새 data-less branch가 `FUNCTIONS_DEPLOYED`까지 도달한다.

#### TODO

- [ ] Supabase branch migrate 실패 로그 확보 또는 support ticket
- [ ] production schema-only baseline 산출 절차 승인
- [ ] repo 72개 파일과 운영 2,567 migration history의 ownership 정리
- [ ] fresh database rebuild CI 추가
- [x] 최소 로컬 PG18에서 Release 2A/2B/2C 설치·오류경로 검증
- [ ] 전체 schema baseline/branch green 후 Release 2A/2B/2C 재검증

## 4. 릴리스 순서

### Phase 0 — 동결·관찰성

- writer/RPC/column dependency inventory를 CI artifact로 고정한다.
- operation/source/request/result-role telemetry를 추가한다.
- 운영 DDL은 하지 않는다.

### Phase 1 — 재현 가능한 테스트 기반

- schema-only baseline을 만든다.
- fresh DB rebuild와 data-less branch를 green으로 만든다.
- Release 2A/2B/2C SQL의 정적·설치 검증을 완료한다.

### Phase 2 — additive control plane

- company-aware period resolver
- policy/identity/operation/result-role registries
- canonical adapter
- PostingRequestClaim
- 기존 writer signature/return type은 유지

### Phase 3 — 앱 direct writer 코호트

- `JournalRpcParams`에 기존 DB 인자 3개를 노출한다.
- create_transaction, debt, manual journal, cash adjustment 순으로 stable
  identity/event를 보낸다.
- old client는 계속 11개 key로 호출할 수 있어야 한다.

### Phase 4 — domain atomic orchestration

- sale/invoice
- stock count
- cost method reset/reconcile
- payroll/depreciation/prepaid/deferred/cron

각 업무 RPC 내부에서 동일한 private posting orchestrator를 호출한다.

### Phase 5 — classification/reader migration

- event catalog SSOT와 full-line resolver 전환
- canonical reader additive 배포
- 앱/Edge/BI 이관
- legacy projection usage 관찰

### Phase 6 — contract

- direct DML/core 우회 권한 제거
- 사용되지 않는 inference/header rewrite trigger 제거
- legacy `journal_type` 참조 0을 재확인
- 별도 maintenance window에서 컬럼 제거

## 5. 배포 게이트

| Gate | 통과 조건 |
|---|---|
| G0 Safety | 운영 DDL/DML 0, 백업·rollback artifact 존재 |
| G1 Syntax | Release 2A/2B/2C parse + PG18 최소 설치·오류경로 PASS |
| G2 Rebuild | fresh DB와 data-less branch 생성 PASS |
| G3 Contract | old 11-key client와 new 14-key client 동시 호환 |
| G4 Idempotency | same request/source 동시 100회 → journal set 1개 |
| G5 Atomicity | 모든 fault point에서 all-or-nothing |
| G6 Accounting | 회사·기간·통화·차원·차대변·보조부 reconciliation 0 차이 |
| G7 Security | forged company/user/source 차단, public/private grant 검증 |
| G8 Shadow | 구/신 결과 diff가 승인된 예외 외 0 |
| G9 Contract | DB/app/Edge/BI/runtime legacy ref 0 + 월말 관찰 완료 |

## 6. 즉시 실행 TODO

- [x] 운영 DB와 실제 Flutter writer/reader inventory
- [x] DRY/SRP/SSOT 목표 구조
- [x] canonical input/hash, policy registry, posting claim SQL 초안
- [x] 최신 SQL outer parse 재검증
- [x] data-less Supabase branch 안전 시도 및 실패 branch 삭제
- [x] 로컬 PG18 최소 DB에 Release 2A/2B/2C 설치
- [x] registry/claim 불변성·retirement replay·교차회사 차단 검증
- [x] 동일 request 16-session exactly-once 검증
- [x] PG15/PG18 synthetic hash golden vector 일치 검증
- [ ] schema rebuild 경로 복구
- [ ] 전체 Storebase baseline을 재현한 fresh DB/branch에 재설치
- [ ] policy/namespace/operation seed 승인
- [ ] app 14-key compatibility 구현
- [ ] manual direct writer 코호트 shadow rollout
- [ ] sale/stock/cost domain 원자성 이관
- [ ] legacy reader 이관
- [ ] 관찰 기간 후 `journal_type` 제거

## 7. 2026-07-24 격리 검증 결과

운영 DB에는 DDL/DML을 실행하지 않았다. Homebrew PostgreSQL 18의 임시
클러스터에 Supabase API 역할과 필요한 최소 parent table만 만들고 다음을
실행했다.

- Release 2A/2B/2C 네 초안 설치
- 기간 회사 격리, 경계일, 윤일, 0건/중복 후보 fail-closed
- finalized registry/result role/committed claim 불변성
- 불완전 claim의 deferred rollback과 claim+journal 원자 commit
- 동일 payload replay, 다른 payload 충돌, policy retirement 뒤 과거 replay
- 교차회사 result 차단
- 동일 request 16개 동시 세션에서 claim/key/journal 각각 정확히 1건
- PG15 운영 읽기 전용 합성식과 PG18의 InputHash/PlanHash golden 일치

검증 중 초안 오류 두 종류를 수정했다.

1. golden vector의 `to_char` 포맷에만 있던 불필요한 역슬래시를 실제
   canonical adapter 포맷과 일치시켰다.
2. Release 2A와 Release 1 오류 경로의 잘못된
   `pg_catalog.coalesce(...)`를 PostgreSQL 특수 구문 `coalesce(...)`로
   수정했다.

재현 명령은 `docs/run_erp_journal_release2abc_minlab.sh`다. 다만 이것은
전체 Storebase schema rebuild를 대신하지 않는다. Release 2A도 현재는
회사 범위의 구조적 resolver일 뿐이며, period open/closed/locked/reopened
상태 SSOT와 현재 writer 연결은 아직 남아 있다.
