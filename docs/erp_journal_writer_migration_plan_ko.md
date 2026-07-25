# ERP Journal Writer 의존성 이관 플랜

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-24  
> 상태: 운영 DB catalog·함수 정의 읽기 전용 감사 완료, 변경 미적용

## 1. 결론

`public.insert_journal_with_everything_utc`를 새 journal aggregate를 만드는
유일한 호환 진입점으로 유지하는 방향은 맞다. 그러나 “모든 업무 함수를
하나의 거대 함수로 합친다”는 뜻은 아니다.

- 외부: 기존 앱 계약을 보존하는 하나의 posting RPC
- 내부: 권한·회계일·기간·분류·균형·저장·보조원장을 나눈 SRP component
- 특수 workflow: 취소, 급여, 기초, 마감, mirror는 자기 업무 transaction을
  유지하되 journal 생성만 공통 posting service에 위임
- lifecycle trigger: soft delete cascade처럼 새 전표를 만들지 않는 mutation은
  writer와 분리하되 invariant와 audit를 갖춤

목표 구조는 다음과 같다.

```mermaid
flowchart TD
    A["기존 앱 RPC 계약"] --> B["insert_journal_with_everything_utc<br/>호환 adapter"]
    S["허용된 system workflow"] --> C["private system adapter"]
    X["취소·마감·급여·기초·mirror orchestrator"] --> D["PostingCommand"]
    B --> D
    C --> D
    D --> E["authorize + normalize"]
    E --> F["period + classification + validation"]
    F --> G["persist JournalAggregate"]
    G --> H["journal_entries + journal_lines"]
    G --> I["승인된 subsidiary adapters"]
```

## 2. 실측 writer topology

`erp_journal_contract_zero_gate_readonly.sql`의 운영 READ ONLY 결과는 다음
세 우회 축을 서로 분리해 고정했다.

| 우회 축 | 현재 | contract 목표 |
|---|---:|---:|
| private core 직접 caller (공개 facade 제외) | 4 | 0 |
| core를 우회한 header/line 직접 INSERT routine | 6 | 0 |
| `insert_journal_system` caller | 9 | 0 |

UPDATE/DELETE와 SQL 안내 문자열은 posting creation과 같은 지표로 세지 않는다.
취소·soft delete·복구·분류 trigger는 lifecycle/derived-state 정책으로 별도
분류하고, 새 aggregate를 만드는 INSERT만 single-writer hard gate로 삼는다.

### 2.1 공통 boundary를 이미 사용하는 업무 함수

다음 업무 함수들은 `insert_journal_with_everything_utc`를 호출한다.

- `create_deferred_expense`
- `create_past_expense`
- `create_transaction_from_template`
- `fn_confirm_journal_draft`
- `fn_cost_layer_decrease`
- `fn_cost_layer_increase`
- `fn_inventory_post_journal`
- `inventory_create_invoice_v8`
- `inventory_import_excel_with_journal_v1`
- `inventory_import_pos_with_journal_v1`
- `inventory_refund_invoice_v7`
- `inventory_rollback_session_v3`
- `inventory_submit_session_v7`
- `record_inventory_impairment_v3`
- `record_unearned_revenue`

이 15개는 첫 제거 대상이 아니라 호환성 회귀의 기준선이다.

### 2.2 core 직접 호출자

| caller | 역할 | 목표 |
|---|---|---|
| `insert_journal_with_everything_utc` | 사용자 호환 adapter | 유지, 내부 command로 교체 |
| `insert_journal_system` | system adapter | private·allowlist 방식으로 축소 |
| `private._opening_write_journal` | 기초전표 | opening command로 이관 |
| `insert_salary_with_journals` | 급여 | payroll group orchestrator로 이관 |
| `pay_employee_salary_all` | 급여 | payroll group orchestrator로 이관 |

공개 wrapper 외 4개 core bypass가 현재 탐지 기준선이다. business bypass를
먼저 이관하지 않고 core 권한을 revoke하면 기초·급여·cron이 중단된다.

### 2.3 직접 header/line INSERT writer

