# ERP Journal 권한·보안 경계 이관 플랜

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-23  
> 상태: Supabase catalog 읽기 전용 감사 완료, 운영 변경 없음  
> 적용 원칙: DRY · SRP · SSOT · 최소권한 · 명시적 신뢰 경계

## 1. 결론

현재 전표 table을 `anon`이 직접 쓰는 구조는 아니다. 핵심 위험은 table RLS보다
`SECURITY DEFINER` 함수 경계에 있다.

- canonical writer `insert_journal_with_everything_utc`가 `PUBLIC`과 `anon`에게도
  실행 가능하다.
- 추가 전표 생성 함수 네 개도 `PUBLIC`/`anon` 실행 가능 후보다.
- 조사 범위의 `SECURITY DEFINER` 함수 대부분이 `public` 또는 `pg_temp`를
  포함한 `search_path`를 사용한다.
- `service_role`은 RLS를 우회하고 journal table 전체 DML 및 `private` schema
  접근이 가능하다.
- 세 public 함수 본문에서 authorization/bearer와 JWT-shaped literal 신호가
  함께 검출되었다.
- 미래 함수의 기본 권한도 다시 넓은 실행권한을 만들 수 있다.

따라서 즉시 모든 권한을 회수하는 방식이 아니라 다음 순서를 지켜야 한다.

1. 현재 ACL·함수 hash·호출자를 증거로 고정한다.
2. 노출된 credential을 회전하고 DB 본문에서 제거한다.
3. `SECURITY DEFINER` 함수의 이름 해석을 안전하게 만든다.
4. 사용자 writer와 system writer의 인증·actor 규칙을 분리한다.
5. 실제 앱·Edge·cron 호출자를 canonical adapter로 이관한다.
6. 관찰 결과가 0이 된 legacy/anon/core 권한만 회수한다.
7. 마지막에 direct table DML과 미래 default privilege를 잠근다.

## 2. 목표 권한 모델

```mermaid
flowchart LR
    A["anon"] --> X["전표 작성 불가"]
    U["authenticated user"] --> C["public user command"]
    S["trusted system / cron"] --> Y["public system adapter"]
    C --> V["인증·회사·기간·멱등성 검증"]
    Y --> W["system capability·source·allowlist 검증"]
    V --> K["private journal core"]
    W --> K
    K --> T["journal_entries + journal_lines"]
    R["service_role"] -. "직접 table DML 금지 원칙" .-> T
```

### 역할별 목표

| 역할 | 목표 권한 |
|---|---|
| `PUBLIC` | journal command 실행권한 없음 |
| `anon` | journal read/write command 실행권한 없음 |
| `authenticated` | 승인된 user command만 실행 |
| trusted Edge/cron | 승인된 system adapter만 실행 |
| `service_role` | 기술적으로 RLS를 우회하지만, 애플리케이션 계약상 direct DML 금지 |
| DB owner | migration·복구·승인된 운영 작업 |

`service_role`은 하나의 업무 역할이 아니다. 강력한 기술 자격증명이다. 이를
모든 system event의 포괄적 권한으로 사용하면 어떤 업무가 어떤 권한으로
작성되었는지 증명할 수 없다. system adapter마다 허용 event와 source를
좁혀야 한다.

## 3. 현재 증거 스냅샷

### 3.1 schema와 table

- `public`: 네 감사 역할 모두 `USAGE`, `CREATE`는 없음
- `private`: `service_role`만 `USAGE`
- `maintenance`: 네 감사 역할 모두 `USAGE`와 direct table grant 없음
- journal 핵심 table:
  - `authenticated`: `SELECT`, `REFERENCES`, `TRIGGER`
  - `service_role`: 전체 DML 및 `TRUNCATE`
  - `PUBLIC`, `anon`: direct table grant 없음
- journal table은 RLS가 켜져 있으나 force-RLS는 아니다.
- `service_role.rolbypassrls = true`

따라서 `maintenance`의 RLS가 꺼진 사실은 현재 API 노출 증거가 아니다.
schema USAGE와 table grant가 없기 때문이다. 반대로 `service_role` 경로는
RLS 자체로 통제할 수 없다.

### 3.2 중요 함수

