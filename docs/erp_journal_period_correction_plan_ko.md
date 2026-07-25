# ERP 전표 회계기간 무결성 교정 플랜

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-23  
> 상태: 운영 DB 읽기 전용 조사 완료, 변경 미적용  
> 범위: `journal_entries.period_id`, 회사별 fiscal calendar, writer·취소·mirror·보고 의존성

## 1. 결론

현재 `period_id` 문제는 단순한 값 보정이 아니다. 신규 전표의 잘못된 기간
선택, 회사별 2026년 달력 부족, 과거 보고서의 기간 귀속, UPDATE trigger의
부작용, 취소 전표의 쌍 관계가 결합된 P0 무결성 문제다.

안전한 순서는 다음과 같다.

```mermaid
flowchart LR
    A["H0 계약·스냅샷 고정"] --> B["H1 회사별 달력 준비"]
    B --> C["H2 신규 writer 오류 차단"]
    C --> D["H3 불변 교정 후보 생성"]
    D --> E["H4 승인된 소배치 교정"]
    E --> F["H5 회계·보고 검증"]
    F --> G["H6 관찰 후 레거시 정리"]
```

신규 writer 수정과 과거 데이터 UPDATE를 같은 release에서 수행하지 않는다.
두 변경을 한 번에 배포하면 신규 오류 차단의 효과와 과거 보고 재분류의
영향을 분리해 검증하거나 독립 rollback할 수 없다.

## 2. 실측 기준선

운영 DB는 조사 중에도 쓰기가 계속될 수 있으므로 아래 수치는
`2026-07-23` 읽기 시점의 스냅샷이다. 실행 직전 동일 SQL로 다시 고정해야
한다.

### 2.1 전체 전표 42,355건

| 상태 | 건수 |
|---|---:|
| 회사+UTC 전기일에 해당하는 기간 없음 | 34,933 |
| 회사 범위 기간 후보가 정확히 1개 | 7,422 |
| 기간 후보 중복 | 0 |
| 현재 `period_id`가 이미 후보와 일치 | 102 |
| 후보로 변경 가능 | 7,320 |

변경 가능 7,320건의 현재 상태는 다음과 같다.

| 원인 | 건수 |
|---|---:|
| 다른 회사가 소유한 기간 참조 | 7,134 |
| 현재 `period_id`가 NULL | 186 |
| 사전 계산상 store UPDATE trigger blocker | 0 |
| `created_at_utc` NULL | 0 |
| `entry_date_utc` NULL | 0 |

### 2.2 활성·확정 전표 41,845건

| 상태 | 건수 |
|---|---:|
| 기간 후보 없음 | 34,728 |
| 기간 후보 정확히 1개 | 7,117 |
| 이미 올바름 | 41 |
| 후보로 변경 가능 | 7,076 |

2025년 실제 회사 활성 전표는 달력 coverage가 있지만, 2026년 실제 회사
활성 전표 대부분은 자기 회사 기간이 없다. 따라서 잘못된 selector만 즉시
fail-closed resolver로 바꾸면 일부 회사의 신규 전기가 중단된다.

### 2.3 취소 전표 98쌍

| 검증 | 결과 |
|---|---:|
| 양방향 관계가 정확한 쌍 | 98 |
| 비대칭 관계 | 0 |
| cross-company 관계 | 0 |
| 원전표와 취소일이 같은 쌍 | 66 |
| 원전표와 취소일이 다른 쌍 | 32 |
| 현재 기간이 다른 쌍 | 7 |
| 양쪽 모두 회사별 기간 후보가 있는 쌍 | 6 |
| 양쪽 모두 기간 후보가 없는 쌍 | 92 |
| 양쪽 활성 | 97 |
| 양쪽 삭제 | 1 |
| account+header store 기준 비교 차원 행 | 184 |
| 누락 차원 또는 차변/대변 역대칭 불일치 | 0 |
| pair 통화 불일치 | 0 |

