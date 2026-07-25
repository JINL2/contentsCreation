# Storebase 장부 의존성 DAG와 Contract 배포 순서

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-24  
> 상태: 운영 catalog/data 읽기 전용 기준선, 운영 변경 없음  
> 실행 원칙: `expand → shadow → migrate → observe → contract`

## 1. 결론

`journal_type`을 `journal_detail_type`으로 일괄 치환하면 안 된다.
`journal_type`은 현재 다음 서로 다른 책임을 한 컬럼에 섞어 갖는다.

1. `opening`, `closing`의 lifecycle 및 특권 작업 표시
2. `sale`, `purchase`, `general`, `adjustment`의 업무 분류
3. store 필수 여부와 line 필수 여부의 예외
4. closed-period guard의 예외
5. reader/filter/JSON의 호환 출력

업무 분류의 SSOT는 `journal_detail_type`이 맞지만, 권한·lifecycle·검증
예외까지 그 값만 보고 결정하면 사용자가 보낸 detail 값으로 시스템 정책을
위조할 수 있다. 따라서 중복 replacement column을 추가하지 않고 다음 객체로
책임을 분해한다.

| 책임 | 목표 SSOT |
|---|---|
| 업무 분류 snapshot | `journal_entries.journal_detail_type` |
| ERP event → detail 매핑 | `erp_event_catalog` |
| detail 라벨/family/입력 메타데이터 | `journal_detail_types` |
| 요청 출처와 멱등성 | private PostingRequestClaim |
| opening/closing/system 권한 | trusted operation policy + DB 실행 주체 |
| 회계기간 허용 여부 | company-scoped period policy |
| 취소/역분개 관계 | reversal/cancellation 관계 컬럼 |
| commit-time 예방 | constraint + private validators + writer |
| 사후 drift 탐지 | `integrity_check_registry` |

`integrity_check_registry`는 검사를 등록하고 실행하는 탐지 SSOT다. 잘못된
분개를 먼저 commit한 뒤 cron이 찾게 만드는 예방 통제의 대체물은 아니다.

## 2. 확인된 의존성 그래프

```mermaid
flowchart TD
    APP["Flutter 9개 call site"] --> FACADE["public.insert_journal_with_everything_utc"]
    EDGE["Edge / 외부 RPC"] --> FACADE
    DOMAIN["15개 DB 업무 writer caller"] --> FACADE
    SYSTEM["insert_journal_system 등 5개 core caller"] --> CORE["private._journal_write_core"]
    FACADE --> POLICY["정규화·권한·기간·분류·통화·claim 정책"]
    POLICY --> CORE
    CORE --> JE["journal_entries"]
    CORE --> JL["journal_lines"]

    OLD["journal_type"] --> OFN["25개 routine body"]
    OLD --> OVIEW["5개 view"]
    OLD --> OTRG["5개 trigger function / 2개 UPDATE OF binding"]
    OLD --> READER["legacy RPC output/filter"]
    OLD --> CRON1["year-end closing call chain"]

    OVIEW --> REG["integrity_check_registry count_sql"]
    CRON2["daily integrity cron"] --> REG
    CRON3["monthly depreciation cron"] --> SYSPOST["post_due_depreciation"]
    SYSPOST --> SYSTEM

    DETAIL["journal_detail_type"] --> DFK["FK + idx_je_detail_type"]
    DETAIL --> DVIEW["3개 view"]
    DETAIL --> DTRG["trg_fill_journal_detail_type"]
    DETAIL --> CATALOG["journal_detail_types"]
```

### 2.1 Hard dependency와 soft dependency

| 종류 | 예 | 위험 |
|---|---|---|
| hard/catalog | view rewrite, trigger의 `UPDATE OF journal_type` | `DROP ... RESTRICT`가 차단 |
| soft/body text | PL/pgSQL 함수 25개 | `pg_depend`에 column dependency가 없어 삭제 후 런타임에서 깨질 수 있음 |
| name-only/dynamic | `integrity_check_registry.count_sql`의 view 이름 | view 교체 순서가 틀리면 daily integrity cron 실패 |
| external contract | Flutter JSON parser, Edge Function, released client | DB catalog만으로 발견되지 않음 |
| transitive | cron → wrapper → writer/view | cron command 자체에 컬럼명이 없어도 하위 객체 변경으로 실패 |