| 함수 | 현재 실행 역할 | 주요 문제 | definition hash |
|---|---|---|---|
| `insert_journal_with_everything_utc` | `PUBLIC`, `anon`, `authenticated`, `service_role` | user writer가 anonymous callable, writable search path | `61fc971068beff40c0c93df62afb166f` |
| `insert_journal_system` | `service_role` | system boundary가 service credential 하나에 의존 | `80c27ae29801511ff24ea440b438a41c` |
| `cancel_journal_with_everything_utc` | `authenticated`, `service_role` | search path hardening 필요 | `7c2370358712e3d4057275f62f586ffd` |
| `private._journal_write_core` | grant는 광범위, 실질 접근은 `service_role` | core ACL 과다, RLS 우회 경로 | `368d60537d500f66da33232d25666c0d` |
| `store_commit_opening_ledger` | `authenticated`, `service_role` | opening adapter와 core 계약 검증 필요 | `35877976dc882e1a1a8ef33c25730998` |
| `run_year_end_closing_cron` | `service_role` | cron capability·idempotency 경계 필요 | `4fceaceb10ba60c377d8705ac7306916` |
| `send_notification_to_edge_function` | `authenticated`, `service_role` | credential literal signal, writable search path | `c84ed88bf4caadc96296befd03c7636d` |

추가로 `create_deferred_expense`, `create_past_expense`,
`inventory_create_invoice_v8`, `post_due_deferred_amortization`이
`PUBLIC`/`anon` 실행 가능 전표 생성 후보로 확인되었다.

### 3.3 구조적 통계

조사 범위에서 관련 함수는 `public` 179개, `private` 14개,
`maintenance` 1개였다.

- `SECURITY DEFINER`: `public` 124, `private` 12, `maintenance` 1
- unsafe/missing search path:
  - `public`: writable 124
  - `private`: writable 11, missing 1
- 조사 범위의 dynamic SQL 신호: 0

위 숫자는 124개가 모두 취약하다는 뜻은 아니다. 정적 SQL이어도
`SECURITY DEFINER`가 호출자보다 높은 권한으로 실행되므로 object name,
인증, actor, company scope, ACL을 함께 검토해야 한다는 뜻이다.

더 넓은 journal dependency pattern을 사용하는 최종 운영 gate baseline은
다음과 같다.

| gate | 현재값 | 목표 |
|---|---:|---:|
| journal 관련 routine | 190 | inventory 기준값 |
| public/anon executable | 13 | 0 |
| unsafe/missing definer path | 131 | 0 |
| credential literal signal | 3 | 0 |

앞의 schema별 통계와 gate 통계는 검색 범위가 다르므로 숫자를 직접 합산하지
않는다. gate는 배포 전후 같은 쿼리로 추세와 최종 0을 판정한다.

## 4. 문제 → 왜 문제인지 → 해결방안 → 검증방안 → TODO

### 문제 1 — canonical writer가 anonymous callable임

#### 왜 문제인지

`insert_journal_with_everything_utc`는 `SECURITY DEFINER`이고 `public` schema에
있으며 `PUBLIC`/`anon`도 실행할 수 있다. 내부에 company access check가
있더라도 다음 문제가 남는다.

- 인증되지 않은 호출의 실패가 구현 세부사항에 의존한다.
- future refactor에서 검증 하나가 빠지면 권한이 자동으로 넓어진다.
- 함수 signature 자체가 공개 API가 되어 attack surface가 커진다.
- actor를 입력값에서 받는다면 감사 trail 위조 가능성이 생긴다.

#### 해결방안

user command는 다음 계약을 가져야 한다.

- `PUBLIC`, `anon`: `EXECUTE` 없음
- `authenticated`: `EXECUTE` 허용
- `auth.uid()`가 NULL이면 즉시 실패
- actor/user ID는 client parameter를 신뢰하지 않고 server context에서 산출
- company membership, company scope, event allowlist를 command boundary에서 검증
- 저수준 core는 검증 결과만 받아 atomic header+lines insert 수행

권한 회수는 앱의 익명 세션 의존 여부와 실제 호출자를 확인한 뒤 시행한다.

#### 검증방안

- `anon`과 unauthenticated JWT 호출은 권한 오류로 실패한다.
- 정상 사용자는 자기 회사에만 작성 가능하다.
- 다른 사용자의 actor ID를 전달해도 저장 actor는 `auth.uid()`와 일치한다.
- 잘못된 회사, 닫힌 기간, 불균형 lines는 모두 원자적으로 실패한다.
- 정상 golden posting 결과는 변경 전과 동일하다.

