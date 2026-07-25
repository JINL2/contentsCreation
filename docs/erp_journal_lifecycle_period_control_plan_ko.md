# ERP 회계기간·기초·마감·역분개 Lifecycle 통제 플랜

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-23  
> 상태: 운영 DB 읽기 전용 감사 완료, 변경 미적용

## 1. 결론

현재 DB에는 회계기간의 `OPEN / CLOSING / CLOSED` 상태 SSOT가 없다.
`private.company_last_close_date()`가 삭제되지 않은
`journal_type='closing'` 전표의 가장 늦은 날짜를 회사 마감일로 간주한다.

이 구조에서는 한 전표의 분류값이 다음 세 책임을 동시에 가진다.

- 어떤 업무 사건인지 표현
- 연말 closing entry인지 표현
- 과거 기간에 전기할 수 있는지 통제

따라서 `journal_type`을 먼저 제거하면 마감 guard가 즉시 무력화되고, 최신
closing 전표를 삭제하거나 날짜를 바꾸면 별도 승인 없이 회계기간이 암묵적으로
재오픈된다.

목표는 다음처럼 책임을 분리하는 것이다.

```mermaid
flowchart TD
    A["FiscalCalendar<br/>기간 날짜 정의"] --> B["PeriodControl<br/>현재 OPEN/CLOSING/CLOSED"]
    B --> C["PeriodStateEvent<br/>불변 상태변경 감사"]
    B --> D["CloseRun<br/>마감 workflow와 멱등성"]
    E["PostingCommand"] --> F["PeriodPolicy"]
    F --> B
    E --> G["JournalAggregate"]
    G --> H["journal_detail_type<br/>업무 snapshot"]
    G --> I["erp_event_kind<br/>event catalog SSOT"]
    J["OpeningLedger"] --> E
    K["CancellationCommand"] --> E
    D --> E
```

## 2. 현재 운영 기준선

### 2.1 기간 상태

- `fiscal_years`와 `fiscal_periods`에는 상태·잠금·마감·재오픈 column이 없다.
- `fiscal_periods`와 `fiscal_years`에는 lifecycle trigger도 없다.
- 재오픈 상태나 승인 이력 테이블이 없다.
- `store_opening_staging.committed_start_date`는 onboarding 상태이며
  fiscal-period 상태가 아니다.

### 2.2 현재 closed-period guard

| 항목 | 현재 동작 |
|---|---|
| 상태 소스 | active `journal_type='closing'`의 최대 `entry_date_utc` |
| trigger | `zzz_guard_closed_period BEFORE INSERT ON journal_entries` |
| 차단 | 일반 전표의 `entry_date <= last_close_date` INSERT |
| 예외 | `journal_type IN ('opening','closing')` |
| UPDATE | 차단하지 않음 |
| hard/soft DELETE | 차단하지 않음 |
| `journal_lines` 수정 | 차단하지 않음 |
| cancellation | 원전표 기간 상태를 확인하지 않음 |
| concurrency lock | 없음 |
| 현재 timezone | DB `TimeZone=UTC`; `timestamptz::date`에 암묵 의존 |

### 2.3 lifecycle 전표

| 구분 | 실제 회사 | 테스트 회사 |
|---|---:|---:|
| 활성·확정 adjustment | 46 | 4 |
| 활성·확정 closing | 3 | 2 |
| 삭제된 adjustment | 10 | 0 |
| 삭제된 opening | 38 | 0 |
| 삭제된 closing | 0 | 2 |

- draft lifecycle 전표는 0건이다.
- 활성 opening 전표는 0건이다.
- lifecycle 전표 105건의 `erp_event_kind`는 전부 NULL이다.
- 활성 closing 5건은 모두 `journal_detail_type='closingEntry'`이지만
  `period_id`가 전부 NULL이다.
- closing이 있는 실제 회사 3개와 테스트 회사 2개는 각각 active closing
  날짜가 하나뿐이다. 최신 closing을 삭제하면 fallback 날짜가 없어 현재
  로직상 회사가 완전히 재오픈된다.
- 삭제된 실제 opening 1건은 detail이 `ownerInvestment`로 opening family와
  일치하지 않는다.
- 삭제된 테스트 closing 2건은 `journal_detail_type`이 NULL이다.

현재 close date 이하에 있는 활성·확정 mutation surface는 27,600건이다.

| 구분 | `journal_type` | 행 수 |
|---|---|---:|
| 실제 | NULL | 26,737 |
| 실제 | general | 62 |
| 실제 | adjustment | 46 |
| 실제 | closing | 3 |
| 테스트 | NULL | 750 |
| 테스트 | closing | 2 |

