# ERP Journal 앱·Edge·BI 외부 의존성 이관 플랜

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-24  
> 상태: DB catalog/runtime/maintenance registry 및 실제 Storebase Flutter
> 앱/로컬 Edge Function source 읽기 전용 감사 완료  
> 앱 경로:
> `mystorecluade/myFinance_improved_V2`

## 1. 결론

`journal_type`을 지금 삭제하면 실제 사용 중인 cash-flow/detail/summary
reader와 legacy transaction-history RPC가 실패한다. 다만 현재 Flutter의
주 transaction-history/finance-dashboard 경로는 이미
`rpc_txn_history_list.detail_type`을 소비한다.

안전한 방향은 다음과 같다.

1. 현재 canonical `rpc_txn_history_*` 계약을 기준 reader로 유지한다.
2. cash-flow/detail/summary reader에 `journal_detail_type`,
   `erp_event_kind`, `lifecycle_state`를 additive로 추가한다.
3. legacy RPC의 이름·인자 순서·기존 JSON field는 그대로 유지한다.
4. legacy `journal_type`은 private compatibility projection 하나로만 만든다.
5. 앱·Edge·BI와 released client usage를 장기간 관찰한다.
6. DB와 외부 caller가 모두 0인 것이 증명된 뒤에만 legacy column을 삭제한다.

## 2. 현재 증거

### 2.1 로컬 workspace

Storebase Flutter repository를 실제 검색했다.

- `JournalRpc.journalInsert` 직접 호출 파일: 8개
- `sales_journal_repository_impl.dart`의 두 번째 COGS 호출을 포함한 call
  site: 9개
- `JournalRpcParams` 사용 파일: 9개(중앙 contract 포함)
- 앱 중앙 contract가 보내는 wire key: 11개
- 운영 writer 인자: 15개

현재 앱은 운영 함수에 이미 존재하는 `p_erp_event_kind`,
`p_source_ref_id`, `p_source_ref_type`을 보내지 않는다. 따라서 새 overload
추가보다 중앙 contract를 기존 DB signature에 맞춰 additive로 확장하는 것이
우선이다.

실제 호출 코호트는 create_transaction, debt_control, journal_input,
cash_location, cash_ending, sale_product, stock_count, inventory cost
adjustment다.

특히 다음 partial-commit 위험을 확인했다.

- sale fallback은 매출 전표와 COGS 전표를 두 RPC로 순차 작성한다.
- stock count는 inventory submit 성공 후 journal을 별도 작성하며, 주석도
  `stock applied, book entry missing` 상태를 허용한다.
- cost reset/reconcile은 store별 journal을 순차 작성하고 중간 실패를
  누적한다.
- cash ending writer는 30초 client timeout을 사용하지만 request identity가
  없어 응답 유실 후 중복 재시도를 막지 못한다.

reader는 이전 추정보다 canonical 전환이 앞서 있다.

- transaction history와 finance dashboard는
  `rpc_txn_history_list`의 `detail_type`을 소비한다.
- `v_txn_entry_summary`는 `journal_detail_type`을 사용한다.
- cash-location `JournalFlowModel`은 여전히 JSON `journal_type`을 읽지만,
  그 property를 실제 UI 판단에 사용하는 non-generated code는 현재 검색에서
  발견되지 않았다.

그러나 `get_location_stock_flow_v2_utc`,
`cash_ending_get_location_stock_flow`, `get_transaction_by_journal_id`,
`rpc_txn_history_summary`는 DB 본문에서 legacy column을 직접 읽으므로
column 삭제 gate는 여전히 실패다.

### 2.2 Edge Functions

로컬 `supabase/functions` source를 검색했다. `ai-test-runner/index.ts`가
`journal_type`을 deprecated-column detector 목록에서 참조하지만 업무
runtime writer/reader로 사용하지는 않는다.

연결된 MCP에서는 deployed Edge Function의 source/version/`verify_jwt`를
first-class로 조회할 수 없었다. DB hook, cron, comment로 간접 확인된
function들은 다음과 같으며 노출된 metadata에서는 ERP symbol match가 없었다.

- `ai-progress-stream`
- `ai-response-crud`
- `fcm-native`
- `fcm-push-notification`
- `process-ocr-batch`
- `revenuecat-webhook`
- `send-fcm-v1`
- `send-push-notification`
- `stripe-webhook`

로컬 source와 현재 deployed version이 동일하다는 배포 provenance는
확인되지 않았다. 따라서 로컬 참조 0만으로 deployed Edge 참조 0을
증명할 수 없다.

### 2.3 maintenance registry