#### TODO

- [ ] 실제 앱의 writer 호출 시 세션/JWT 상태 조사
- [ ] actor parameter별 server-derived 전환표 작성
- [ ] anonymous denial shadow telemetry 추가
- [ ] caller 이관 후 `PUBLIC`/`anon` EXECUTE 회수

### 문제 2 — 여러 public writer가 canonical 경계를 우회함

#### 왜 문제인지

deferred expense, past expense, inventory invoice, amortization 등 별도 함수가
각자 전표를 작성하면 권한·기간·분류·멱등성 검증이 분산된다. 이것은:

- DRY: 같은 검증이 여러 함수에 복제됨
- SRP: 업무 command가 저장 알고리즘까지 소유함
- SSOT: writer마다 다른 규칙이 사실상의 진실이 됨
- 확장성: 새 event마다 direct INSERT 경로가 늘어남

#### 해결방안

각 업무 함수는 얇은 command adapter로 만든다.

```text
business command
  -> command-specific validation and payload mapping
  -> canonical user/system writer
  -> private atomic core
```

adapter는 event-specific 입력을 posting command object로 변환할 뿐
`journal_entries`나 `journal_lines`를 직접 수정하지 않는다.

#### 검증방안

- writer dependency graph에서 table 직접 writer는 private core와 승인된
  migration/repair path뿐이다.
- 모든 adapter가 동일 period resolver, integrity registry, idempotency
  규칙을 통과한다.
- 기존 함수별 golden journal header/line aggregate가 동일하다.
- `anon` executable posting adapter가 0이다.

#### TODO

- [ ] 네 anonymous callable 함수의 실제 caller와 event mapping 확정
- [ ] direct INSERT/UPDATE dependency 목록을 adapter별 이관
- [ ] canonical writer 호출 shadow compare
- [ ] zero-use 이후 legacy writer 권한·함수 제거

### 문제 3 — `SECURITY DEFINER`의 object name 해석이 넓음

#### 왜 문제인지

현재 관련 definer 함수 다수가 `public`, 일부는 `pg_temp`를 포함한
`search_path`를 사용한다. 현재 앱 역할에 `public CREATE`가 없으므로 즉시
object replacement가 가능한 상태라는 뜻은 아니다. 그러나:

- owner나 미래 migration이 같은 이름의 object를 만들 수 있다.
- 임시 object가 먼저 해석되는 구성은 privilege escalation 가능성을 만든다.
- 함수가 어떤 table/function을 호출하는지 schema 변경에 따라 달라질 수 있다.

#### 해결방안

가장 강한 목표는 모든 object를 schema-qualified하고 function-level
`search_path`를 최소화하는 것이다.

- 우선안: 모든 relation/function/type을 완전 수식하고 최소 search path 사용
- 불가피한 경우: 신뢰 schema만 고정하고 `pg_temp`는 명시적으로 마지막
- `public`을 신뢰 path로 가정하지 않음
- extension function도 설치 schema를 명시
- 변경 전후 `pg_get_functiondef` hash와 dependency를 고정

124개를 일괄 변경하지 않는다. journal write graph에서 시작해 leaf에서
core 방향으로 작은 batch를 배포한다.

#### 검증방안

- 변경 함수가 compile되고 모든 referenced object가 같은 OID로 해석된다.
- temp/public shadow object를 만든 제한 역할의 negative test가 실패한다.
- golden posting, cancellation, opening, closing, cron이 동일하다.
- unsafe/missing search path count가 release마다 단조 감소한다.

#### TODO

- [ ] journal call graph 순서로 search-path hardening batch 작성
- [ ] function별 referenced object OID snapshot
- [ ] extension/auth/private object 완전 수식
- [ ] private missing-search-path 함수 우선 수정

### 문제 4 — `service_role`이 RLS와 private 경계를 모두 우회함

#### 왜 문제인지

`service_role`은 RLS를 우회하고 journal table 전체 DML, `private` schema
USAGE, core 실행이 가능하다. Edge Function 하나가 침해되거나 구현자가
편의를 위해 direct INSERT를 하면 canonical integrity contract를 건너뛴다.