따라서 `DROP ... RESTRICT` 성공은 필요조건일 뿐 충분조건이 아니다.
정적 본문, 동적 문자열, 앱·Edge, runtime usage까지 모두 0이어야 한다.
`CASCADE`는 사용하지 않는다.

## 3. `journal_type` 의미별 분해

| legacy 값/용도 | 현재 의미 | 목표 표현 | 주요 이관 객체 |
|---|---|---|---|
| `opening` | opening wizard 권한 + 기초분개 + reader 제외 | opening-family detail + trusted `opening.post` operation + period policy | `_opening_write_journal`, opening guards/views, store opening |
| `closing` | system closing + store/line 예외 | `closingEntry` + trusted `closing.post` operation + closing result role | `company_last_close_date`, year-end closing, store/line validators |
| `adjustment` | 일반 검증 예외와 업무 분류 혼합 | 실제 detail family/category + operation policy별 요구사항 | line/store validators |
| `general` | 사실상 fallback 분류 | 확정 detail 또는 명시 manual detail | readers, depreciation/direct insert |
| `sale`/`purchase` | 업무 분류 | `erp_event_kind` + mapped detail | compatibility reader만 임시 projection |
| filter/output | legacy API 계약 | 중앙 compatibility projection | history/cash/detail/filter RPC |

중요한 규칙은 `detail family = system`이라는 사실만으로 system 권한을
부여하지 않는 것이다. system 권한은 인증된 DB operation policy에서,
detail은 그 operation의 결과로 결정되어야 한다.

## 4. 객체 코호트와 정확한 이관 순서

### C0 — Evidence freeze

#### 문제

현재 함수 본문, view, trigger, registry SQL, cron의 이름 기반 의존성은 일반
migration history만으로 완전하게 재현되지 않는다.

#### 왜 문제인지

column drop 이후 PL/pgSQL 함수가 배포 시점에는 통과하고 실제 호출 시점에만
실패할 수 있다. 동적 registry SQL도 `pg_depend`가 보호하지 않는다.

#### 해결방안

- `erp_journal_dependency_dag_readonly.sql` 전체 결과를 branch 생성 직전과
  contract 직전에 보존한다.
- 최종 판정은 `erp_journal_contract_zero_gate_readonly.sql`을 실행해
  external evidence를 제외한 모든 DB gate가 green인지 확인한다.
- function/view/trigger/cron hash와 앱 RPC call-site 목록을 release artifact로
  고정한다.
- migration history 2,567개를 그대로 재생하는 branch가 실패했으므로, 다음
  branch 전에 검증된 schema baseline/squash를 준비한다.

#### 검증방안

- 동일 snapshot 내 반복 실행의 object set/hash가 동일하다.
- 25개 legacy routine, 5개 legacy view, 5개 legacy trigger function이
  기준선에 모두 존재한다.
- registry와 cron transitive edge가 누락되지 않는다.

#### TODO

- [x] 운영 catalog/data 읽기 전용 기준선 수집
- [x] 재실행 가능한 DAG preflight 작성
- [x] 재귀 Cron·writer 우회·관찰 공백을 포함한 fail-closed contract gate 작성
- [ ] schema-only baseline을 로컬 PG18에서 빈 DB에 복원
- [ ] baseline과 운영 catalog의 schema fingerprint 비교
- [ ] baseline 기반 data-less Supabase branch 생성

### C1 — Expand: 정책·claim·canonical command 추가

#### 문제

현재 공개 writer는 event/source 인자를 이미 갖지만 대부분 호출자가 보내지
않고, operation 권한과 멱등성 결과 역할이 명시 객체가 아니다.

#### 왜 문제인지

네트워크 timeout, 동시 클릭, cron 재실행에서 같은 업무가 중복 전기될 수 있고,
detail 값만으로 system/opening/closing 권한을 판단하면 권한 위조가 가능하다.

#### 해결방안

- 공개 함수 이름과 기존 15-인자 signature를 유지한다. overload를 추가하지
  않는다.