취소일이 다른 것은 정상 정책일 수 있다. 따라서 원전표와 취소 전표를 같은
`period_id`로 강제하면 안 된다. 각 행을 자기 회사와 자기 전기일로 독립
resolve하고, 관계 대칭성과 역분개 금액·차원을 별도로 검증해야 한다.

## 3. 문제 → 왜 문제인지 → 해결방안 → 검증방안 → TODO

### 문제 1 — writer가 회계기간의 회사 범위를 잃는다

#### 왜 문제인지

`private._journal_write_core`와 counterparty mirror는 전기일만으로
`fiscal_periods`를 찾는다. 기간의 회사 소유권은
`fiscal_years.company_id`에 있는데 이를 조인하지 않아 다른 회사의
`period_id`가 선택될 수 있다.

이는 다음 세 무결성을 동시에 위반한다.

- 멀티테넌트: 전표 회사와 기간 회사가 다르다.
- 회계: 기간별 재무제표와 마감 통제의 기준키가 잘못된다.
- 결정성: 같은 날짜를 포함하는 여러 회사 기간 중 어떤 행이 선택될지
  안정적으로 보장되지 않는다.

#### 해결방안

- 기간 resolver의 SSOT를 하나만 둔다.
- 입력은 `company_id + accounting_date`, 출력은 정확히 하나의
  `period_id` 또는 명시적 오류다.
- `0건 = POSTING_PERIOD_NOT_FOUND`,
  `2건 이상 = POSTING_PERIOD_AMBIGUOUS`로 fail closed한다.
- `_journal_write_core`, 취소, mirror가 같은 resolver를 사용한다.
- writer는 달력을 만들지 않고 존재·소유권·상태만 검증한다.

#### 검증방안

- 신규 전표에서 `fiscal_years.company_id = journal_entries.company_id`가
  항상 참이다.
- 전기일이 저장된 기간의 `[start_date, end_date]`에 포함된다.
- 기간 없음·중복·마감이면 전표와 모든 보조 객체가 함께 rollback된다.
- 회사 A와 B가 같은 날짜 구조를 가져도 서로의 기간을 선택하지 않는다.

#### TODO

- [ ] Release 2A resolver의 함수 정의와 hash를 승인 기준선으로 고정
- [ ] core·취소·mirror의 중복 selector를 resolver 호출로 이관
- [ ] shadow 비교 후 신규 writer에만 fail-closed 적용
- [ ] 신규 cross-company/NULL period가 0인지 일별 감시

### 문제 2 — 회사별 달력이 부족하다

#### 왜 문제인지

현재 회사 생성 trigger는 생성 연도의 12개월만 만들며 다음 연도 rollover가
없다. writer가 기간을 자동 생성하게 하면 전기와 달력 정책 책임이 결합되고,
비달력 회계연도나 13기간 정책을 임의로 훼손할 수 있다.

#### 해결방안

- `FiscalCalendar`를 독립 Aggregate/모듈로 취급한다.
- V1 정책을 승인된 `CALENDAR_MONTHLY_12` 등 명시적 template으로 저장한다.
- onboarding은 현재·익년을 idempotent하게 준비한다.
- annual rollover는 연말 전에 익년을 선생성한다.
- 기간 중복·gap·회계연도 범위 밖을 예방 제약과 검증으로 차단한다.
- 날짜 SSOT는 회계 의미에 맞는 `DATE`로 둔다. 현재 UTC timestamp cast는
  진단용 가정일 뿐 최종 회계일 계약이 아니다.

#### 검증방안

- 허용 전기 window에 대해 회사별 후보가 정확히 1개다.
- 동일 회사·회계연도 중복과 기간 겹침이 0건이다.
- 연말·윤일·회사 timezone·DST 경계 테스트가 통과한다.
- onboarding과 rollover의 재시도가 동일한 결과를 낸다.

#### TODO

- [ ] 회사별 fiscal-year template와 전기일 정책 회계 승인
- [ ] 현재 2026 coverage가 없는 실제 회사 5개의 달력 준비 승인
- [ ] 현재·익년 provision 함수와 annual rollover 설계 승인
- [ ] coverage 100% 전에는 신규 writer fail-closed 전환 금지