| 항목 | 현재 상태 |
|---|---:|
| `maintenance.asset` | 1,102 |
| function asset coverage | 979 / 2,204 = 44.4% |
| view asset coverage | 107 / 119 = 89.9% |
| matview asset coverage | 15 / 15 = 100% |
| reviewed assets | 0 |
| `usage_snapshot` | 995 rows / 501 identities / 2일 snapshot |
| `dependency_edge` | 0 |
| `app_rpc_usage` | 0 |

maintenance schema는 `PUBLIC`, `anon`, `authenticated`, `service_role` 모두
USAGE가 없고 네 table도 DML/SELECT grant가 없다. 따라서 RLS가 꺼져 있다는
사실만으로 API 노출 취약점이라고 판단하면 안 된다. 현재 문제는 보안 노출이
아니라 registry coverage와 운영 입력이 비어 있다는 점이다.

### 2.4 live reader

| 함수 | 누적 calls | legacy 의존 |
|---|---:|---|
| `get_transaction_history_utc_v2` | 353 function calls | 반환+필터 `journal_type` |
| 관련 query-level 통계 | 30,286 | history RPC 계열로 추정 |
| `get_location_stock_flow_v2_utc` | 2,690 | `journal_type` |
| `cash_ending_get_location_stock_flow` | 1,448 | `journal_type` |
| `rpc_txn_history_summary` | 804 | `journal_type` |
| `get_transaction_filter_options` | 14 | `journal_type` |
| `get_transaction_by_journal_id` | 9 | `journal_type` |

trigger와 guard도 별도 live 의존성을 가진다.

- `validate_je_store_id_required`: 99,693
- `validate_store_id_required`: 7,282
- `trg_require_lines_for_normal_journals`: 3,377
- `guard_opening_journal`: 1,541
- `guard_closed_period`: 273

물리 trigger surface는 `journal_entries` 12개, `journal_lines` 10개다.
이 중 `journal_type`을 직접 읽는 trigger function은 각각 4개와 1개이며,
`journal_detail_type`을 쓰는 line trigger도 1개다. 즉 legacy column
삭제는 reader뿐 아니라 INSERT/UPDATE trigger 실행까지 깨뜨린다.

`journal_detail_type`도 아직 단순한 독립 SSOT가 아니다.

- `fn_infer_journal_detail_type` retained calls: 1,999,098
- `trg_fill_journal_detail_type` retained calls: 6,244
- DB function/view body match: 11 functions / 5 views
- `journal_type` body match: 25 functions / 5 views

따라서 accidental `journal_type`을 제거하기 전에 detail inference와
event catalog의 책임 경계를 먼저 하나로 수렴시켜야 한다.

`period_id`를 참조하는 live reader가 runtime 통계에서 발견되지 않았다는
것은 삭제 가능 증거가 아니다. 직접 PostgREST select, BI, Edge source가
현재 관측 범위 밖이며 `v_journal_entries_with_attachments`는
`period_id`를 노출한다.

### 2.5 journal/domain writer runtime

`track_functions = pl`이며 대상 20개 함수는 모두 PL/pgSQL이라 현재 retained
window에서 함수 호출 계측 대상이다.

| 함수 | tracked calls |
|---|---:|
| `_journal_write_core` | 91 |
| `create_mirror_journal_for_counterparty_utc` | 95 |
| `insert_journal_with_everything_utc` | 86 |
| `insert_employee_record_salary` | 34 |
| `cancel_journal_with_everything_utc` | 27 |
| `pay_employee_salary_all` | 23 |
| `insert_journal_system` | 7 |

추가 statement-name match에는 `process_all_depreciation` 1회가 포함됐다.
이는 direct caller identity 증거는 아니지만 legacy engine 사용 0 주장을
반박하므로 삭제 gate는 실패다.

서버는 2026-03-04부터 실행 중이고 statement stats도 같은 시기부터
누적됐지만 1,163개 entry deallocation이 있었다. 따라서:

- 양수 함수 calls는 강한 사용 증거다.
- 함수 stats 0은 현재 retained window에서 미관측이라는 중간 증거다.
- statement match 0은 eviction 때문에 삭제 증거가 아니다.
- 외부 repo/Edge source와 client-version telemetry 없이는 runtime zero를
최종 증명할 수 없다.

### 2.6 확장 caller inventory

실행 파일 `erp_journal_caller_inventory_preflight_readonly.sql`의 9개
SELECT가 모두 실행 PASS했다. 마지막 matrix는 25개 workflow를
identity/lock/writer 경로별 migration cohort로 분류한다.

DB object body 기준 writer 의존성은:

| symbol | matching functions |
|---|---:|
| `insert_journal_with_everything_utc` | 16 |
| `insert_journal_system` | 10 |
| `_journal_write_core` | 6 |

statement-name signal은 query text를 노출하지 않고 집계했다.

| symbol | retained statement calls |
|---|---:|
| transaction-history 계열 | 30,286 |
| `get_location_stock_flow_v2_utc` | 21,476 |
| `cash_ending_get_location_stock_flow` | 9,865 |
| `insert_journal_with_everything_utc` | 5,555 |
| `insert_journal_system` | 31 |
| `_journal_write_core` | 23 |
| `post_due_depreciation` | 6 |
| `process_all_depreciation` | 1 |

column/query-shape signal도 모두 양수다.

| column | matching calls | `journal_entries` 포함 calls |
|---|---:|---:|
| `journal_type` | 58,968 | 28,657 |
| `journal_detail_type` | 358,749 | 342,662 |
| `erp_event_kind` | 335,216 | 335,134 |
| `period_id` | 20,528 | 2,782 |

이는 client별 직접 사용량이 아니라 function definition·prepared statement를
포함할 수 있는 보수적 사용 신호다. 양수이므로 삭제 금지 근거로는 충분하지만,
caller identity나 정확한 앱 사용량으로 해석하면 안 된다.

table DML statement-shape도 journal header INSERT 2,746회, line INSERT
5,441회, debt INSERT 229회, salary INSERT 5,265회 등의 양수 신호가 있다.
이 역시 direct client DML과 함수 내부 statement가 섞일 수 있으므로
app/Edge source 확인 전에는 “모두 canonical writer 경유”라고 결론 내리지
않는다.

active cron은 감가상각 50, prepaid 51, deferred 67이며 모두 해당 domain
함수를 직접 호출한다. cron command 자체가 canonical writer를 호출하지
않으므로 domain 함수 내부 adapter 이관을 먼저 완료해야 한다.

## 3. 문제 → 왜 문제인지 → 해결방안 → 검증방안 → TODO

### 문제 1 — transaction-history JSON 계약이 legacy column에 고정됨

#### 왜 문제인지

`get_transaction_history`와 `get_transaction_history_utc_v2`는 모두:

- `journal_type`을 JSON field로 반환한다.
- `p_journal_type`으로 직접 column을 필터링한다.
- `journal_detail_type`, `erp_event_kind`, `period_id`를 반환하지 않는다.

v2는 `SECURITY DEFINER`와 company access check를 사용하며 현재 앱이 실제
호출한다. column을 먼저 삭제하면 함수 본문이 runtime에 실패하고 transaction
history 화면이 깨진다.

#### 해결방안

새 canonical contract를 v3로 분리한다.

```text
get_transaction_history_utc_v3
  canonical output:
    journal_detail_type
    erp_event_kind
    lifecycle_state
    accounting_date
    period_id (필요성과 권한 승인 후 additive)

get_transaction_history_utc_v2
  기존 argument order 유지
  기존 JSON key/type 유지
  journal_type = temporary compatibility projection
  p_journal_type = legacy filter translation
```

v2에 field를 바로 추가하는 것보다 v3를 만드는 편이 exact-shape parser와
named-argument caller를 보호한다. v2는 underlying column 삭제 후에도 일정
기간 compatibility wrapper로 유지할 수 있다.

#### 검증방안

- 현재 v2 golden response의 key/type/order가 유지된다.
- 같은 filter에서 v2와 v3의 journal ID 집합·금액·pagination이 같다.
- legacy filter와 canonical filter를 함께 쓰면 intersection semantics다.
- 다른 회사 접근과 forged company ID는 계속 실패한다.
- v3로 이관 후 v2 호출이 관찰 기간 동안 0이다.

#### TODO

- [ ] 실제 앱의 v2 JSON model과 exact-shape parsing 조사
- [ ] v2 golden payload/empty/null/pagination 사례 저장
- [ ] v3 JSON contract 승인
- [ ] v2 compatibility wrapper와 v3 shadow compare 설계

### 문제 2 — legacy filter projection이 또 다른 중복 SSOT가 될 수 있음

#### 왜 문제인지

각 reader가 `journal_type`을 `journal_detail_type`으로 제각각 변환하면
DRY를 위반하고 filter option, list, summary, detail 화면 결과가 달라진다.
임시 compatibility mapping이 영구 business SSOT가 되어서도 안 된다.

#### 해결방안

- canonical 의미는 event catalog와 stored `journal_detail_type`에만 둔다.
- legacy projection은 private compatibility helper 하나만 사용한다.
- history, summary, filter options, stock-flow reader가 같은 helper를 쓴다.
- projection version과 제거 예정 release를 명시한다.
- 기존 모든 lifecycle/legacy row에 대해 projection diff를 고정한다.