- private normalized command, operation registry, role registry,
  PostingRequestClaim을 additive로 설치한다.
- stable identity, normalized input hash, execution-plan hash, result role을
  분리한다.
- legacy 호출은 versioned adapter로 정규화하되 관찰 가능하게 표시한다.

#### 검증방안

- 기존 11-key client가 계속 성공한다.
- 14-key client가 event/source를 보낸다.
- 같은 identity+payload는 같은 결과, 같은 identity+다른 payload는 conflict다.
- retired policy의 과거 claim은 replay되고 새 claim은 거절된다.

#### TODO

- [x] Release 2B/2C 로컬 PG18 invariant/concurrency 테스트
- [ ] 운영 schema baseline에 draft 적용
- [ ] 기존 writer 결과/오류 계약 golden test
- [ ] shadow mode에서 legacy adapter 비율 계측

### C2 — Shadow: period·classification·currency 정책 병렬 검증

#### 문제

현재 core period 선택은 company 경계를 보장하지 못했고, detail 결정과 통화
정책이 여러 함수/trigger에 흩어져 있다.

#### 해결방안

- company-scoped open-period resolver를 fail-closed로 연결한다.
- event catalog → manual explicit → complete-line inference 순서로 detail을
  한 번 결정한다.
- line trigger는 write가 아니라 compare-only로 전환한다.
- currency/rounding/base amount 규칙은 company/currency policy 객체로 이동한다.

#### 검증방안

- 신규 period mismatch/null 0
- 구/신 detail shadow diff는 승인된 case만 존재
- 라인 permutation 결과 동일
- currency별 balance/rounding 경계 통과

#### TODO

- [x] Release 2A period resolver 로컬 PG18 테스트
- [ ] 운영 schema baseline에서 shadow adapter 연결
- [ ] event/detail golden matrix
- [ ] 통화별 minor-unit 및 base-amount 정책 승인

### C3 — Migrate writers: 우회 writer와 도메인 partial commit 제거

#### 문제

15개 DB 함수가 public writer를 호출하고 5개가 core를 직접 호출한다. 앱에서도
매출/COGS, stock submit/분개, cost reset/store별 분개가 별도 트랜잭션이다.

#### 해결방안

1. 감가상각·이연·선급처럼 stable schedule identity가 있는 system writer
2. 판매 invoice와 COGS
3. stock-count session
4. cost reset/reconcile run
5. 급여
6. opening/closing
7. cancellation/reversal/mirror

순으로 canonical command를 제출하게 한다. 업무 row 변경과 결과 journal set은
같은 서버 트랜잭션에 둔다.

#### 검증방안

- 각 DML 직후 fault injection에서 업무와 모든 journal이 전부 rollback
- 같은 source 재실행은 같은 journal set 반환
- 승인된 core persister 외 direct `journal_entries/journal_lines` DML 0

#### TODO

- [ ] 15개 public-writer caller별 operation/source/result-role 등록
- [ ] 5개 core caller를 facade/orchestrator 경유로 전환
- [ ] cron 중복 실행 concurrency test
- [ ] app-side fallback 사용률 0 이후 제거

### C4 — Migrate lifecycle guards와 trigger

#### 문제

opening/closing/adjustment 예외가 5개 trigger function과 기간 guard에 분산되어
있다.

#### 해결방안

- 새 policy function을 먼저 생성한다.
- column이 아직 존재하는 상태에서 old/new 결과를 shadow 비교한다.
- 한 transaction에서 legacy trigger를 제거하고 canonical trigger를 생성한다.
- `UPDATE OF journal_type` binding도 반드시 재생성한다.
- store/line 예외는 detail 자체가 아니라 trusted operation/result policy로
  결정한다.

#### 검증방안

- opening wizard 외 opening operation 거절
- closing result role만 store/line 예외 허용
- 일반 사용자가 system detail을 보내도 권한 상승 없음
- deferred line/balance 검증 시점 보존

#### TODO

- [ ] 5개 trigger function의 old/new decision table
- [ ] trigger order/deferrability golden test
- [ ] opening/closing/adjustment edge-case matrix
- [ ] legacy trigger body와 `UPDATE OF` binding 참조 0