#### 해결방안

- Edge/cron은 raw service client로 table을 쓰지 않고 system adapter만 호출
- system adapter마다 `source`, `event_kind`, company scope allowlist
- idempotency key를 업무 사건에서 결정적으로 생성
- service credential 접근 로그와 배포 owner를 관리
- private core의 `PUBLIC`/`anon`/`authenticated` grant를 명시적으로 회수
- 장기적으로 direct table DML은 별도 migration/operator role로 분리

Supabase 운영 특성상 `service_role` 자체의 BYPASSRLS를 제거하려고 하지
않는다. 대신 자격증명의 사용 위치와 호출 API를 제한한다.

#### 검증방안

- Edge/cron source에서 journal table direct DML 참조가 0이다.
- system adapter가 미허용 event/source/company를 거부한다.
- 동일 idempotency key의 동시 호출은 journal 하나만 만든다.
- service credential 사용 위치가 승인된 deployment 목록과 일치한다.

#### TODO

- [ ] 실제 Edge Function source 접근 후 direct DML 검색
- [ ] cron별 system capability matrix 작성
- [ ] private core ACL 최소화
- [ ] service credential rotation·owner·incident runbook 작성

### 문제 5 — DB 함수 본문에 credential literal 신호가 있음

#### 왜 문제인지

읽기 전용 detector에서 다음 세 함수가 authorization/bearer keyword와
JWT-shaped literal 신호를 함께 보였다.

- `fn_process_queue_immediately`
- `send_notification_to_edge_function`
- `trigger_ai_test_on_insert`

각 신호가 모두 현재 유효한 secret이라는 뜻은 아니므로 발급자와 사용처를
확인해야 한다. 그러나 함수 definition을 읽을 수 있는 운영자, backup, 로그,
migration artifact에 credential 후보가 복제되는 구조 자체는 제거해야 한다.
함수 hash를 바꾸거나 ACL을 좁혀도 이미 노출된 credential의 효력은
사라지지 않는다.

#### 해결방안

이 항목은 코드 수정보다 credential rotation이 먼저다.

1. 세 함수별 credential 후보의 발급자·scope·사용처·현재 효력을 식별한다.
2. 새 secret을 Vault 또는 승인된 runtime secret injection에 저장한다.
3. 함수는 secret literal 없이 승인된 호출 경계를 사용한다.
4. 구 credential을 폐기한다.
5. backup/log/repository 노출 범위를 incident 기록에 남긴다.

secret 값은 감사 SQL, 문서, 로그에 출력하지 않는다.

#### 검증방안

- DB function definition에서 credential literal detector가 0이다.
- 식별된 모든 구 credential은 실제 호출에 실패한다.
- queue, AI test, notification의 새 경로가 정상이다.
- secret 값이 migration diff와 application log에 나타나지 않는다.

#### TODO

- [ ] 세 함수의 credential 소유자와 rotation 승인 확보
- [ ] Vault/runtime secret 경로 선택
- [ ] notification smoke test 준비
- [ ] rotation 후 구 credential 폐기 증거 저장

### 문제 6 — default privilege가 미래 노출을 재생성함

#### 왜 문제인지

현재 `public`의 default privilege는 owner에 따라 새 함수에
`anon`/`authenticated`/`service_role` 실행권한을 자동 부여할 수 있다.
현재 함수 ACL만 고쳐도 다음 배포에서 같은 문제가 다시 생긴다.

#### 해결방안

- object owner별 default ACL을 명시적으로 설계
- 새 함수는 기본 `PUBLIC` EXECUTE 없음
- public API 함수만 migration에서 역할별로 명시 GRANT
- 새 table도 authenticated/anon 자동 DML을 금지하고 필요 grant만 명시
- CI에서 unexpected effective privilege를 실패 조건으로 둠

기존 object ACL과 future default ACL은 별도 migration으로 다룬다.

#### 검증방안

- test owner로 새 함수를 만들었을 때 `PUBLIC`/`anon` 실행 불가
- 승인된 API migration만 `authenticated` 실행 가능
- 새 table의 direct write가 기본 차단됨
- owner별 `pg_default_acl` snapshot이 승인 matrix와 일치

#### TODO