#### 검증방안

- list/summary/filter/detail의 동일 filter가 같은 journal 집합을 반환한다.
- active production row에서 old/new projection 차이가 0이거나 모두 승인된다.
- compatibility helper 외 `journal_type` mapping 구현이 0이다.

#### TODO

- [ ] legacy value별 canonical predicate decision table
- [ ] projection shadow query와 mismatch baseline
- [ ] 7개 live reader를 동일 helper로 이관
- [ ] compatibility 제거 조건과 sunset date 확정

### 문제 3 — maintenance registry가 drop gate 역할을 못 함

#### 왜 문제인지

- asset 1,097개가 전부 `unreviewed`다.
- function coverage가 43.7%뿐이다.
- dependency graph와 app RPC usage가 비어 있다.
- usage snapshot은 하루치 하나뿐이다.

따라서 “registry에 참조가 없다”는 결론은 false negative 가능성이 매우 높다.

#### 해결방안

maintenance schema를 운영 dependency evidence SSOT로 완성한다.

- DB catalog scanner: function/view/matview/trigger/cron 100%
- static edge extractor: caller → callee
- app/Edge/BI repository scanner: RPC, table, column, JSON key
- runtime collector: RPC name, client release, first/last seen, call count
- daily usage snapshots와 server restart boundary
- asset review workflow와 owner/verdict/evidence

registry는 operator-only로 유지한다. API access가 필요 없다면 RLS를
기계적으로 켜는 대신 schema/table grant가 없는 현재 격리를 검증한다.

#### 검증방안

- live catalog 대비 asset coverage 100%다.
- dependency edge가 빈 table이 아니며 known call graph와 일치한다.
- app RPC usage가 release/client별로 수집된다.
- 모든 relevant asset이 reviewed이고 owner가 있다.
- 연속 관찰 window와 배포 한 cycle 이상에서 제거 대상 호출이 0이다.

#### TODO

- [ ] DB asset scanner 누락 1,225 functions 원인 수정
- [ ] view 누락 12개 보완
- [ ] dependency edge collector 실행·검증
- [ ] app RPC instrumentation 연결
- [ ] daily snapshot retention과 restart-aware delta 계산

### 문제 4 — 실제 앱·Edge·BI source가 현재 감사 범위 밖임

#### 왜 문제인지

DB catalog는 function body와 view는 찾을 수 있지만 다음을 찾지 못한다.

- Dart/Flutter/JavaScript에서 직접 `.select('journal_type')`
- Supabase RPC named argument
- JSON model의 required key
- Edge Function bundle 내부 SQL/RPC
- BI saved query, export, spreadsheet connector

#### 해결방안

실제 repository와 배포 artifact를 dependency evidence에 포함한다.

검색 대상:

- DB symbols와 RPC 이름
- `journal_type`, `journal_detail_type`, `period_id`
- history JSON keys
- direct PostgREST table access
- generated Supabase types
- BI/report/export SQL

각 match에 `owner`, `client release`, `migration status`, `last seen`을 붙인다.

#### 검증방안

- 모든 production app repository와 Edge bundle commit SHA가 기록된다.
- generated types를 재생성하고 build/test가 통과한다.
- 구버전 mobile client의 compatibility window가 보장된다.
- BI/export owner가 결과 차이를 승인한다.

#### TODO

- [ ] Storebase 실제 앱 repository 연결 또는 workspace 제공
- [ ] Edge Function management/source 접근 연결
- [ ] BI·report·export 목록과 owner 확인
- [ ] production client 최소지원 버전 결정

### 문제 5 — 알림 DB 함수에 bearer credential이 하드코딩됨

#### 왜 문제인지

`public.send_notification_to_edge_function()` 정의에서 Edge 호출용 bearer
credential이 하드코딩된 것이 확인됐다. 값은 문서나 출력에 기록하지 않았다.
함수 정의를 읽을 수 있는 고권한 주체, backup, migration log에 credential이
남을 수 있다.

#### 해결방안

- credential을 즉시 rotation 대상으로 분류한다.
- DB 함수 source에서 제거한다.
- Supabase Vault 또는 승인된 secret injection을 사용한다.
- 과거 migration/log/backup 노출 범위를 검토한다.
- 알림 caller와 Edge `verify_jwt` 정책을 재검증한다.

#### 검증방안

- 이전 credential이 폐기된다.
- function definition/migration에 bearer token literal이 0이다.
- 정상 알림 성공과 무권한 호출 실패를 시험한다.
- secret read 권한이 최소 role로 제한된다.