### 문제 3 — 과거 보정이 보고서를 재분류한다

#### 왜 문제인지

`period_id`만 바꿔도 차변·대변 금액은 그대로지만 기간별 재무제표, 마감
보고서, 세무 export, BI 비교값은 달라진다. 이는 기술적 backfill이 아니라
회계 분류 변경이다.

현재 DB view 중 확인된 직접 소비자는
`public.v_journal_entries_with_attachments` 하나지만, REST/API/BI 같은 외부
consumer는 DB catalog만으로 완전히 찾을 수 없다.

#### 해결방안

- 현재값과 목표값을 가진 불변 `PeriodCorrectionBatch`를 먼저 만든다.
- 실제 UPDATE 전에 대상, 이유, 회계일 정책, resolver/version hash, 생성자,
  승인자, 전후 지문을 고정한다.
- 변경은 ad-hoc SQL이 아니라 전용 correction service/function만 수행한다.
- 활성 확정, draft, deleted, auto, cancellation을 서로 다른 cohort로 나눈다.
- 2025 실제 회사 활성·확정 cohort처럼 달력이 완비된 저위험 범위부터
  canary한다.

#### 검증방안

- 회사/계정/store/통화 기준 차변·대변 지문은 전후 동일하다.
- 회사/기간/계정/store/통화 지문은 승인된 재분류표와 정확히 일치한다.
- 총계, 보조원장 잔액, source identity, 라인 수는 변하지 않는다.
- 기존 period 보고서와 새 period 보고서의 차이를 회계 담당자가 승인한다.
- 외부 API·BI caller의 period 소비 여부를 telemetry로 확인한다.

#### TODO

- [ ] DB view·함수·trigger·cron 정의와 hash snapshot 저장
- [ ] Supabase API/Edge/BI 로그에서 `period_id` reader 조사
- [ ] 회계 담당자의 기간별 보고 재분류 승인 양식 확정
- [ ] cohort별 후보와 전후 보고 diff artifact 생성

### 문제 4 — 일반 UPDATE trigger가 보정에도 실행된다

#### 왜 문제인지

`period_id`만 UPDATE해도 `journal_entries`의 다음 trigger가 실행된다.

| trigger | 영향 |
|---|---|
| `trg_audit_journal_entry_changes` | 행마다 `journal_change_log` 추가 |
| `trg_validate_je_store_id_required` | 기존 store 정책을 다시 검증해 UPDATE 차단 가능 |
| `trigger_sync_journal_entries_utc` | timestamp가 NULL이면 보정과 무관한 값을 채울 수 있음 |

현재 7,320개 후보에서는 사전 계산상 store blocker와 timestamp NULL이 모두
0이지만, 실행 직전 다시 확인해야 한다. 모든 trigger를 끄거나
`session_replication_role`을 바꾸는 방식은 감사·FK·업무 검증을 함께 우회하므로
사용하지 않는다.

현재 `journal_change_log`는 162,303행, 총 relation size 294,551,552 bytes
(약 281 MiB)다. 후보 7,320건을 전부 보정하면 최소 7,320개 audit 행이
추가되므로 현재 행 수 대비 약 4.5% 증가한다. 실제 용량·WAL·replication
영향은 canary에서 측정해야 한다.

#### 해결방안

- trigger는 유지한다.
- correction function은 한 번에 작은 batch만 처리한다.
- 기존 `period_id`, 회사, 회계일, row fingerprint가 후보 생성 시점과 같은
  경우에만 UPDATE하는 낙관적 잠금을 사용한다.
- 기존 audit log와 별도로 `correction_batch_id`, 명시적 `corrected_by`,
  `reason`을 correction item에 남긴다.
- timestamp NULL이 발견되면 별도 승인 migration으로 먼저 처리하고,
  period 보정이 암묵적으로 timestamp를 수정하게 두지 않는다.
