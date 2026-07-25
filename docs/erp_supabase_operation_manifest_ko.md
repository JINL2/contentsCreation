# Storebase Supabase Operation Manifest

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-24  
> 상태: production 읽기 전용 기준선, secret/command/URL 원문 미수집

## 1. 목적

schema-only dump로 복원되지 않거나 branch에서 그대로 활성화하면 위험한 운영
객체를 분리한다.

- extension
- cron
- Storage bucket/policy
- Vault secret name
- outbound HTTP routine
- Edge Function

재실행 가능한 DB 기준선은
`erp_supabase_operation_manifest_readonly.sql`을 사용한다.

## 2. 현재 기준선

| 항목 | 현재 |
|---|---:|
| installed extension | 18 |
| cron job | 41 |
| active cron job | 41 |
| Storage bucket | 7 |
| Storage policy | 17 |
| `UPDATE` policy without explicit `WITH CHECK` | 5 |
| Vault secret name | 1 |
| app-owned outbound routine | 15 |
| Vault 참조 app routine | 10 |
| remote Edge Function | 21 |
| local Edge Function directory | 6 |

## 3. Extension

현재 설치:

- `fuzzystrmatch`
- `http`
- `hypopg`
- `index_advisor`
- `pg_cron`
- `pg_net`
- `pg_stat_statements`
- `pg_trgm`
- `pgcrypto`
- `pgjwt`
- `pgsodium`
- `plpgsql`
- `plpgsql_check`
- `postgis`
- `supabase_vault`
- `unaccent`
- `uuid-ossp`
- `vector`

Supabase 2026-08 변경으로 extension version clause는 무시될 예정이므로 새
baseline은 명시 version을 pin하지 않는다. 대신 설치 후 지원 version과
함수/type contract를 검증한다.

운영은 PostgreSQL 15.8이므로 PG15 restore를 우선하고 PG17/18을 forward
compatibility gate로 둔다.

## 4. Cron

현재 41개 job이 모두 active다. 새 branch에서는 모든 job을 inactive로 설치한
뒤 synthetic fixture와 outbound side-effect 차단을 확인하고 개별 활성화한다.

ERP/재무 필수 코호트:

| job | 책임 | `journal_type` 이관 관계 |
|---|---|---|
| `year-end-closing` | 연말 마감 | closing writer chain 이관 전 활성화 금지 |
| `integrity-journal-daily` | registry 기반 무결성 검사 | registry/view 이관 후 green 필요 |
| `monthly-depreciation-v2` | 감가상각 | canonical writer/event/source 필요 |
| `monthly-prepaid-amortization` | 선급비용 상각 | canonical writer/claim 필요 |
| `monthly-deferred-amortization` | 이연비용 상각 | canonical writer/claim 필요 |
| `erp-recon-daily` | ERP reconciliation | 새 claim/result-role 검증 |
| `cash-location-drift-full-daily` | cash-flow drift | legacy reader/flow 이관 검증 |

cron ID는 환경마다 달라질 수 있으므로 job name을 identity로 사용한다. 관리
시 `cron.job` 직접 UPDATE가 아니라 지원되는 cron function을 사용한다.

## 5. Storage

현재 bucket 7개:

| bucket | public | size limit |
|---|---:|---:|
| `counterparty_image` | true | 2 MiB |
| `icon` | true | 1 MiB |
| `inventory_image` | true | 5 MiB |
| `journal-attachments` | false | 5 MiB |
| `printer-setup` | true | 없음 |
| `profileimage` | true | 5 MiB |
| `support-attachments` | false | 5 MiB |

17개 Storage policy 중 5개 UPDATE policy의 `WITH CHECK`가 비어 있다.
이는 기존 row를 읽고 수정할 권한과 수정 후 새 bucket/path에 존재할 권한이
같은지 보장하지 못할 수 있다.

branch 복제 전에 다음을 검증한다.

1. object rename/path 변경이 가능한지
2. 다른 company prefix로 이동 가능한지
3. upsert에 필요한 SELECT/INSERT/UPDATE policy 조합
4. private bucket signed URL과 직접 SELECT 차단

production policy 수정은 별도 security 작업이며 이번 기준선 수집에서는 하지
않았다.

## 6. Vault와 outbound HTTP

Vault에는 `service_role_key` 이름 1개가 있다. 값은 수집하지 않았다.

앱 소유 routine 중 15개가 pg_net/Vault outbound 경로를 가지며 10개가 Vault를
참조한다. branch에서는 다음 규칙을 적용한다.

- production secret 값을 복사하지 않는다.
- secret name만 placeholder contract로 설치한다.
- outbound routine과 trigger는 기본 비활성화한다.
- mock endpoint/allowlist가 준비된 뒤 synthetic payload로 활성화한다.
- function definition과 host는 원문 대신 hash로 drift를 비교한다.

## 7. Edge Function drift

### Remote

21개:

- `ai-chat`
- `ai-progress-stream`
- `ai-respond-user`
- `ai-response-crud`
- `ai-response-entry`
- `ai-response-execute`
- `ai-sql-generator`
- `create-checkout-session`
- `create-portal-session`
- `delete-account`
- `embed-single-row`
- `fcm-native`
- `generate-ontology-embeddings`
- `import-pos-excel`
- `manager-shift-insert-user`
- `monthly-depreciation`
- `process-ocr-batch`
- `process-queue`
- `revenuecat-webhook`
- `shift-reminder-notifications`
- `stripe-webhook`

### Local

6개:

- `ai-test-runner`
- `create-checkout-session`
- `create-portal-session`
- `delete-account`
- `revenuecat-webhook`
- `stripe-webhook`

### Drift

- 공통: 5
- remote-only: 16
- local-only: `ai-test-runner` 1

현재 repo만으로 production Edge surface를 재구성할 수 없다. branch full
regression 전에 remote-only source의 원본 Git/배포 artifact를 회수하고,
각 함수의 secret contract와 `verify_jwt` 정책을 version control에 넣어야 한다.

remote source download는 현재 CLI 2.51에서 Docker 미실행 및 legacy bundle
parser 오류로 실패했다. 같은 다운로드를 반복하지 않고 다음 중 하나로
복구한다.

1. 원본 Git/CI artifact를 찾는다.
2. 최신 pinned Supabase CLI와 Docker 환경에서 download를 검증한다.
3. Dashboard에서 함수별 source export가 가능한 경우 읽기 전용으로 회수한다.

`revenuecat-webhook`, `stripe-webhook`은 remote metadata상 `verify_jwt=false`다.
웹훅 특성상 가능하지만 body signature 검증이 실제 source에 존재하는지 별도
security gate가 필요하다.

## 8. Branch 적용 순서

1. extension 설치
2. schema baseline
3. RLS/ACL/policy
4. reference seed
5. Storage bucket/policy
6. Vault placeholder name
7. Edge Function 배포 — production secret 없이
8. cron inactive 설치
9. synthetic fixture
10. RPC/trigger/Edge/outbound test
11. 필요한 cron만 개별 활성화

## 9. TODO

- [x] extension/cron/storage/Vault/outbound 기준선
- [x] remote/local Edge Function drift
- [x] production `READ ONLY + ROLLBACK` SQL 검증
- [ ] remote-only Edge source 원본 회수
- [ ] Edge secret-name/verify_jwt/signature manifest
- [ ] Storage UPDATE `WITH CHECK` security review
- [ ] branch용 inactive cron installer
- [ ] branch용 Vault placeholder installer
- [ ] outbound mock/allowlist