- [ ] `postgres`, `supabase_admin` owner별 default ACL 승인
- [ ] default privilege migration/rollback 작성
- [ ] CI privilege drift query 연결
- [ ] 신규 object 보안 checklist 적용

### 문제 7 — RLS 정책의 이름만으로 쓰기 차단을 증명할 수 없음

#### 왜 문제인지

`journal_entries`와 `journal_lines` 정책은 command `ALL`, role `public`이다.
현재 authenticated에 direct INSERT/UPDATE/DELETE grant가 없어 실제 table
write는 차단되지만, future grant 하나로 정책의 `WITH CHECK` 의미가 중요해진다.
또 owner와 service role은 RLS를 우회한다.

#### 해결방안

- ACL과 RLS를 함께 검증한다.
- journal table direct write는 명시적으로 금지하고 RLS는 2차 방어선으로 둔다.
- policy expression은 company membership SSOT helper 하나를 사용한다.
- `FORCE ROW LEVEL SECURITY`는 owner/maintenance 영향 분석 후 별도 결정한다.
- `maintenance`와 PostGIS `spatial_ref_sys`에 RLS를 기계적으로 켜지 않는다.

#### 검증방안

- role별 table privilege × RLS policy matrix가 승인 상태와 일치한다.
- wrong-company SELECT와 모든 direct DML negative test가 실패한다.
- policy helper와 writer company check가 동일 membership SSOT를 사용한다.
- maintenance schema와 `spatial_ref_sys`의 실효 접근권한을 별도 검증한다.

#### TODO

- [ ] RLS `USING`/`WITH CHECK` semantic review
- [ ] company membership helper 중복 제거
- [ ] table direct DML 회수 전 caller zero-use 확인
- [ ] force-RLS 영향 실험

### 문제 8 — 권한 회수 순서를 틀리면 정상 앱·cron이 중단됨

#### 왜 문제인지

현재 maintenance usage registry가 충분히 채워져 있지 않고 실제 Storebase
앱·Edge source도 workspace에 없다. 이 상태에서 grant를 먼저 회수하면
transaction posting, opening, closing, inventory, notification이 중단될 수 있다.

#### 해결방안

모든 권한 변경은 expand → migrate → observe → contract 순서로 한다.

- 새 adapter와 안전한 권한을 additive 배포
- old/new 결과 shadow compare
- 실제 caller release 이관
- 최소 한 배포 cycle과 승인된 관찰 기간 동안 legacy call 0 확인
- 그 뒤 revoke/drop

#### 검증방안

- caller inventory coverage 100%
- legacy endpoint usage가 client release별로 0
- cron 두 cycle 이상 성공
- rollback 함수 definition, ACL, owner, hash가 사전 저장됨
- 장애 시 grant만 되돌려도 즉시 복구 가능

#### TODO

- [ ] Storebase 앱 repository와 Edge source 확보
- [ ] RPC usage instrumentation 연결
- [ ] ACL canary release 설계
- [ ] rollback rehearsal

## 5. 단계별 배포 순서

### S0 — 읽기 전용 baseline

- function identity, owner, ACL, security mode, config, definition hash
- schema/table ACL, RLS, policy metadata
- default ACL
- role BYPASSRLS
- 실제 caller와 runtime usage

통과 조건: snapshot 재실행 결과가 안정적이고 모든 변경 대상에 owner가 있다.

### S1 — credential incident 처리

- 새 secret 발급
- literal 제거 경로 배포
- notification smoke test
- 구 credential 폐기

통과 조건: detector 0, 구 credential 무효, 기능 정상.

### S2 — `SECURITY DEFINER` hardening

- journal leaf adapters부터 schema qualification
- core와 canonical writer 순차 hardening
- hash·OID dependency·golden output 비교

통과 조건: journal write graph의 unsafe path 0, 회귀 0.

### S3 — actor·company·system capability 경계

- user actor는 server-derived
- user command와 system adapter 분리
- event/source/company allowlist
- deterministic idempotency

통과 조건: 역할·회사·event negative test 전부 실패, 정상 test 성공.

### S4 — caller migration

- 앱, Edge, cron, BI, 직접 PostgREST caller inventory
- 새 endpoint 배포
- shadow compare
- client release별 사용량 관찰

통과 조건: legacy caller 0, 신규 오류율·중복률 baseline 이하.