- store blocker는 원인별로 분리하며 trigger를 전역 완화하지 않는다.

#### 검증방안

- UPDATE row count = correction item 성공 count = 예상 audit 증가량이다.
- 후보 생성 이후 바뀐 행은 `STALE_CORRECTION_ITEM`으로 실패한다.
- `period_id` 외 business column이 전후 동일하다.
- batch 일부 실패 시 해당 transaction의 변경이 모두 rollback된다.

#### TODO

- [ ] `journal_change_log` 용량·보존 정책과 7천여 건 증가 영향 확인
- [ ] correction batch/item audit schema 설계 승인
- [ ] 100~500건 단위 batch와 lock/timeout 기준 부하 테스트
- [ ] store·timestamp 사전점검을 배포 gate로 자동화

### 문제 5 — 취소·mirror는 단일 행으로 보정할 수 없다

#### 왜 문제인지

취소 전표는 원전표와 관계·금액·차원의 역대칭을 유지해야 한다. 32쌍은
전기일이 다르므로 기간이 달라질 수 있다. mirror는 상대 회사에 속하므로
원전표의 기간을 복사해서도 안 된다.

#### 해결방안

- 취소는 `CancellationPair` 검증 단위로 분류하되 두 endpoint의 기간은 각각
  resolve한다.
- 양방향 관계, 같은 회사, 1:1 unique, 역분개 금액·차원을 확인한 뒤 같은
  correction batch에서 처리한다.
- mirror는 `IntercompanyPosting` Aggregate로 분리하고 상대 회사의 calendar,
  계정 mapping, 통화, 멱등성을 독립 검증한다.
- 한쪽만 후보가 있으면 전체 쌍을 보류한다.

#### 검증방안

- 취소 관계 비대칭·dangling·cross-company가 0이다.
- 원전표 라인과 취소 라인이 승인된 정밀도에서 역대칭이다.
- 각 endpoint의 기간 회사·날짜가 유효하다.
- mirror 두 회사의 회계 지문과 intercompany clearing 잔액이 일치한다.

현재 98쌍은 `account_id + header store_id` 집계에서 누락 차원 0,
차변/대변 역대칭 불일치 0, header 통화 불일치 0으로 통과했다. 다만 최종
승인 전에는 posting contract의 모든 line dimension까지 키를 확장해야 한다.

#### TODO

- [x] 98개 취소쌍의 account+store+금액·통화 기본 역대칭 검증
- [ ] posting contract의 전체 line dimension으로 역대칭 검증 확장
- [ ] 달력 생성 후 92개 no-candidate 쌍을 다시 계산
- [ ] mirror 식별자와 pair invariant를 별도 조사
- [ ] 취소·mirror cohort는 일반 전표 canary 이후 수행

### 문제 6 — draft·deleted의 정책이 확정되지 않았다

#### 왜 문제인지

draft는 아직 확정되지 않았으므로 confirm 시점에 최신 resolver를 적용할 수
있다. deleted 행은 일반 보고에서 제외되지만 FK와 감사 이력의
멀티테넌트 무결성은 여전히 중요하다. 모두 한 번에 UPDATE하면 불필요한
보고·감사 변화가 커진다.

#### 해결방안

- draft는 confirm command에서 기간을 재계산하는 것을 기본 정책으로 한다.
  기존 draft의 `period_id`를 nullify/backfill할지는 별도 결정한다.
- deleted는 활성·확정·취소·auto cohort가 모두 안정된 뒤 마지막에 처리한다.
- auto-created 전표는 생성 workflow/cron 회귀 테스트와 함께 처리한다.

#### 검증방안

- draft confirm 전후에 기간 없음·마감 race를 재검증한다.
- deleted를 제외한 보고 지문은 deleted cohort 처리와 무관하다.
- auto workflow 재실행 시 중복 전표가 생기지 않는다.

#### TODO

- [ ] draft의 period 저장 시점 정책 승인
- [ ] deleted 보정의 감사·보존 필요성 승인
- [ ] auto-created source별 멱등성 및 재실행 테스트