대부분의 닫힌 범위 전표가 `journal_type=NULL`이므로 개별 전표의
`journal_type`으로 closed-period mutation 허용 여부를 판단해서도 안 된다.
기간 상태가 별도 SSOT여야 한다.

### 2.4 opening workflow

- `store_opening_staging`: 실제 회사 10건
- committed: 9건
- uncommitted: 1건
- 테스트 회사 staging: 0건
- opening 관련 네 integrity view의 현재 위반은 모두 0건이다.

### 2.5 실제 실행 증거

서버 통계 기준으로 현재 lifecycle 경로는 실제 사용 중이다.

| 함수 | calls |
|---|---:|
| `guard_closed_period` | 269 |
| `guard_opening_journal` | 1,537 |
| `store_commit_opening_ledger` | 18 |
| `_opening_write_journal` | 32 |
| `_opening_cancel_journal` | 4 |
| `cancel_journal_with_everything_utc` | 26 |

`company_last_close_date`의 별도 calls가 0인 것은 SQL function inline/통계
수집 특성일 수 있으므로 미사용 증거가 아니다. trigger와 guard의 실행
통계가 실제 의존성을 증명한다.

## 3. 문제 → 왜 문제인지 → 해결방안 → 검증방안 → TODO

### 문제 1 — closing journal이 PeriodControl을 대신한다

#### 왜 문제인지

closing entry는 결산 workflow가 만든 회계 사건이다. 회계기간의 쓰기 가능
상태와는 다른 개념이다. 현재는 closing entry의 최대 날짜가 lock이므로:

- closing 전표 삭제·soft delete로 암묵 재오픈된다.
- closing 날짜 UPDATE로 잠금 경계가 이동한다.
- draft closing도 last-close 계산에 포함될 수 있다.
- 여러 closing workflow 중 가장 늦은 전표 하나가 회사 전체를 잠근다.
- closing 전표가 올바른 fiscal period를 참조하지 않아도 lock이 생긴다.
- 누가 언제 어떤 이유로 재오픈했는지 감사할 수 없다.

#### 해결방안

`FiscalCalendar`, `PeriodControl`, `CloseRun`을 분리한다.

```text
FiscalCalendar
  fiscal_years / fiscal_periods
  책임: 회사별 기간 날짜와 순서

PeriodControl
  period_id PK/FK
  state: OPEN | CLOSING | CLOSED
  version
  state_changed_at
  state_changed_by
  active_close_run_id

PeriodStateEvent
  event: OPENED | CLOSE_STARTED | CLOSED | REOPENED | CLOSE_ABORTED
  from_state / to_state
  reason
  approved_by
  occurred_at

CloseRun
  company_id / period_id / close_kind / source_key
  status
  snapshot_hash
  posting_group_id
  reconciliation_hash
  started_by / approved_by
```

`REOPENED`는 현재 쓰기 상태가 아니라 상태 변경 사건으로 기록한다. 재오픈
후 현재 상태는 `OPEN`이며, 불변 event history가 재오픈 사실을 보존한다.

#### 검증방안

- 같은 period에 현재 상태 row가 정확히 하나다.
- 모든 상태 변경이 event history와 1:1로 대응한다.
- closing journal 삭제·변경이 PeriodControl 상태를 바꾸지 않는다.
- reopen은 권한·승인자·사유 없이 실패한다.
- PeriodControl과 FiscalPeriod의 회사가 항상 일치한다.

#### TODO

- [ ] PeriodControl current-state schema 승인
- [ ] immutable PeriodStateEvent schema 승인
- [ ] CloseRun identity·승인 workflow 확정
- [ ] 기존 closing rows에서 상태를 자동 추론하지 말고 회계 승인으로 seed

### 문제 2 — 현재 guard가 INSERT만 차단한다

#### 왜 문제인지

마감 후 다음 작업이 가능하다.

- 기존 전표의 날짜를 닫힌 기간으로 UPDATE
- header 금액·분류·period 수정
- line의 계정·차변·대변·차원 수정
- soft delete 또는 service-role hard delete
- closing entry 삭제를 통한 암묵 재오픈

현재 audit trigger는 변경을 기록할 뿐 잘못된 committed state를 예방하지
않는다. 탐지 통제는 예방 통제를 대체하지 못한다.

#### 해결방안

모든 mutation을 operation으로 분류하고 PeriodPolicy 하나를 사용한다.