### S5 — 함수 ACL contract

- `PUBLIC`/`anon` journal EXECUTE 회수
- authenticated는 승인 user command만 유지
- private core는 승인 adapter/owner 경계로 최소화
- unused legacy writer 실행권한 회수

통과 조건: privilege matrix 일치, 정상 앱·cron 성공.

### S6 — table DML·default privilege contract

- application service의 direct journal DML 제거
- owner별 default ACL 최소화
- CI drift gate 적용

통과 조건: direct writer graph에 승인 core만 남고 신규 object 기본 노출 0.

### S7 — 운영 감시

- ACL drift
- definer unsafe search path
- anonymous executable writer
- direct DML usage
- credential literal
- duplicate/idempotency violation

통과 조건: 모든 integrity/security check가 registry에서 연속 PASS.

## 6. 회귀 검증 매트릭스

| 시나리오 | 기대 결과 |
|---|---|
| unauthenticated canonical posting | 권한 단계에서 실패 |
| authenticated, 자기 회사 | 성공 |
| authenticated, 다른 회사 | 실패 |
| actor 위조 | 실패하거나 server actor로 강제 |
| 닫힌 기간 | 실패 |
| 존재하지 않는/타사 period | 실패 |
| 불균형 lines | 원자적 실패 |
| duplicate idempotency key 동시 호출 | journal 1개 |
| cancellation 동시 호출 | cancellation 1개, reciprocal link 일치 |
| opening commit 동시 호출 | opening journal 1개 |
| 승인 system event | 성공 |
| 미승인 system source/event | 실패 |
| anon legacy writer | 실패 |
| service direct table DML | 애플리케이션 경로에서 탐지·차단 |
| year-end cron 재실행 | 중복 closing 없음 |

## 7. 롤백 원칙

- ACL 변경은 function body 변경과 분리한다.
- 각 release 전에 owner, identity arguments, ACL, `proconfig`, hash를 저장한다.
- body rollback은 정확한 이전 definition artifact로만 수행한다.
- 권한 회수 장애 시 최소 grant만 복구하고 broad `PUBLIC` grant는 복구하지 않는다.
- credential rotation은 rollback하지 않는다. 새 credential 문제는 새 credential을
  다시 발급해 해결한다.
- direct table DML 회수는 caller zero-use와 복구 adapter 확인 후 시행한다.

## 8. DRY·SRP·SSOT·객체화 측면의 이득

| 원칙 | 적용 | 이득 |
|---|---|---|
| DRY | 권한·회사·기간·멱등성 검증을 공통 command boundary로 수렴 | 누락과 함수별 규칙 차이 감소 |
| SRP | business adapter, policy validator, atomic core 분리 | 변경 영향과 테스트 범위가 작아짐 |
| SSOT | actor·company membership·period·event catalog 각각 한 곳 | 감사 결과와 실행 결과가 일치 |
| 객체화 | posting command와 line value object를 명시 | 새 업무 event가 저장 알고리즘을 복제하지 않음 |
| 확장성 | user/system adapter + 동일 core | 새 모듈을 추가해도 무결성 경계 유지 |
| 감사성 | source/event/idempotency/actor를 server에서 확정 | 누가 왜 어떤 권한으로 썼는지 재현 가능 |

저수준 writer가 하나라는 뜻은 거대한 함수 하나가 모든 책임을 가져야 한다는
뜻이 아니다. 외부에서 관찰되는 atomic write 경로는 하나로 만들되, 그 앞의
정책 객체와 adapter는 책임별로 분리하는 것이 목표다.

## 9. 최종 완료 조건

- [ ] `PUBLIC`/`anon` executable journal writer 0
- [ ] journal `SECURITY DEFINER` unsafe/missing search path 0
- [ ] DB function body의 credential literal 0, 구 credential 폐기 완료
- [ ] user actor 100% server-derived
- [ ] system adapter capability matrix 100% 승인
- [ ] direct table writer는 private atomic core와 승인 운영 경로뿐
- [ ] private core ACL이 승인 역할로 최소화됨
- [ ] default privilege drift gate PASS
- [ ] 실제 앱·Edge·cron caller inventory와 runtime coverage 100%
- [ ] 권한·회사·기간·동시성·회계 무결성 회귀 PASS
- [ ] rollback rehearsal PASS