| 함수 | 현재 구조 | 핵심 위험 |
|---|---|---|
| `_journal_write_core` | 일반 header/line 및 보조원장 | 거대 책임, 기간 회사 누락 |
| `cancel_journal_with_everything_utc` | reversal 직접 생성 | `CURRENT_DATE` 기간을 회사 없이 조회, durable idempotency 없음 |
| `cash_location_delete_v2` | 잔액 writeoff 직접 생성 | period/source 없음, 계정 hardcode |
| `create_corresponding_journal` | header만 INSERT | 현행 header+lines 모델과 다른 legacy shape |
| `create_mirror_journal_for_counterparty_utc` | 상대회사 header/line/debt 직접 생성 | 회사 없는 기간, source/idempotency 없음 |
| `process_all_depreciation` | 감가상각 직접 생성 | description 기반 중복검사, period/source 없음 |
| `run_owner_withdrawal_closing` | closing 직접 생성 | description 기반 중복검사, actor/period/source 없음 |

### 2.4 직접 UPDATE이지만 posting creator가 아닌 함수

| 함수 | 종류 | 목표 |
|---|---|---|
| `_opening_cancel_journal` | 기초 lifecycle | caller/company guard와 명시적 audit |
| `fn_cascade_journal_soft_delete` | AFTER UPDATE trigger | 유지하되 상위 cancel/delete와 책임 중복 문서화 |
| `fn_recover_journal_fixed_asset` | 역사 subledger 복구 | 권한 보강, contra-asset 정책 승인 |
| `record_inventory_impairment` | 재고 workflow + system posting + line link UPDATE | source/idempotency와 line dimension command화 |
| `get_deletion_guide` | SQL 문자열 안내 | 실행 writer가 아님; false positive에서 제외 |

`get_deletion_guide`는 DELETE 문장을 text로 반환할 뿐 dynamic `EXECUTE`하지
않는다. 탐지기는 실행 DML과 문서 문자열을 구분해야 한다. 현재 contract
gate가 direct INSERT를 별도 hard gate로 둔 이유도 이 false-positive와
lifecycle mutation을 posting creation에서 분리하기 위해서다.

## 3. 문제 → 왜 문제인지 → 해결방안 → 검증방안 → TODO

### 문제 1 — 공개 boundary는 하나지만 내부 core도 하나의 거대 책임이다

#### 왜 문제인지

현재 wrapper는 회사 접근만 확인하고 약 465줄의 core에 기간, 검증, 저장,
보조원장, mirror를 모두 위임한다. 공개 함수 수를 하나로 만드는 것만으로는
SRP가 성립하지 않는다. core 수정 한 번이 모든 업무 흐름에 동시에 영향을
준다.

#### 해결방안

- v1 RPC signature는 compatibility adapter로 byte-compatible하게 보존한다.
- 내부 입력을 typed `PostingCommand`로 정규화한다.
- 권한, actor, accounting date, period, detail, line shape, dimension,
  balance, idempotency, persistence를 private component로 분리한다.
- `JournalAggregate` 저장은 한 transaction에서 header+lines를 원자적으로
  수행한다.
- `journal_detail_type`은 insert 시 한 번 결정되는 posting snapshot SSOT다.

#### 검증방안

- 기존 15개 caller의 golden payload가 같은 회계 지문과 같은 오류 의미를
  만든다.
- header 성공 후 line 실패를 강제하면 전체 rollback된다.
- component failure가 보조원장만 남기지 않는다.
- 기존 앱의 positional RPC 호출이 그대로 동작한다.

#### TODO

- [ ] 15개 caller별 golden input/result/error 수집
- [ ] v1 adapter와 PostingCommand v2 계약 고정
- [ ] private SRP component를 additive로 설치
- [ ] shadow 비교 후 adapter 내부만 전환

### 문제 2 — core bypass가 권한과 정책을 우회한다

#### 왜 문제인지