## 4. 의존성 지도

| 의존성 | 현재 상태 | 교정 시 조치 |
|---|---|---|
| `private._journal_write_core` | 회사 없는 period selector | 신규 writer release에서 resolver로 교체 |
| `create_mirror_journal...` | 회사 없는 selector | 상대회사 resolver로 교체 |
| `cancel_journal_with_everything_utc` | 취소 기간 직접 조회 | 공통 resolver로 교체 |
| `v_journal_entries_with_attachments` | `period_id` 노출 | 전후 API/report diff |
| `trg_audit_journal_entry_changes` | 모든 UPDATE 감사 | 예상 로그량·batch id 보완 |
| `trg_validate_je_store_id_required` | 과거 행 재검증 | blocker 0 재확인, trigger 유지 |
| `trigger_sync_journal_entries_utc` | NULL timestamp 보충 | NULL 0 gate, 암묵 변경 금지 |
| `check_cross_company_references` | 수정 SQL 문자열 제안 | 진단 전용으로 유지, 제안 SQL 직접 실행 금지 |
| `get_deletion_guide` | 수정/삭제 SQL 문자열 제안 | 실행 경로가 아님을 명시 |
| DB cron | 직접 period 의존 명령 없음 | 함수 간접 호출과 외부 scheduler 별도 확인 |
| 로컬 앱 코드 | 현재 repo에서 직접 참조 없음 | Edge/API/BI는 별도 telemetry 확인 |

## 5. 목표 객체와 책임

DRY, SRP, SSOT를 동시에 만족하려면 “공개 함수 하나”와 “내부 거대 함수
하나”를 같은 것으로 보면 안 된다.

| 객체/모듈 | 단일 책임 | SSOT |
|---|---|---|
| `PostingCommand` | 전기 요청의 불변 입력 | command/source identity |
| `JournalAggregate` | header+lines+분류+균형 원자성 | `journal_entries` + `journal_lines` |
| `FiscalCalendar` | 회사 회계연도·기간 lifecycle | `fiscal_years` + `fiscal_periods` |
| `PeriodResolver` | 회사+회계일 → 정확히 한 기간 | 유일한 private resolver |
| `CancellationPair` | 원전표/취소 관계와 역대칭 | 두 self-FK와 unique invariant |
| `IntercompanyPosting` | 두 회사 mirror workflow | pair/source identity |
| `PeriodCorrectionBatch` | 과거 기간 재분류 승인·실행·rollback | 불변 batch/item mapping |
| `IntegrityRegistry` | drift 탐지·경보 | detective control 정의 |

외부 write boundary는 계속
`public.insert_journal_with_everything_utc` 하나로 유지할 수 있다. 내부에서는
권한, 회계일, 기간, 분류, 라인 검증, 저장, 보조원장을 private SRP
component로 분리한다. `journal_detail_type`은 posting snapshot SSOT이며,
중복 의미의 `journal_type`은 모든 reader/writer 이관 후 마지막 release에서
제거한다.

## 6. 단계별 실행 플랜과 중단 조건

| 단계 | 작업 | 통과 조건 | 즉시 중단 조건 |
|---|---|---|---|
| H0 Freeze | 함수/view/trigger/hash, row count, 지문, caller snapshot | 동일 query 재실행 결과 설명 가능 | 정의 drift, 예상 외 신규 writer |
| H1 Calendar | 승인된 회사별 현재·익년 달력 provision | 허용 전기일 coverage 100%, overlap 0 | 회계연도 정책 미승인 |
| H2 Guard | resolver shadow 후 신규 writer 전환 | 신규 wrong/NULL period 0 | 업무 중단, ambiguous period |
| H3 Map | correction batch/item 불변 후보 생성 | candidate 1, old/target/hash 완비 | 후보 0/2+, report owner 미승인 |
| H4 Canary | 테스트 회사 → 2025 저위험 실제 cohort 소배치 | 회계 지문·audit·report diff 일치 | 금액/라인/source 변화 |
| H5 Expand | 활성 확정 → auto → 취소/mirror → deleted | cohort별 검증과 rollback rehearsal 완료 | stale row, lock/timeout 급증 |
| H6 Observe | 최소 1개 결산/reporting cycle 관찰 | drift 0, caller 0, reconciliation 일치 | 신규 우회 writer 또는 보고 차이 |
| H7 Cleanup | 레거시 selector/중복 컬럼 제거 | 참조 0, 독립 rollback 준비 | 외부 consumer 발견 |

