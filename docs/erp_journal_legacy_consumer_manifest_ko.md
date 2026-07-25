# Storebase `journal_type` Legacy Consumer Manifest

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-24  
> 상태: production catalog 읽기 전용 + 앱 source 실측  
> 운영 변경: 없음

## 1. 결론

현재 `journal_type` 제거 전 반드시 이동해야 하는 DB routine은 25개다.

| 코호트 | 수 | 먼저 필요한 새 SSOT |
|---|---:|---|
| writer/orchestrator | 6 | operation policy, canonical detail resolver, claim/result role |
| guard/policy | 7 | lifecycle/period/store/line requirement policy |
| reader/API | 12 | canonical reader projection + compatibility adapter |

추가로 view 5개, trigger function/binding 5개, integrity registry 동적 edge
4개, year-end cron 전이 edge 1개가 있다.

이 25개는 legacy column consumer 기준이다. single-writer 기준은 별도 축이며,
운영 READ ONLY gate에서 direct INSERT bypass 6개, private core bypass 4개,
`insert_journal_system` caller 9개가 확인됐다. 전체 writer 이관은
`erp_journal_writer_migration_plan_ko.md`, 마지막 판정은
`erp_journal_contract_zero_gate_readonly.sql`을 기준으로 한다.

컬럼 삭제는 이 객체들을 한 번에 치환하는 작업이 아니다. 각 코호트를 새
계약으로 이동하고 runtime usage 0을 관찰한 마지막 contract release다.

## 2. Writer / orchestrator — 6

| 객체 | 현재 위험 | definition hash | 목표 |
|---|---|---|---|
| `private._opening_write_journal` | legacy 분류 + core 직접 호출 | `6021a323caee1372d3ead0487d9e7150` | trusted `opening.post` command와 canonical core |
| `cancel_journal_with_everything_utc` | header/line 직접 INSERT | `68e73f07bfc6545b1394907acebc7919` | cancellation claim + reversal result role |
| `cash_location_delete_v2` | write-off header/line 직접 INSERT | `f6fecbe2e9bc6f4417c652a812f0ff1d` | cash-location delete orchestration과 동일 transaction |
| `process_all_depreciation` | scheduled direct INSERT | `ba5d089a75984f970ebd4bca6c766e1d` | depreciation occurrence identity + system command |
| `run_owner_withdrawal_closing` | closing direct INSERT, cron 전이 | `ec3aeb64bba87e2b3c600592f0d42a8d` | trusted `closing.post` command |
| `store_commit_opening_ledger` | opening wrapper가 legacy 예외 의존 | `babe323da9dcf067f1bc12bf91f53b4e` | opening aggregate orchestration |

### 이관 순서

1. 감가상각처럼 stable occurrence가 있는 system writer
2. opening aggregate
3. closing aggregate와 year-end cron
4. cancellation/reversal
5. cash-location delete/write-off

각 writer는 업무 row와 모든 journal result를 동일 서버 transaction에
두고, 승인된 core 외 header/line 직접 DML을 제거한다.

## 3. Guard / policy — 7

| 객체 | legacy 의미 | definition hash | 목표 |
|---|---|---|---|
| `private.company_last_close_date` | `closing` row 탐색 | `8ca8665b1a34a117425d5fe693173ba6` | trusted closing result/event |
| `private.guard_closed_period` | legacy 값으로 기간 예외 | `115e738da65c7ec2e9147a26f8c21ad7` | company-scoped period + operation policy |
| `private.journal_cancel_block_reason` | legacy 분류로 취소 가능성 판정 | `de850d560034f2d7e9faa174e2e67cd1` | lifecycle/reversal relation policy |
| `guard_opening_journal` | `opening` privilege 판단 | `9788736e2eb0922eea400d54be0aeac8` | authenticated opening operation |
| `trg_require_lines_for_normal_journals` | `closing` line 예외 | `cbefbc8a8433b734ea800350a1897848` | result-role line requirement |
| `validate_je_store_id_required` | `closing/adjustment` store 예외 | `87790836b2a0365ddc76a72f297436fc` | operation/detail policy |
| `validate_store_id_required` | parent legacy 값으로 line store 예외 | `10cba1ae754d43658b0b18378d5c493f` | header resolved policy |