`_opening_write_journal`, `insert_salary_with_journals`,
`pay_employee_salary_all`, `insert_journal_system`은 public wrapper를 거치지
않는다. `_journal_write_core` 자체는 기본 ACL상 광범위한 EXECUTE가 있고,
현재 일반 role은 private schema USAGE가 없어 우연히 제한될 뿐
`service_role`은 직접 실행할 수 있다.

권한을 먼저 줄이면 정상 system 업무가 깨지고, 그대로 두면 single-writer
SSOT가 성립하지 않는다.

#### 해결방안

- 먼저 모든 business bypass를 command adapter로 이관한다.
- user mode actor는 `auth.uid()`로 서버가 결정한다.
- system mode는 client가 주장하는 user가 아니라 allowlist된 실행 주체,
  workflow kind, source identity로 승인한다.
- 이관과 telemetry 확인 후 core EXECUTE를 owner/approved adapter로 제한한다.

#### 검증방안

- 기초·급여·system cron이 adapter를 통해 동일 지문을 만든다.
- user가 `p_created_by`로 다른 사용자를 기록할 수 없다.
- anon/authenticated/service role의 직접 core 호출이 목표 정책대로 실패한다.
- 승인된 system workflow만 성공하며 source와 actor가 감사된다.

#### TODO

- [ ] 기초와 급여의 group/source/actor 계약 확정
- [ ] `insert_journal_system` caller allowlist와 cron chain 고정
- [ ] core 직접 호출 telemetry가 wrapper/adapter 외 0인지 확인
- [ ] 마지막에 private core EXECUTE revoke

### 문제 3 — 취소가 원전표 복사와 side effect를 직접 수행한다

#### 왜 문제인지

취소 함수는 reversal header/lines를 직접 INSERT하고 원전표 링크, 자산,
선급, 채권, 급여를 함께 수정한다. 기간은 `CURRENT_DATE`로 찾지만 회사
필터가 없다. `p_user_id`는 받지만 실제 actor는 `auth.uid()`이며, reversal의
source identity를 보존하지 않는다.

#### 해결방안

- public cancellation RPC 계약은 앱 호환을 위해 유지한다.
- 내부에서 `CancellationCommand`가 권한·block reason·원전표 lock을 책임진다.
- reversal aggregate 생성은 공통 PostingCommand/persistence에 위임한다.
- 두 self-FK, source/cancellation identity, idempotency key를 원자적으로
  기록한다.
- reversal date와 원전표 date는 독립 accounting date로 resolve한다.
- 자산·선급·채권·급여 side effect는 reversal 성공 뒤 같은 transaction에서
  명시적 adapter로 처리한다.

#### 검증방안

- 현재 98쌍의 관계·계정/store·금액·통화 역대칭 기준선을 보존한다.
- 동시 취소 두 건 중 하나만 성공한다.
- timeout 재시도는 같은 reversal을 반환한다.
- closed period, partial repayment, downstream depreciation blocker가
  예상 오류 코드로 실패한다.

#### TODO

- [ ] unused `p_user_id` 호환 제거/폐기 계획
- [ ] cancellation source/idempotency 계약
- [ ] company-scoped reversal period resolver
- [ ] 98쌍 golden 회귀 및 동시성 시험

### 문제 4 — mirror가 별도 무권한·무멱등 writer다

#### 왜 문제인지

mirror는 상대회사 header, debt, 두 line을 직접 만들고 `p_created_by`를
신뢰한다. service-oriented 함수지만 자체 auth/company access가 없고,
source/idempotency도 없다. 기간도 회사 없이 선택하며 header date에
`p_entry_date_utc` 대신 `NOW()`를 사용하는 부분이 있다.

#### 해결방안

- mirror를 일반 line side effect가 아니라 `IntercompanyPosting` Aggregate로
  모델링한다.
- 원전표 source와 mirror source를 1:1 durable key로 묶는다.
- 상대회사 권한은 사용자 권한이 아니라 승인된 intercompany mapping과
  system capability로 검증한다.
- 각 회사가 자기 accounting date와 calendar로 독립 period resolve한다.
- 두 aggregate와 debt link가 같은 transaction에서 성공하거나 실패한다.

#### 검증방안