#### TODO

- [ ] credential rotation 승인 및 실행
- [ ] Vault/secret reference 방식 결정
- [ ] 관련 function ACL과 Edge JWT 검증
- [ ] secret scanner를 migration CI에 추가

### 문제 6 — `period_id` 외부 사용 부재를 증명하지 못함

#### 왜 문제인지

현재 두 history RPC는 `period_id`를 반환하지 않지만 DB view는 반환하고,
직접 API/BI caller는 관측되지 않는다. absence of evidence는 removal이나
의미 변경의 근거가 아니다.

#### 해결방안

- historical correction 전 API/BI access log를 관찰한다.
- period-based report/export를 inventory한다.
- period correction의 old/new report diff를 제공한다.
- 필요한 consumer에는 stable fiscal label과 company-scoped period를
  additive하게 제공한다.

#### 검증방안

- 모든 period reader owner가 correction diff를 승인한다.
- 기간별 보고 외 회사/account/store/currency 지문은 동일하다.
- consumer가 다른 회사 period ID에 의존하지 않는다.

#### TODO

- [ ] PostgREST direct-select telemetry
- [ ] `v_journal_entries_with_attachments` caller 조사
- [ ] BI/세무 export의 period grouping 확인
- [ ] correction canary 후 report reconciliation

## 4. 외부 caller 이관 순서

| Release | 작업 | 통과 조건 |
|---|---|---|
| E0 Evidence | 실제 repo/Edge/BI 연결, registry 100% coverage | owner 없는 caller 0 |
| E1 Contract | v2 golden과 v3 canonical schema 고정 | contract test 통과 |
| E2 Additive | v3 설치, v2 유지, shadow compare | row/filter/금액 diff 승인 |
| E3 First-party | 현재 app/Edge/BI를 v3로 이관 | 최신 release v2 call 0 |
| E4 Legacy clients | 구버전 client compatibility 관찰 | 지원 window 충족 |
| E5 DB readers | summary/filter/detail/stock flow 이관 | DB `journal_type` reader 0 |
| E6 Compatibility | v2 projection wrapper 전환 | old client 회귀 통과 |
| E7 Column gate | DB·repo·runtime 참조 0 증명 | 연속 관찰 window 통과 |
| E8 Cleanup | legacy filter/wrapper/column 제거 | rollback artifact 준비 |

## 5. Drop gate

다음 조건이 모두 참이 아니면 `journal_type`을 삭제하지 않는다.

- DB function/view/trigger/cron 참조 0
- 실제 app/Edge/BI static 참조 0
- generated type 참조 0
- v2 및 legacy RPC runtime calls 0 또는 승인된 wrapper 유지
- maintenance asset/edge/usage coverage 100%
- active/historical projection mismatch 승인 완료
- annual closing, opening, cancellation 회귀 통과
- 구버전 client compatibility 기간 종료

`period_id`는 현재 삭제 대상이 아니다. 회사 범위 오류를 교정하고 SSOT로
강화해야 하며 외부 reader 영향 승인 없이 historical value를 변경하지 않는다.

## 6. 운영 변경 승인 경계

다음 작업은 별도 승인 전 수행하지 않는다.

- reader RPC 생성·교체
- 앱/Edge/BI 배포
- maintenance collector write
- credential rotation 또는 함수 변경
- 권한 변경
- `journal_type` 삭제
- historical `period_id` correction

## 7. 읽기 전용 runtime preflight 검증

`erp_journal_external_dependency_preflight_readonly.sql`은 현재 13개
SELECT/WITH SELECT로 구성되며 13/13 실행 PASS했다.

`erp_journal_caller_inventory_preflight_readonly.sql`은 trigger·ACL·runtime
statement·DML shape·cron·workflow readiness를 포함하는 9개 SELECT이며
9/9 실행 PASS했다.

| 항목 | 결과 |
|---|---:|
| 대상 함수 | 20 |
| tracked stats row + 양수 calls | 7 |
| aggregate tracked calls | 363 |
| max single-function calls | 95 |
| `track_functions` | `pl` |
| statement stats installed | true |
| statement entry deallocation | 1,163 |
| caller inventory DB symbol groups | 26 |
| `journal_type` function/view match | 25 / 5 |
| `journal_detail_type` function/view match | 11 / 5 |
| maintenance snapshot days | 2 |
| collected dependency edges / app usage | 0 / 0 |

이 검증은 DB runtime evidence만 보강한다. 앱·Edge·BI static source evidence를
대체하지 않으므로 외부 drop gate는 계속 FAIL이다.