### C5 — Migrate readers, views, integrity registry

#### 문제

5개 view와 여러 history/cash/detail/filter 함수가 old column을 읽고,
integrity registry는 그중 integrity view 이름을 문자열로 참조한다.

#### 해결방안

1. canonical view/RPC를 additive로 생성한다.
2. 기존 output이 필요하면 중앙 compatibility helper에서만 deprecated
   `journal_type`을 계산한다.
3. old/new reader 결과를 shadow 비교한다.
4. integrity registry의 `count_sql`을 새 view로 먼저 변경한다.
5. integrity cron green을 확인한 다음 old view를 제거한다.

`journal_type`을 그대로 `journal_detail_type`으로 출력하지 않는다. 필요한
legacy 값은 operation/detail metadata로 명시적으로 projection한다.

#### 검증방안

- journal ID, 금액, 정렬, pagination, filter 결과가 golden과 동일
- integrity check별 count가 승인된 의미 변경 외에는 동일
- daily integrity cron 성공
- registry가 참조하는 view가 모두 존재

#### TODO

- [x] 25개 routine을 writer/guard/reader API로 분류하고 manifest 고정
- [ ] 5개 old view의 canonical replacement
- [ ] registry SQL update와 view drop을 별도 migration으로 분리
- [ ] compatibility output 사용률 계측

### C6 — Migrate app, Edge, released-client contract

#### 문제

Flutter 중앙 parameter object는 11개 key만 보내고, cash-flow parser와
`ai-test-runner`는 old field 이름을 포함한다.

#### 해결방안

- `JournalRpcParams`에 `p_erp_event_kind`, `p_source_ref_type`,
  `p_source_ref_id`를 추가해 정확히 14-key wire contract로 만든다.
- UUID는 RPC 직전에 만들지 않고 command 생성 시 보존한다.
- cash parser는 canonical key 우선, legacy fallback으로 전환한다.
- Edge/AI schema allowlist도 canonical column으로 옮긴다.

#### 검증방안

- exact 14-key unit test
- timeout 후 같은 command replay
- 구버전 앱과 신버전 앱 동시 호환
- Edge Function schema/test suite green

#### TODO

- [ ] 아래 call-site identity matrix 승인
- [ ] central parameter object와 tests 수정
- [ ] reader parser additive 수정
- [ ] 최소 지원 client version/관찰 기간 결정

### C7 — Observe

#### 문제

정적 참조 0만으로 이미 배포된 client와 월말/연말 경로의 미사용을 증명할 수
없다.

#### 해결방안

- legacy adapter/read projection 호출량과 마지막 사용 시점을 기록한다.
- 최소 월말을 포함해 0-use를 관찰한다.
- 연말을 포함하지 못하면 data-less/anonymized branch에서 annual close dry-run을
  수행한다.

#### 검증방안

- legacy write/read/adapter runtime count 0
- month-end, opening, cancellation, depreciation cron green
- annual close dry-run green

#### TODO

- [ ] 관찰 기간과 release version gate 승인
- [ ] dashboard/alert
- [ ] rollback drill

### C8 — Contract: 독립 maintenance release

#### 문제

같은 릴리스에서 caller 이동과 column drop을 함께 하면 rollback 경계가 없다.

#### 해결방안

- 모든 zero gate가 통과한 후 독립 릴리스로 실행한다.
- contract 직전 schema/data fingerprint와 rollback DDL을 보존한다.
- `ALTER TABLE ... DROP COLUMN journal_type RESTRICT`만 사용한다.
- 실패하면 원인을 제거하고 다시 실행하며 `CASCADE`로 우회하지 않는다.

#### 검증방안

`erp_journal_dependency_dag_readonly.sql` 마지막 gate가 모두 true여야 한다.
단, `info_active_legacy_values`는 기존 데이터의 관찰값이며 0일 필요가 없다.
기존 row를 column drop 전에 억지로 null 처리하지 않는다. 추가로 앱/Edge/BI
source scan과 신규 legacy write runtime usage가 0이어야 한다.

#### TODO

