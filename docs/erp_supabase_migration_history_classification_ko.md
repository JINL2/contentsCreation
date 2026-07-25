# Storebase Supabase Migration History 분류와 Baseline 계약

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-24  
> 운영 DB: PostgreSQL 15.8  
> 상태: production 읽기 전용 catalog/history 조사, 원격 history 변경 없음

## 1. 결론

현재 원격 migration history는 schema history와 operations ledger 역할이 섞여
있다. 이를 그대로 data-less branch에서 재생하면 특정 production row를
전제로 한 보정 migration 때문에 실패한다. 또한 운영에 존재하는
`erp_event_catalog`, `integrity_check_registry`의 관련 migration history가
각각 0개라 blocker만 제거해도 ERP SSOT가 완전히 재현되지 않는다.

해결책은 단순히 2,567개 migration을 한 파일로 합치는 것이 아니다. 다음
5개 artifact로 책임을 분리해야 한다.

| Artifact | 책임 | branch replay |
|---|---|---|
| Schema Baseline | 현재 table/type/function/view/trigger/policy/ACL 구조 | 필수 |
| Reference Seed | 계정·detail/event catalog 등 환경 독립 기준 데이터 | 필수 |
| Synthetic Test Seed | 가짜 회사·store·user·회계 edge case | test 전용 |
| Operation Manifest | extension, cron, storage bucket, Vault placeholder | 환경별 적용 |
| Production Correction Ledger | 과거 운영 row 보정과 증거 | 재실행 금지 |

Production Correction Ledger는 “이미 실행된 감사 이력”이지 새 환경을 만드는
schema definition이 아니다.

## 2. 실측 기준선

| 항목 | 값 |
|---|---:|
| 원격 migration | 2,567 |
| 기간 | 2025-06-13 ~ 2026-07-23 |
| statement 저장량 | 약 6,131 KiB |
| DML 문자열 신호 | 1,083 |
| `DO` block | 99 |
| `DO + DML` | 42 |
| `DO + DML + RAISE EXCEPTION` | 25 |
| 위 조건 + UUID literal | 4 |
| cron 신호 | 23 |
| Vault 신호 | 2 |
| Storage table 신호 | 5 |
| pg_net 신호 | 12 |
| `CREATE INDEX CONCURRENTLY` 신호 | 0 |
| extension version 고정 신호 | 0 |
| 이름상 backfill/cleanup/seed 신호 | 64 |
| `journal_detail_types` 관련 history | 16 |
| `erp_event_catalog` 관련 history | 0 |
| `integrity_check_registry` 관련 history | 0 |

문자열 신호는 후보 수다. 함수 본문 안의 DML과 `RAISE EXCEPTION`도 포함하므로
각 migration의 최상위 실행 문맥을 검토해야 한다.

## 3. Data-less branch blocker

### 문제

`20260703094410_activate_cost_tracking_test_company_7a2545e0_fifo_backfill`
는 특정 production test company와 owner UUID를 사용한다.

### 왜 문제인지

- `inventory_cost_settings`에 해당 company 설정을 INSERT한다.
- 해당 company의 양수 재고를 cost layer와 ledger로 backfill한다.
- 생성 layer가 0이면 `ABORT_LAYER_LEDGER_MISMATCH` 예외를 발생시킨다.
- Supabase branch는 migration을 seed보다 먼저 실행한다.
- data-less branch에는 company/current-stock row가 없다.

따라서 company FK 또는 명시적인 zero-layer 예외에서 반드시 실패한다.

확인된 statement hash는
`67ef654a2c1042f05b2a671e353f99ff`다.

### 해결방안

이 migration을 Schema Baseline에서 제외하고 Production Correction Ledger에
보존한다. Reference/Synthetic Seed가 이 운영 UUID를 재현해서는 안 된다.

원격 history 자체를 수정하려면 다음이 모두 준비된 별도 maintenance 작업이어야
한다.

1. 기존 history와 statement hash backup
2. current schema dump와 ACL/RLS fingerprint
3. DML/cron/storage/Vault 재구성 manifest
4. 로컬 PG15 full restore
5. PG17/18 forward-compatibility restore
6. 새 data-less branch green
7. remote history rollback 절차

## 4. 추가 고위험 migration 판정

### `20260515073007_stock_flow_manual_chain_rebuild`

- 특정 cash location/flow UUID와 시간을 사용한다.
- 빈 DB에서는 SELECT 결과가 NULL이고 UPDATE가 0건이다.
- `ABS(NULL) > 0.01`은 true가 아니므로 예외 없이 no-op으로 끝난다.
- branch blocker는 아니지만 Production Correction Ledger로 분리해야 한다.

### `20260514093422_stock_flow_chain_reconstruction_apply`

- 두 production company UUID의 stock-flow chain을 백업 후 보정한다.
- 빈 DB에서는 backup/update count가 모두 0이고 검증도 0이어서 no-op이다.
- branch blocker는 아니지만 schema baseline에 포함할 이유가 없다.