- 같은 source 동시 재시도에서 mirror가 하나만 존재한다.
- 양쪽 회사·store·cash location·currency·account mapping이 유효하다.
- intercompany clearing과 debt 잔액이 양쪽에서 대칭이다.
- `NOW()`와 요청 accounting date가 다른 경계 사례를 시험한다.

#### TODO

- [ ] 현재 mirror 식별 column/source 조사
- [ ] 승인된 intercompany mapping SSOT 확정
- [ ] mirror pair unique/idempotency 설계
- [ ] canonical persistence 전환 후 direct INSERT 제거

### 문제 5 — legacy·마감·감가상각 writer가 별도 규칙을 가진다

#### 왜 문제인지

- `create_corresponding_journal`은 line 없이 legacy 단일 row를 만든다.
- `process_all_depreciation`은 description/month로 중복을 판단하고 period가
  없다.
- `run_owner_withdrawal_closing`은 marker description으로 중복을 판단하고
  actor/period/source가 없다.
- `cash_location_delete_v2`의 writeoff는 hardcoded account와 period/source
  없는 직접 INSERT다.

이들은 현재 core에 무작정 넣으면 store NULL, system actor, close state,
보조원장 dimension 같은 업무 차이를 잃는다.

#### 해결방안

- legacy corresponding writer는 사용 telemetry가 확인될 때까지 quarantine한다.
- 감가상각은 `(company, asset/schedule, accounting period)` source key를 쓴다.
- 마감은 `(company, period, close_run, event)` source key와 PeriodControl을
  쓴다.
- cash deletion transaction은 유지하되 writeoff journal 생성만 command에
  위임한다.
- company-scope posting은 명시적 scope policy로 허용하고 일반 store 검증을
  전역 완화하지 않는다.

#### 검증방안

- legacy function caller가 0임을 DB/app/API telemetry에서 확인한다.
- cron 겹침과 재실행에서 중복 감가상각·마감이 없다.
- closing store NULL은 허용된 event에서만 가능하다.
- cash balance=0/양수/음수와 동시 거래 race를 시험한다.

#### TODO

- [ ] `create_corresponding_journal` 외부 caller와 legacy row 수 조사
- [ ] 감가상각·마감 source key 및 catch-up 정책
- [ ] cash writeoff event/detail/account policy
- [ ] direct INSERT 제거 전 각 workflow rollback rehearsal

### 문제 6 — lifecycle mutation과 posting creation 탐지가 섞인다

#### 왜 문제인지

라인 soft delete trigger, fixed-asset 복구, opening cancel은 전표를 새로
만들지 않지만 journal table을 UPDATE한다. 단순 문자열 detector는 이들을
writer로 오인하거나 `get_deletion_guide`의 SQL 문자열까지 실행 DML로
오인할 수 있다.

#### 해결방안

Integrity Registry를 다음으로 구분한다.

- `POSTING_CREATOR`: header/lines 생성
- `POSTING_ORCHESTRATOR`: canonical command 호출
- `LIFECYCLE_MUTATOR`: cancel/delete/recover
- `TRIGGER_INVARIANT`: 상태 전이 side effect
- `DIAGNOSTIC_TEXT`: SQL 문자열만 반환

각 allowlist는 함수 identity arguments와 definition hash까지 고정한다.

#### 검증방안

- 문자열/주석을 제거한 detector와 수동 함수 graph가 일치한다.
- 승인되지 않은 새 INSERT writer는 production-zero 경보가 난다.
- 허용 lifecycle trigger의 definition drift도 별도 경보한다.

#### TODO

- [ ] Release 0 detector에 writer kind와 false-positive 예외 추가
- [ ] allowlist에 identity arguments + definition hash 저장
- [ ] 직접 DML, core call, canonical call을 별도 지표로 운영

### 문제 7 — 권한 축소 순서를 틀리면 앱이나 cron이 멈춘다

#### 왜 문제인지

현재 일부 SECURITY DEFINER 함수와 canonical writer에 넓은 EXECUTE가 있다.
반대로 cron/system caller는 service role과 private core에 의존한다. caller
이관 전 revoke는 장애를 만들고, revoke를 미루기만 하면 우회 경로가 남는다.