- [ ] 모든 DB reference/unresolved gate 0
- [ ] 기존 legacy 값이 canonical detail/policy로 해석 가능한지 100% 확인
- [ ] 앱/Edge/BI/released client gate 0
- [ ] branch full regression 및 backup/restore drill
- [ ] maintenance window 승인
- [ ] `DROP ... RESTRICT`

## 5. 앱 call-site identity와 원자성 매트릭스

| call site | 권장 operation | stable source | result role | 현재 원자성 문제 |
|---|---|---|---|---|
| create_transaction | 선택된 flow의 versioned event | command 생성 시 보존한 UUID | `primary` | source/event 미전송 |
| debt_control | debt subtype별 event | domain debt/payment ID, 없으면 command UUID | `primary`, 필요 시 `mirror` | 회계 규칙이 create_transaction과 중복 |
| journal_input | `manual.journal.post` | draft/command UUID | `primary` | 명시 detail/provenance 없음 |
| cash_location FX translation | `cash.fx_translation` | valuation/command UUID | `primary` | cash_ending과 구현 중복 |
| cash_ending FX translation | `cash.fx_translation` | ending snapshot/command UUID | `primary` | timeout 후 중복 위험 |
| sale_product 매출 | `sale.invoice.post` | `invoiceId` | `revenue` | COGS와 별도 RPC |
| sale_product COGS | `sale.invoice.post` | 같은 `invoiceId` | `cogs` | 매출만 commit 가능 |
| stock_count adjustment | `inventory.stock_count.post` | `sessionId` | `adjustment` | stock submit 후 별도 RPC |
| cost reset per-store | `inventory.cost_reset.post` | DB가 발급할 `reset_run_id` | `store:<store_id>` | 현재 run ID 없음, store별 partial commit |

`invoiceId`와 `sessionId`는 이미 좋은 SSOT다. 반면 cost reset 결과에는 현재
실행 timestamp만 있고 run UUID가 없으므로 timestamp를 idempotency key로
재사용하지 말고 DB RPC가 `reset_run_id`를 생성·반환해야 한다.

## 6. Branch 전략

격리 branch는 필요하다. 다만 현재 migration history 2,567개를 그대로 재생한
data-less branch는 `MIGRATIONS_FAILED`로 끝났으므로 같은 방식의 반복 생성은
안전한 진전이 아니다.

### 6.1 실패 원인 확정

운영 `supabase_migrations.schema_migrations`를 읽기 전용으로 조사한 결과,
다음 migration은 data-less replay에서 성공할 수 없다.

| 항목 | 값 |
|---|---|
| version | `20260703094410` |
| name | `activate_cost_tracking_test_company_7a2545e0_fifo_backfill` |
| statement hash | `67ef654a2c1042f05b2a671e353f99ff` |
| 성격 | 특정 production test company와 owner UUID를 전제로 한 DML |
| 결정적 실패 조건 | 생성 layer가 0이면 `RAISE EXCEPTION` |

Supabase branch workflow는 migration을 seed보다 먼저 실행한다. 빈 branch에는
해당 company/current-stock row가 없으므로 company FK 또는 명시적
`v_layers = 0` abort에서 실패한다. 이것은 이번 ERP migration의 결함이 아니라
과거 production data correction이 schema migration history에 섞인 결과다.

재실행 가능한 점검은 `erp_supabase_branch_replay_preflight_readonly.sql`을
사용한다.

원격 history의 schema/data/seed/operation 분류 기준과 실측 결과는
`erp_supabase_migration_history_classification_ko.md`를 기준으로 한다.
현재 extension/cron/Storage/Vault/outbound/Edge 기준선은
`erp_supabase_operation_manifest_ko.md`와
`erp_supabase_operation_manifest_readonly.sql`을 기준으로 한다.
분류 master/event catalog/integrity registry의 seed와 SSOT contract는
`erp_reference_seed_and_ssot_plan_ko.md`와
`erp_reference_seed_preflight_readonly.sql`을 기준으로 한다.
빈 DB reference schema/seed/registry 활성화 검증은
`erp_reference_schema_baseline_draft.sql`,
`erp_reference_seed_draft.sql`,
`erp_integrity_registry_plan_preflight_readonly.sql`,
`erp_integrity_registry_smoke_readonly.sql`,
`erp_integrity_registry_activate_draft.sql` 순서로 수행한다.