## 7. 보정·rollback 계약

### 7.1 Correction item 최소 필드

- `batch_id`, `journal_id`, `company_id`
- `accounting_date`와 그 산출 정책/version
- `old_period_id`, `target_period_id`
- 후보 수와 resolver definition hash
- 원본 행 fingerprint
- `reason_code`
- `prepared_by`, `approved_by`, `corrected_by`
- 준비·승인·실행·검증 timestamp
- 실행 상태와 오류 코드

item은 준비 후 수정하지 않는다. 잘못된 item은 취소하고 새 batch를 만든다.

### 7.2 적용 조건

각 UPDATE는 최소한 다음 조건을 모두 만족해야 한다.

- 현재 `journal_id`, `company_id`, 회계일이 item과 같다.
- 현재 `period_id IS NOT DISTINCT FROM old_period_id`다.
- 현재 row fingerprint가 준비 시점과 같다.
- target period가 같은 회사 소유이며 회계일을 포함한다.
- target period가 승인된 상태다.

영향 행 수가 예상과 다르면 해당 batch transaction을 실패시킨다.

### 7.3 rollback 조건

rollback은 “다시 계산”하지 않고 item의 정확한 `old_period_id`를 사용한다.
단, 현재 값이 item의 `target_period_id`이고 다른 business field가 바뀌지 않은
경우에만 수행한다. 이미 후속 마감·수정이 발생한 stale item은 자동 rollback
하지 않고 회계 승인으로 재분류한다.

## 8. 최종 TODO 우선순위

### P0 — 변경 전 필수

- [ ] 회계일을 UTC date로 볼지 회사 local accounting date로 볼지 승인
- [ ] 회사별 fiscal calendar template 승인
- [ ] 2026 coverage 없는 실제 회사 5개의 기간 생성 승인
- [ ] API/Edge/BI/report 외부 `period_id` consumer 확인
- [ ] 운영 직전 read-only preflight와 정의 hash 재실행

### P0 — 신규 오류 차단

- [ ] 공통 company-scoped resolver shadow
- [ ] core·취소·mirror caller별 회귀
- [ ] coverage 100% 후 신규 writer fail-closed 전환
- [ ] 신규 wrong-company/NULL period 일별 탐지

### P1 — 과거 교정

- [ ] correction batch/item과 승인 workflow 구현
- [ ] 테스트 회사 canary
- [ ] 2025 실제 회사 활성·확정 cohort canary
- [ ] 기간별 보고 diff 회계 승인
- [ ] 활성 확정 전체 → auto → 취소/mirror → deleted 순차 적용
- [ ] 각 cohort rollback rehearsal

### P2 — 구조 정리

- [ ] 모든 직접 writer를 canonical boundary로 이관
- [ ] core를 SRP private component로 분해
- [ ] draft confirm·마감·역분개 lifecycle 강화
- [ ] 권한 최소화와 service-role 우회 제거
- [ ] reader migration 후 `journal_type` 제거
- [ ] 중복 event mapping 제거

## 9. 승인 없이는 실행하지 않을 항목

이 문서와 동봉 SQL은 설계·읽기 전용 사전점검 자료다. 다음 항목은 사용자와
회계 책임자의 명시적 승인 전에는 운영 DB에 적용하지 않는다.

- fiscal year/period INSERT 또는 UPDATE
- writer·trigger·RPC 교체
- `journal_entries.period_id` UPDATE
- correction audit table 생성
- 권한 변경
- `journal_type` 또는 중복 매핑 삭제