detail 값만으로 opening/closing/system 권한을 주지 않는다. 사용자가 보낸
`journal_detail_type`은 업무 분류이고, 특권은 인증된 operation policy와
DB 실행 주체가 소유한다.

## 4. Reader / API — 12

| 객체 | 계약 형태 | definition hash | 이관 |
|---|---|---|---|
| `cash_ending_get_location_stock_flow` | JSON | `a8373e29b5067ddf852fa66693a1317a` | canonical key 추가 후 fallback 관찰 |
| `get_debt_transactions_v3` | JSON | `b4f82fca1a4d804c9c83a1c94d9d22c2` | detail/event 기준 filter/output |
| `get_journal_details_by_local_date` | TABLE에 `journal_type` | `c43d234b28f86768c704d2390137c13f` | versioned return type 또는 새 RPC |
| `get_location_stock_flow` | JSON | `25428488624732d12f8fb8ac870fdadf` | compatibility retirement 후보 |
| `get_location_stock_flow_utc` | JSON | `965691cd616c5a122c0910192ddfcc92` | compatibility retirement 후보 |
| `get_location_stock_flow_v2` | JSON | `a989fe034546529d5ab8ebc92796bc4a` | compatibility retirement 후보 |
| `get_location_stock_flow_v2_utc` | JSON | `180f321b61f77fedd9d5a32cd368655b` | live canonical stock-flow reader |
| `get_transaction_by_journal_id` | JSON | `e4b09bf6dd28969bd994cac2ef2a7e43` | canonical detail/event 추가 |
| `get_transaction_filter_options` | JSON | `4f0ba8a09bdcd703dd590ec1fc5cc9a6` | detail metadata SSOT |
| `get_transaction_history` | legacy filter 인자 | `aaf1292d9bc5153d8ae435ea1ab3ac7d` | versioned filter contract |
| `get_transaction_history_utc_v2` | legacy filter 인자 | `9f8bdc8e26b00dd7dd4e9d24101ebb48` | versioned filter contract |
| `rpc_txn_history_summary` | JSON | `20ef808fe86c875323be5272782a9ae1` | canonical summary projection |

### Reader 전환 규칙

1. 응답에 `journal_detail_type`, `erp_event_kind`를 additive로 추가한다.
2. 기존 `journal_type`이 필요한 동안에는 중앙 compatibility helper에서만
   계산한다.
3. 구/신 결과의 journal ID, 금액, 정렬, pagination을 shadow 비교한다.
4. 앱 parser를 canonical-first로 배포한다.
5. 최소 지원 앱 버전과 runtime usage를 관찰한다.
6. legacy key/filter가 0일 때 old projection을 제거한다.

`get_journal_details_by_local_date`는 TABLE return type에 legacy 컬럼이
고정되어 있어 `CREATE OR REPLACE`만으로 return type을 바꿀 수 없다. 기존
RPC를 유지한 채 versioned RPC를 추가하고 caller를 이동한 뒤 제거한다.

## 5. View — 5

| view | 역할 | definition hash | 교체 순서 |
|---|---|---|---|
| `v_integrity_closed_period_violation` | integrity | `26b4e4bce21ed76dbb096b73408a5ce1` | canonical v2 → registry 이동 |
| `v_integrity_opening_shape_bad` | integrity | `3d04a8296e694d92cb12812197086a3b` | canonical v2 → registry 이동 |
| `v_integrity_opening_template_null` | integrity | `4f00107d9f460591b056f9f4818bce56` | canonical v2 → registry 이동 |
| `v_integrity_pre_opening_txn` | integrity | `4324926b67bda11f64b344db36eed1a7` | canonical v2 → registry 이동 |
| `v_journal_entries_with_attachments` | reader | `478747d1455ad25631fd99cd2e10d4b3` | additive canonical columns |

`integrity_check_registry.count_sql`이 앞의 integrity view 4개를 문자열로
참조한다. `pg_depend`가 보호하지 않으므로 반드시 다음 순서를 사용한다.

1. canonical v2 view 생성
2. old/v2 count shadow 비교
3. registry `count_sql`을 v2 이름으로 변경
4. daily integrity run green
5. old view runtime usage 0
6. old view 제거

## 6. Trigger binding — 5