### 6.2 하지 않을 것

- production data를 `--with-data`로 자동 복제하지 않는다. Supabase도 개발
  branch에는 production data를 사용하지 말 것을 권고하며, 사용자/Auth/재무
  데이터 복제와 외부 side effect 위험이 있다.
- `migration repair`로 2,567개 history를 추측에 따라 수정하지 않는다.
- remote migration statement를 한 건만 즉석에서 no-op으로 바꾸지 않는다.
  같은 종류의 data correction, cron, Vault, storage operation이 더 있을 수 있다.
- squash 결과만 믿지 않는다. 공식 CLI 기준 squash는 DML, cron, storage
  bucket, Vault secret을 생략한다.

### 6.3 안전한 복구 순서

다음 순서로 진행한다.

1. 운영 schema를 읽기 전용으로 fingerprint한다.
2. 2,567개 history에서 schema DDL, one-time production data correction,
   seed fixture, cron/Vault/storage operation을 분류한다.
3. schema-only baseline과 별도 post-baseline operation manifest를 만든다.
4. 운영과 같은 로컬 PG15 빈 DB에 baseline을 먼저 복원한다.
5. PG17/18에서도 forward-compatibility restore를 수행한다.
6. synthetic seed 후 operation manifest를 적용한다.
7. 운영과 주요 object signature·ACL·RLS·function result를 비교한다.
8. Release 2A/2B/2C와 이후 cohort migration을 로컬에서 적용한다.
9. migration-history 변경안을 별도 review/backup/rollback 대상으로 승인한다.
10. 그 후에만 Supabase data-less branch를 한 번 생성한다.
11. branch에서 schema, ACL/RLS, RPC contract, cron wrapper, concurrency,
   fault-injection test를 수행한다.
12. branch가 green이어도 production은 별도 승인된 cohort 단위로만 배포한다.

branch에는 운영 데이터가 없으므로 회계 edge case는 synthetic fixture로 검증하고,
운영 데이터 관련 검증은 aggregate-only read-only preflight로 분리한다.

참고: [Supabase Branching](https://supabase.com/docs/guides/deployment/branching),
[Database Migrations](https://supabase.com/docs/guides/deployment/database-migrations),
[CLI migration squash](https://supabase.com/docs/reference/cli/supabase-branches-delete).

## 7. Release 중단 조건

다음 중 하나라도 발생하면 다음 cohort로 진행하지 않는다.

- 기존 public writer signature 또는 JSON output의 비호환 변경
- 신규 period mismatch/null
- 같은 source/payload가 다른 journal set을 반환
- 업무 row와 journal의 partial commit 가능
- opening/closing 권한을 client detail 값으로 획득 가능
- old/new reader의 journal ID 또는 금액 집합 불일치
- integrity registry가 존재하지 않는 view를 참조
- cron wrapper 실패
- 앱/Edge/DB legacy reference gate 누락
- `DROP ... RESTRICT` 실패

## 8. 이 작업의 이득

- DRY: event 매핑, detail metadata, idempotency identity, period 정책의 소유자가
  각각 하나가 된다.
- SRP: 공개 facade, policy resolver, claim, persister, detector가 분리된다.
- SSOT: 동일 사실을 `journal_type`과 detail/event에 중복 저장하지 않는다.
- 객체화: PostingCommand, ExecutionPlan, Claim, JournalAggregate, ResultRole을
  독립 계약으로 버전 관리할 수 있다.
- 확장성: 새 ERP 이벤트는 거대한 writer 분기문을 수정하지 않고 registry와
  policy contract로 추가할 수 있다.
- 운영 안전성: 구버전 앱을 유지한 채 additive migration과 shadow 검증을 거쳐
  마지막 독립 릴리스에서만 legacy column을 제거한다.
- 회계 통제: 오류를 사후 발견하는 수준을 넘어 잘못된 전표와 partial commit이
  생성되지 않도록 한다.