| operation | OPEN | CLOSING | CLOSED |
|---|---|---|---|
| normal POST | 허용 | 차단 | 차단 |
| approved close-run POST | 차단 | 해당 close run만 허용 | 차단 |
| financial UPDATE | 원칙적으로 차단, reversal/adjustment 사용 | 차단 | 차단 |
| nonfinancial metadata UPDATE | 정책별 감사 허용 | 정책별 | 정책별 |
| draft DELETE | 허용 | 차단 | 차단 |
| finalized DELETE | 금지, reversal 사용 | 금지 | 금지 |
| reversal POST | reversal period가 OPEN일 때 허용 | 정책별 | 차단 |
| reopen | 해당 없음 | 해당 없음 | 승인 command만 허용 |

writer와 close transition의 race를 막는다.

- posting은 PeriodControl row를 `FOR SHARE`로 잠그고 상태를 검증한다.
- close/reopen transition은 같은 row를 `FOR UPDATE`로 잠근다.
- close가 `CLOSING`으로 바뀐 뒤 신규 일반 posting은 실패한다.
- close-run posting은 `active_close_run_id` capability가 일치할 때만 허용한다.
- table trigger는 canonical writer 우회도 같은 policy로 차단한다.

#### 검증방안

- INSERT/UPDATE/DELETE/line-only mutation별 negative test가 모두 통과한다.
- posting과 close를 동시에 실행해 둘 중 정책상 하나만 성공한다.
- service role도 승인 function 밖에서는 closed-period mutation에 실패한다.
- audit row 수와 실패 transaction rollback이 일치한다.

#### TODO

- [ ] mutation operation matrix 회계·보안 승인
- [ ] race-free lock protocol 설계 검증
- [ ] header/line preventive trigger shadow 구현
- [ ] finalized journal 불변 column 목록 확정

### 문제 3 — closing 전표와 fiscal period가 연결되지 않는다

#### 왜 문제인지

활성 closing 5건은 모두 `period_id=NULL`이다. 따라서:

- closing이 어떤 fiscal period를 닫는지 FK로 알 수 없다.
- 회사 소유권과 기간 범위를 검증할 수 없다.
- closing date와 close 대상 period가 다를 수 있다.
- 기간별 closing 재실행·중복 제약을 만들 수 없다.

#### 해결방안

- close command는 `company_id + period_id + close_kind`를 명시한다.
- closing posting은 해당 `period_id`와 `close_run_id`를 저장한다.
- `journal_detail_type='closingEntry'`는 전표의 회계 의미만 표현한다.
- `erp_event_kind`는 event catalog의 승인된 closing event를 참조한다.
- `PeriodControl.state=CLOSED`만 기간 lock의 SSOT다.
- closing posting 성공만으로 닫지 않고 reconciliation과 승인 후 상태를
  `CLOSED`로 전환한다.

#### 검증방안

- closing journal의 period company/date가 journal과 일치한다.
- 같은 close-run/source의 동시 재시도는 같은 결과를 반환한다.
- close posting 금액과 reconciliation snapshot이 일치한다.
- closing 전표가 없어지거나 reversal되어도 상태 변경은 별도 승인 command다.

#### TODO

- [ ] 현재 5개 active closing의 대상 period를 회계 담당자가 확인
- [ ] calendar coverage 후 closing period 후보 산출
- [ ] closing source key와 `close_run_id` linkage 설계
- [ ] 5개 closing은 과거 period 일반 backfill과 별도 cohort로 처리

### 문제 4 — year-end cron이 closing entry와 기간 마감을 혼동한다

#### 왜 문제인지

`run_year_end_closing_cron`은 1월 1일에 전년 12월 31일을 계산해 owner
withdrawal closing을 직접 실행한다. `run_owner_withdrawal_closing`은:

- description marker로 중복을 판단한다.
- unique constraint나 lock이 없어 동시 실행 race가 있다.
- actor, source_ref, period_id가 없다.
- owner withdrawal 계정 closing일 뿐 전체 재무 결산 완료를 증명하지 않는다.

#### 해결방안

cron은 직접 posting하지 않고 idempotent `CloseRun`을 요청한다.

```text
PRECHECK
  calendar coverage
  open subledgers
  unbalanced/invalid journals
  inventory/payroll/depreciation completion

START
  PeriodControl OPEN -> CLOSING
  close_run source claim

POST
  approved closing commands

RECONCILE
  GL/subledger/report fingerprints

APPROVE
  CLOSING -> CLOSED

FAIL
  CLOSE_ABORTED event
  명시적 recovery/rollback
```

#### 검증방안

- cron 중복·timeout·수동 재실행에서 close-run이 하나다.
- owner withdrawal posting 실패 시 CLOSED로 전환되지 않는다.
- reconciliation 불일치 시 승인 단계가 실패한다.
- catch-up 실행이 잘못된 연도를 닫지 않는다.