#### 해결방안

권한은 코드 이관의 마지막 gate로 적용한다.

1. caller inventory와 telemetry 고정
2. additive adapter 설치
3. workflow별 shadow/golden/canary
4. direct call 0 확인
5. PUBLIC/anon 및 불필요 authenticated EXECUTE revoke
6. private schema/function을 최소 role에만 허용
7. 우회 시도 negative test

#### 검증방안

- 정상 user/system/cron 경로는 성공한다.
- anon, 다른 회사 user, forged actor, direct core 호출은 실패한다.
- revoke 전후 accounting fingerprint가 같다.
- 함수 hash·ACL drift를 매일 탐지한다.

#### TODO

- [ ] 각 함수의 실제 API/cron caller owner 지정
- [ ] `PUBLIC`/anon EXECUTE exposure 재검토
- [ ] 권한 matrix와 negative test 자동화
- [ ] 정상 caller 0 장애를 확인한 뒤 revoke

## 4. 안전한 이관 순서

| Release | 작업 | 통과 조건 |
|---|---|---|
| W0 Freeze | 35개 후보 함수, ACL, hash, calls, cron graph 고정 | 모든 함수가 kind로 분류됨 |
| W1 Core expand | PostingCommand·SRP helper additive 설치 | 기존 15 caller golden 일치 |
| W2 User adapter | v1 public wrapper 내부 전환 | 앱 오류·지문 변화 0 |
| W3 Business bypass | opening·salary 이관 | core business bypass 0 |
| W4 System adapter | amortization·depreciation caller 이관 | cron retry/catch-up 통과 |
| W5 Specialized | cancellation → cash delete → impairment → mirror | workflow별 atomicity·idempotency 통과 |
| W6 Closing/legacy | closing 이관, corresponding quarantine | period control·caller telemetry 통과 |
| W7 Lifecycle | cancel/delete/recover trigger 책임 정리 | 상태 전이 회귀 통과 |
| W8 Security | core/table/함수 권한 최소화 | 정상 경로 성공, 우회 실패 |
| W9 Cleanup | direct INSERT와 legacy adapter 제거 | 참조·호출 0, rollback 준비 |

## 5. 즉시 중단 조건

- company-scoped period coverage가 100%가 아닌 상태에서 fail-closed 전환
- 기존 15 canonical caller의 회계 지문 변화
- header/line/subledger 부분 commit
- cron 중복 또는 누락 posting
- actor/source trace 손실
- cancellation/mirror pair 비대칭
- 예상하지 않은 external caller 발견
- 권한 revoke 후 정상 app/system 경로 실패

## 6. DRY·SRP·SSOT 관점의 이득

- **DRY:** 기간·분류·균형·멱등 검증을 한 번만 구현해 모든 workflow가 쓴다.
- **SRP:** 급여·취소·마감은 업무 orchestration만, posting service는
  JournalAggregate 생성만 책임진다.
- **SSOT:** event catalog는 의미, `journal_detail_type`은 전기 snapshot,
  fiscal calendar는 기간, PostingCommand source key는 멱등성의 주인이다.
- **객체화:** `JournalAggregate`, `CancellationPair`,
  `IntercompanyPosting`, `PayrollPostingGroup`, `CloseRun`의 invariant와
  lifecycle을 독립 확장할 수 있다.
- **안전한 확장:** 새 업무는 테이블 INSERT를 복사하지 않고 새 command
  adapter만 추가한다.
- **운영 안정성:** 앱 RPC signature는 유지하면서 내부를 단계적으로 교체하고
  release별 rollback이 가능하다.

## 7. 운영 변경 승인 경계

이 문서는 읽기 전용 조사 결과와 이관 설계다. 다음은 별도 승인 전 실행하지
않는다.

- 함수 교체 또는 새 helper 설치
- cron command 변경
- 권한 revoke/grant
- 직접 writer 제거
- legacy function 비활성화/삭제
- 운영 journal 또는 보조원장 UPDATE