### `20260709093443_cost_tracking_reset_v1_pre_switch_journal_alignment`

- business row가 아니라 기존 함수의 `pg_proc.prosrc` 문자열을 읽어
  `replace()`한 뒤 `CREATE OR REPLACE FUNCTION`을 동적 실행한다.
- 정확한 source anchor가 없으면 `NO_OP: anchors not matched`로 실패한다.
- 순차 replay에는 의존하지만 schema baseline에는 최종 함수 정의만 들어가야
  한다.
- 이런 source-patching migration은 최종 object DDL로 squash하지 않으면
  장기 재현성을 보장하기 어렵다.

## 5. 분류 규칙

### 5.1 Schema Baseline

포함:

- application-owned schema
- enum/domain/type
- sequence
- table/partition
- column default/identity/generated expression
- PK/FK/UNIQUE/CHECK/exclusion constraint
- non-concurrent index
- function/procedure의 최종 정의
- view/materialized view의 최종 정의
- trigger
- RLS enable/force와 policy
- owner/GRANT/REVOKE/default privileges
- comments 중 운영 계약에 필요한 것

제외:

- business row UPDATE/DELETE
- 특정 company/user/store/journal UUID
- 과거 backup table과 correction evidence
- function source text patch의 중간 단계
- cron job row
- Vault secret value
- production notification/webhook URL

### 5.2 Reference Seed

다음 조건을 모두 만족하는 데이터만 포함한다.

1. tenant와 무관한 deterministic key
2. 새 환경에도 반드시 존재해야 함
3. 비밀·개인정보·운영 URL 없음
4. idempotent UPSERT 가능
5. 삭제/비활성 정책이 명시됨

예:

- `journal_detail_types`
- `erp_event_catalog`
- 통화/계정 category metadata
- integrity check definition 중 환경 독립 항목

회사별 account row처럼 tenant 생성 시 파생되는 데이터는 global reference
seed가 아니라 company bootstrap function의 책임으로 둔다.

### 5.3 Operation Manifest

다음은 schema dump/squash와 별도로 관리한다.

- extension 이름과 설치 schema
- cron name/schedule/owner/command hash
- storage bucket 설정과 policy
- Vault secret “이름”과 required/optional 여부
- Edge Function name과 required secret name
- pg_net outbound target allowlist

secret value와 production URL은 repo에 넣지 않는다.

### 5.4 Production Correction Ledger

각 correction은 다음 evidence만 유지한다.

- version/name/hash
- 목적과 승인자
- 대상 scope의 익명화된 count
- pre/post invariant
- backup/rollback 위치
- 실행 시각과 결과

새 branch에서는 실행하지 않는다.

## 6. Baseline 획득 방법

Supabase CLI는 현재 access token으로 프로젝트 목록을 읽을 수 있지만,
`pg_dump`에는 linked project와 DB password 또는 임시 DB access token이
필요하다.

장기 database password를 채팅으로 전달받지 않는다. 권장 순서는 다음과 같다.

1. Supabase Dashboard 로그인
2. 만료되는 temporary database access 사용 가능 여부 확인
3. 임시 작업 디렉터리에서만 project link
4. `supabase db dump --schema public,private,...` 실행
5. credential/link metadata 폐기
6. dump에서 secret/URL/production UUID scan
7. dump hash와 운영 catalog fingerprint 비교

임시 접근이 불가능하면 catalog exporter를 작성하되, table/function만 뽑는
부분 exporter를 완전한 baseline으로 오인하지 않는다. ACL, RLS, policy,
default privilege, owner, trigger order, extension dependency까지 모두 포함해야
한다.

## 7. 검증 매트릭스

| Gate | PG15 | PG17/18 | Supabase branch |
|---|---:|---:|---:|
| 빈 DB baseline restore | 필수 | 필수 | 필수 |
| schema fingerprint | 운영과 동일 | forward compatible | 운영 계약과 동일 |
| function signature/result | 동일 | 동일 | 동일 |
| trigger count/order/deferrability | 동일 | 동일 | 동일 |
| RLS/policy/ACL | 동일 | 동일 | 동일 |
| Reference Seed idempotency | 2회 적용 green | green | green |
| production UUID/PII/secret scan | 0 | 0 | 0 |
| cron disabled-by-default | 해당 없음 | 해당 없음 | green |
| Release 2A/B/C install | green | green | green |
| concurrency/fault injection | green | green | green |

## 8. TODO

- [x] 원격 history 규모와 위험 신호 집계
- [x] 확정 data-less blocker 판정
- [x] UUID 고위험 후보의 빈 DB 동작 검토
- [ ] temporary database access로 current schema-only dump
- [x] installed extension manifest
- [x] final cron/storage/Vault/pg_net operation manifest
- [x] reference seed 대상 테이블과 row hash
- [x] SSOT table의 remote history coverage
- [x] deterministic reference seed SQL과 PG18 2회 적용
- [ ] production correction version manifest
- [ ] PG15 빈 DB restore
- [ ] PG17/18 forward restore
- [ ] data-less branch 재생성