#### TODO

- [ ] year-end close checklist와 owner 지정
- [ ] description idempotency를 durable source key로 교체
- [ ] cron overlap/timeout/catch-up 시험
- [ ] close-run 실패 복구 runbook 작성

### 문제 5 — opening writer가 사후에 분류를 바꾼다

#### 왜 문제인지

`_opening_write_journal`은 `_journal_write_core`로 일반 전표를 만든 뒤
`journal_type`, `journal_detail_type`, `flow`를 UPDATE한다. 완성된
PostingCommand가 아니라 미완성 aggregate가 trigger를 통과한 뒤 의미가
바뀐다.

`store_commit_opening_ledger`는 owner를 확인하고 staging hash를 재사용하지만
row/advisory lock이 없어 같은 store의 동시 commit이 경쟁할 수 있다.

#### 해결방안

- opening event/detail/flow/dimension을 PostingCommand에 처음부터 포함한다.
- store 단위 opening commit lock과 staging version optimistic lock을 쓴다.
- staging은 commit 전 자유롭게 수정하되 commit 후 immutable version으로
  보존한다.
- 영업 전표가 발생한 뒤 opening을 soft delete/recreate하지 않는다.
  correction은 reversal + 새 opening adjustment lineage로 남긴다.
- opening identity는 detail/event이고 period-state 예외가 아니다.

#### 검증방안

- 동시에 두 opening commit을 실행해 하나의 version만 확정된다.
- header INSERT 시점부터 detail/event/flow가 완전하다.
- commit 재시도는 같은 journal map을 반환한다.
- 최초 영업 전표 후 destructive opening replacement가 실패한다.
- 현재 opening integrity view 네 개가 계속 0이다.

#### TODO

- [ ] opening staging version/source key 설계
- [ ] store-scoped concurrency lock
- [ ] post-commit correction 정책 회계 승인
- [ ] 삭제된 opening 38건과 detail mismatch 1건의 lineage 검토
- [ ] uncommitted staging 1건의 업무 상태 확인

### 문제 6 — cancellation과 reversal의 기간 정책이 없다

#### 왜 문제인지

현재 cancellation은 원전표를 잠그고 reversal을 `now()`에 만들지만:

- 원전표가 닫힌 기간인지 통제하지 않는다.
- reversal period를 회사 범위 없이 조회한다.
- 원전표 기간과 reversal 기간이 다른 경우의 정책이 없다.
- original header link UPDATE는 closed-period UPDATE guard 대상이 아니다.

회계적으로 닫힌 기간의 오류는 원전표 삭제가 아니라 현재 열린 기간의
역분개/조정으로 수정하는 경우가 일반적이다.

#### 해결방안

- `CancellationCommand`가 원전표 상태와 reversal accounting date를 명시한다.
- 원전표 기간이 CLOSED여도 원전표 금융 필드는 변경하지 않는다.
- reversal은 승인된 OPEN period에 게시한다.
- 같은 닫힌 기간에 reversal해야 한다면 먼저 승인된 reopen을 수행한다.
- original의 cancellation link는 허용된 lifecycle metadata mutation으로
  좁게 정의한다.
- reversal과 original은 source/idempotency로 1:1 연결한다.

#### 검증방안

- closed original → current open reversal 시나리오가 정책대로 동작한다.
- closed period 안으로 backdated reversal은 reopen 없이는 실패한다.
- 동시 취소는 하나만 성공한다.
- 현재 98쌍의 금액·통화·관계 대칭을 보존한다.

#### TODO

- [ ] reversal date/period 승인 matrix
- [ ] lifecycle metadata allowlist
- [ ] cancellation idempotency/source identity
- [ ] closed/open/reopened 조합 회귀 테스트

### 문제 7 — `journal_type` 제거 의존성이 lifecycle 전체에 남아 있다

#### 왜 문제인지

다음 함수·trigger·view가 `journal_type`의 opening/closing/adjustment 의미에
의존한다.

- `company_last_close_date`, `guard_closed_period`
- `guard_opening_journal`, `_opening_write_journal`
- `journal_cancel_block_reason`
- store-required validation 2종
- normal-journal line-count validation
- opening/closed-period integrity view 4종
- closing cron/direct writer

column을 먼저 삭제하면 함수 실행 오류, trigger 실패, 앱 transaction rollback,
cron 실패가 동시에 발생할 수 있다.

#### 해결방안

의미별 SSOT로 대체한다.