| trigger | table | 현재 binding | 위험 |
|---|---|---|---|
| `zzz_guard_closed_period` | `journal_entries` | BEFORE INSERT | body soft reference |
| `trg_guard_opening_journal` | `journal_entries` | BEFORE INSERT OR `UPDATE OF journal_type` | hard column binding |
| `trg_validate_normal_journal_has_lines` | `journal_entries` | deferred AFTER INSERT OR `UPDATE OF journal_type,is_deleted,is_draft` | hard binding + deferrability |
| `trg_validate_je_store_id_required` | `journal_entries` | BEFORE INSERT OR UPDATE | body soft reference |
| `trg_validate_store_id_required` | `journal_lines` | BEFORE INSERT OR UPDATE | parent lookup soft reference |

### Trigger cutover transaction

1. 새 policy function을 additive로 설치한다.
2. old/new decision을 shadow 비교한다.
3. 짧은 maintenance transaction에서 target table lock을 얻는다.
4. old trigger를 제거한다.
5. canonical trigger를 동일 timing/order/deferrability로 생성한다.
6. trigger definition fingerprint와 negative test를 확인한다.
7. rollback 시 old definition을 정확히 복원한다.

`CASCADE`는 사용하지 않는다. 특히 deferred constraint trigger의 timing을
일반 AFTER trigger로 바꾸면 line이 완성되기 전에 잘못 거절할 수 있다.

## 7. Cron transitive edge

직접 command에는 legacy routine 이름이 없지만 recursive call graph에서 다음
edge가 확인된다.

```text
year-end-closing
  → public.run_year_end_closing_cron
  → public.run_owner_withdrawal_closing
  → journal_type
```

| job | schedule | active |
|---|---|---:|
| `year-end-closing` | `0 0 1 1 *` | true |

branch에서는 inactive로 설치한다. closing writer와 annual-close dry-run이
green이 된 뒤에만 활성화한다.

## 8. App / Edge source

문자열 검색 11개 파일을 의미별로 분리한 결과:

| source | 판정 | 처리 |
|---|---|---|
| `JournalFlowModel` | 실제 DB JSON legacy key 소비 | canonical → alias → legacy fallback 적용 |
| `JournalFlow` property | 호환 property 이름, 실제 판단 사용 0 | reader 관찰 후 후속 rename |
| `ai-test-runner` | `journal_type`을 deprecated로 탐지 | 유지 |
| cash-location route/page의 `journalType` | journal/real 화면 mode | DB 의존성에서 제외 |
| formatter의 `journalType` | presentation label | DB 의존성에서 제외 |
| `JournalRpcParams` 주석 | trigger legacy 설명 | trigger cutover 때 갱신 필요; `lib/core` 승인 필요 |

`JournalFlowModel`은 다음 우선순위로 이미 additive 전환했다.

```text
journal_detail_type → detail_type → journal_type
```

targeted Flutter test 3개가 canonical 우선, alias, legacy fallback을 각각
검증한다.

## 9. 정확한 전체 배포 순서

1. dependency/hash evidence freeze
2. preventive validators와 runtime telemetry
3. operation/period/classification/claim 객체 additive 설치
4. writer/orchestrator 6개 이관
5. guard/policy 7개 shadow 및 trigger cutover
6. reader/API 12개 additive 전환
7. 앱/Edge canonical-first 배포
8. view 5개 교체
9. registry dynamic edge 4개 이동
10. year-end cron branch rehearsal
11. 월말을 포함한 legacy runtime usage 0 관찰
12. DB/app/Edge/BI static reference 0
13. 독립 maintenance release에서 `DROP COLUMN ... RESTRICT`
14. 전체 회귀·rollback drill

## 10. Zero gate

Contract 직전 다음이 모두 충족되어야 한다.

- routine body legacy reference: 0
- view definition legacy reference: 0
- trigger body legacy reference: 0
- trigger `UPDATE OF journal_type` binding: 0
- registry direct/transitive legacy edge: 0
- cron transitive legacy edge: 0
- app/Edge/BI/released client runtime read: 0
- 신규 `journal_type` write: 0
- 기존 row의 canonical semantic coverage: 100%

기존 131개 non-null 값 자체는 zero gate가 아니다. 이를 NULL로 백필하지 않고
semantic coverage evidence를 보존한 뒤 마지막 column drop에서 제거한다.