| 현재 `journal_type` 의미 | 목표 SSOT |
|---|---|
| opening identity | opening detail family + event catalog |
| closing identity | `closingEntry` snapshot + closing event |
| adjustment identity | detail/event policy |
| period lock | PeriodControl |
| store NULL 예외 | command scope + event policy |
| line-count 예외 | aggregate/event policy |

#### 검증방안

- 각 legacy 함수의 새 SSOT shadow 결과가 설명 가능하다.
- DB 함수·trigger·view·cron의 `journal_type` 참조가 0이다.
- 앱/Edge/BI caller의 column 참조가 0이다.
- annual closing과 opening wizard dry-run이 통과한다.

#### TODO

- [ ] lifecycle dependency별 replacement owner 지정
- [ ] 새 helper/view를 additive로 설치
- [ ] dual-read shadow와 차이 승인
- [ ] trigger/view/cron 전환
- [ ] 외부 reader 0 확인 후 마지막에 `journal_type` 삭제

## 4. 상태 전이 계약

| 현재 상태 | command | 다음 상태 | 필수 조건 |
|---|---|---|---|
| OPEN | start close | CLOSING | coverage, precheck, unique close-run |
| CLOSING | approve close | CLOSED | postings·reconciliation·approval 성공 |
| CLOSING | abort close | OPEN | 실패 사유와 rollback/recovery 완료 |
| CLOSED | reopen | OPEN | 권한, 2인 승인 또는 정책 승인, 사유 |
| CLOSED | normal post | 실패 | reopen 필요 |
| OPEN | close-run post | 실패 | active close-run이 아님 |

상태 UPDATE와 event INSERT는 같은 transaction에서 원자적으로 수행한다.
`version`을 증가시키고 예상 version이 다르면 stale command로 실패한다.

## 5. 안전한 release 순서

| Release | 작업 | 통과 조건 | 중단 조건 |
|---|---|---|---|
| L0 Freeze | 함수/trigger/view/cron hash와 기준선 | 재실행 결과 설명 가능 | 정의 drift |
| L1 Calendar | 회사별 period coverage·historical correction | period 후보 1개 | missing/ambiguous |
| L2 Classification | opening/closing/adjustment event/detail shadow | lifecycle 차이 승인 | 미분류 active row |
| L3 Control expand | PeriodControl/Event/CloseRun additive | 상태 seed 회계 승인 | 자동 추론 불확실 |
| L4 Policy shadow | 모든 mutation에 old/new 판정 비교 | 차이 전부 설명 | 정상 workflow 차단 |
| L5 Close workflow | idempotent close-run과 cron canary | reconciliation 통과 | 중복/부분 close |
| L6 Writer enforce | 신규 posting에 상태 강제 | 우회 posting 0 | 앱/cron 장애 |
| L7 Mutation enforce | UPDATE/DELETE/line/cancel guard | negative test 통과 | 허용 metadata 차단 |
| L8 Opening/Reversal | opening·cancel command 이관 | concurrency/golden 통과 | lineage 손실 |
| L9 Cutover | old last-close guard/view 교체 | new SSOT 단독 운영 | drift/보고 차이 |
| L10 Cleanup | legacy lifecycle 참조 제거 | DB·외부 참조 0 | caller 발견 |
| L11 Column drop | `journal_type` 마지막 삭제 | 전체 회귀·rollback 준비 | 참조 1건 이상 |

## 6. 왜 이 구조가 유리한가

- **DRY:** 모든 mutation이 같은 PeriodPolicy를 사용한다.
- **SRP:** calendar는 날짜, PeriodControl은 잠금, CloseRun은 workflow,
  journal detail/event는 회계 의미만 책임진다.
- **SSOT:** 현재 상태는 PeriodControl 한 행, 변경 이력은 immutable event,
  closing 의미는 event/detail에 존재한다.
- **객체화:** `FiscalPeriod`, `PeriodControl`, `CloseRun`, `OpeningLedger`,
  `CancellationPair`가 독립 invariant와 lifecycle을 가진다.
- **감사 가능성:** 삭제된 closing 전표로 재오픈되는 대신 승인된
  `REOPENED` event가 남는다.
- **확장성:** 월마감, 연마감, soft close, 세무 lock을 같은 policy framework에
  추가할 수 있다.

## 7. 운영 변경 승인 경계

다음은 회계·사용자 승인 전 운영 DB에 적용하지 않는다.

- PeriodControl/Event/CloseRun 테이블 생성
- 기존 closing에서 상태 seed
- trigger 또는 writer 교체
- opening/cancellation workflow 변경
- cron 변경
- 권한 변경
- lifecycle 전표 backfill
- `journal_type` 삭제
