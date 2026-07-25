# Storebase 재무 원장 SSOT 전환 마스터 플랜

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-24  
> 상태: 설계·읽기 전용 catalog/aggregate/preflight 조사, Release 2B/2C
> 초안 및 실제 Flutter 앱 writer/reader 감사 완료, 운영 DB 변경 없음

## 1. 목표와 변경 원칙

최종 목표는 다음과 같다.

1. 모든 신규 원장은 `public.insert_journal_with_everything_utc` 하나로 접수한다.
2. `JournalEntry + JournalLines`를 하나의 Aggregate로 생성하고 검증한다.
3. `erp_event_catalog`만 ERP 이벤트와 상세 유형의 매핑을 소유한다.
4. `journal_detail_types`는 상세 유형의 메타데이터만 소유한다.
5. `journal_entries.journal_detail_type`은 전기 시점의 확정된 분류 스냅샷이다.
6. `journal_type`은 모든 의존성을 제거한 마지막 릴리스에서 삭제한다.
7. 즉시 막아야 할 오류는 제약조건과 전기 트랜잭션에서 예방하고,
   `integrity_check_registry`는 사후 탐지와 조정에 사용한다.

이 작업은 `expand -> migrate -> contract` 순서를 따른다. 새 구조를 먼저
추가하고, 구 구조와 병렬 검증하고, 호출자를 옮긴 후 마지막에 구 구조를
삭제한다.

## 2. 목표 구조

```mermaid
flowchart TD
    A["업무 모듈 / 앱 / cron"] --> B["insert_journal_with_everything_utc<br/>공개 Command Boundary"]
    B --> N["Versioned Legacy Adapter<br/>Normalized Posting Input"]
    N --> C["권한·회사·기간·통화 정책 검증"]
    C --> D["분류·보조부 effect plan 결정"]
    D --> E["erp_event_catalog<br/>이벤트 매핑 SSOT"]
    D --> F["명시적 수동 상세 유형"]
    D --> G["전체 라인 형태 추론<br/>수동 전표의 보조 수단"]
    D --> P["ExecutionPlan<br/>정책 적용·결과 역할"]
    P --> M["PostingRequestClaim<br/>request/source identity 선점"]
    M --> H["_journal_write_core<br/>단일 Aggregate Persister"]
    H --> I["journal_entries<br/>Aggregate Root"]
    H --> J["journal_lines"]
    I --> K["즉시 무결성 제약"]
    J --> K
    K --> L["integrity_check_registry<br/>탐지·조정·경보"]
```

DRY는 함수를 하나의 거대한 프로시저로 만드는 것이 아니다. 공개 진입점과
저수준 저장기는 하나로 두되, 권한·기간·분류·멱등성·라인 검증은 각각
작은 SRP 함수로 분리한다.

실제 실행 순서와 앱 코호트, branch/rebuild gate는
`erp_journal_integrity_execution_plan_ko.md`를 기준으로 한다. 특히 매출,
stock count, cost reset/reconcile의 client-side 후속 전기는 컬럼 정리보다
먼저 서버의 동일 트랜잭션으로 이동해야 한다.

컬럼 contract 직전의 단일 fail-closed 판정은
`erp_journal_contract_zero_gate_readonly.sql`을 사용한다. 이 gate는
`pg_depend`뿐 아니라 routine/view/trigger, registry의 문자열 edge, Cron
재귀 edge, 공통 writer 우회, ACL, canonical data coverage, 관찰 증거의
신선도까지 함께 검사한다. 2026-07-24 운영 READ ONLY 기준선은 주요
blocker가 hard dependency 7, routine 25, view 5, trigger 5,
registry→legacy view 4, Cron transitive edge 1, direct INSERT bypass 6,
private core bypass 4, alternate system-writer caller 9임을 확인했다.

## 3. 문제별 계획

### 문제 1 — 상세 유형의 매핑 원천이 중복됨

#### 왜 문제인가

- `erp_event_catalog`에 29개 이벤트 매핑이 있지만
  `journal_detail_types.erp_event_kind`에도 2개가 중복되어 있다.
- 현재 `fn_infer_journal_detail_type`은 중복 컬럼을 먼저 읽는다.
- 새 이벤트를 카탈로그에만 추가하면 현재 추론 함수가 이를 모를 수 있다.
- 실제 테스트 전표 3건에서 저장값 `other`와 카탈로그의 정확한 상세 유형이
  달랐다.

이는 동일한 사실을 두 곳에 기록하는 DRY/SSOT 위반이다.

#### 해결방안

- 이벤트 매핑 SSOT를 `erp_event_catalog`로 고정한다.
- `journal_detail_types`는 라벨, family, category, required inputs, 활성 상태만
  관리한다.
- 새 catalog-only resolver를 기존 함수 옆에 추가한다.
- 기존 resolver와 trigger는 즉시 교체하지 않고 shadow 비교 기간 동안 유지한다.
- 참조가 0이 된 마지막 릴리스에서
  `journal_detail_types.erp_event_kind`와 인덱스를 삭제한다.

#### 검증방안

- 활성 이벤트 29개가 각각 정확히 하나의 활성 상세 유형으로 결정되어야 한다.
- 존재하지 않거나 비활성 이벤트는 `other`로 숨기지 않고 안정된 오류 코드로
  거부해야 한다.
- 이벤트가 있는 운영 전표의 `stored detail = catalog detail`이어야 한다.
- 테스트 데이터 차이 3건은 원인을 설명한 후 별도 승인으로만 수정한다.

#### TODO

- [ ] catalog-only resolver 초안 작성
- [ ] 29개 이벤트 전수 테스트
- [ ] 테스트 불일치 3건의 생성 경로와 기대값 확인
- [ ] 구/신 resolver shadow 결과 저장 및 비교
- [ ] 중복 컬럼을 읽는 객체가 0인지 카탈로그 재검사

### 문제 2 — 수동 분류와 계산 분류가 섞여 있음

#### 왜 문제인가

초기 가정처럼 이벤트가 없을 때 모든 전표를 라인 형태로 재추론하면 안 된다.
실데이터에서 다음 운영 전표 3건이 저장된 의미와 계산 결과가 달랐다.

| 전표 | 저장된 상세 유형 | 계산 결과 |
|---|---|---|
| `04517b95-f83b-4370-806d-291d007135d0` | `debtOffset` | `other` |
| `8fbe0006-5fd9-41ab-9e1b-dd91becdcf49` | `lend` | `prepaidRent` |
| `a7fe9b62-75f0-421a-845e-b706e0d476c9` | `lend` | `prepaidRent` |

계정 조합은 비슷해도 사용자가 의도한 업무 의미는 다를 수 있다. 따라서
`journal_detail_type`은 파생 캐시가 아니라 전기 시점의 분류 스냅샷이다.

또한 현재 활성 전표의 `origin`은 조사 시점에 모두 `manual`이었다. 이 값은
시스템/사용자 전기나 분류 결정 근거를 구분하는 신뢰 가능한 SSOT가 아니다.

#### 해결방안

신규 전기의 분류 우선순위를 다음과 같이 고정한다.

1. `erp_event_kind`가 있으면 활성 `erp_event_catalog` 매핑을 강제한다.
2. 이벤트가 없고 정책상 허용된 수동 전표이면, 활성 상태가 검증된
   `manual_detail_type`을 보존한다.
3. 명시값도 없을 때만 완성된 전체 라인으로 형태를 추론한다.
4. 수동 추론의 미등록 동적 결과만 `other`로 정규화한다.
5. 시스템 이벤트가 미해결이면 `other`로 대체하지 않고 실패시킨다.

기존 전표는 이력 스냅샷이므로 자동 재분류하지 않는다. 기존값과 새 계산값의
차이는 검토 목록으로만 만든다.

#### 검증방안

- 이벤트 전표에 충돌하는 수동 상세값을 보내면 요청 전체가 실패해야 한다.
- 허용된 수동 상세값은 계정 형태가 유사하더라도 그대로 저장되어야 한다.
- 상세값이 없는 수동 전표만 라인 추론을 사용해야 한다.
- 같은 입력은 항상 같은 `(detail_type, resolution_source)`를 반환해야 한다.
- 과거 전표에 UPDATE가 발생하지 않는 읽기 전용 shadow 검증이어야 한다.

#### TODO

- [ ] `event_catalog | manual_explicit | line_inference | legacy_snapshot`
      결정 근거 모델 확정
- [ ] 수동으로 선택 가능한 상세 유형 정책 확정
- [ ] 기존 전표 비교기는 저장값을 보존하고 계산값을 진단값으로만 노출
- [ ] `origin`을 권한 또는 분류 근거로 사용 중인 호출자 확인
- [ ] 분류 provenance를 저장할지 결과/로그에만 남길지 결정

### 문제 3 — 라인을 넣을 때마다 헤더 분류를 다시 씀

#### 왜 문제인가

`trg_journal_lines_fill_detail_type`은 각 라인 INSERT 후 헤더를 UPDATE한다.
현재 집계식은 최종 결과 기준으로 라인 순서에 독립적이지만, 전표가 만들어지는
동안 불완전한 라인 집합으로 여러 번 헤더를 바꾼다.

- Aggregate가 완성되기 전에 중간 상태가 존재한다.
- 라인 수만큼 불필요한 UPDATE와 trigger 부작용이 생긴다.
- 향후 비동기 처리나 다른 trigger가 중간 값을 관찰할 수 있다.
- 명시적 수동 분류도 나중 라인 INSERT가 덮어쓸 수 있다.

#### 해결방안

- 공개 writer가 전체 라인을 받은 후 분류를 한 번만 결정한다.
- header와 모든 lines를 한 트랜잭션에서 저장한다.
- 기존 trigger는 먼저 비교 전용으로 전환하고, 호출자 이관 후 제거한다.
- 직접 line INSERT 권한은 호출자 이관이 끝난 뒤 차단한다.

#### 검증방안

- N개 라인의 전표를 작성해도 상세 유형 결정은 한 번만 수행되어야 한다.
- 라인 순서를 바꾼 permutation 테스트에서 최종 지문이 같아야 한다.
- 중간 header 상태를 외부 트랜잭션이 관찰할 수 없어야 한다.
- 실패한 라인 하나가 있으면 header, lines, 보조 레코드가 모두 rollback되어야 한다.

#### TODO

- [ ] 전체 라인 입력을 받는 순수 line-shape resolver 설계
- [ ] 기존 journal-id 기반 resolver와 golden case 비교
- [ ] trigger를 compare-only로 바꾸는 별도 릴리스 작성
- [ ] trigger 호출/UPDATE 횟수 텔레메트리 추가
- [ ] zero-use 확인 후 trigger 제거

### 문제 4 — 공개 writer 이외의 쓰기 경로가 많음

#### 왜 문제인가

현재 direct INSERT, `insert_journal_system`, `_journal_write_core` 직접 호출,
취소·급여·감가상각·기초잔액·마감·mirror 전표 등 여러 경로가 존재한다.
어떤 경로는 기간, 권한, 멱등성, 출처, 차원, 분류 검증을 빠뜨릴 수 있다.

한 번에 모두 막으면 cron과 결산이 중단될 수 있으므로 호출자별 이관이 필요하다.

#### 해결방안

- `insert_journal_with_everything_utc`는 Command Boundary만 담당한다.
- `_journal_write_core`는 검증된 aggregate의 저수준 저장만 담당한다.
- 특수 업무 함수는 업무 오케스트레이션만 하고 PostingCommand를 제출한다.
- 기존 15개 인자 RPC는 앱 호환 adapter로 유지하고 내부 typed command로 변환한다.
- system mode는 client가 보낸 `created_by`가 아니라 신뢰된 DB 실행 주체로 판정한다.

#### 검증방안

- 정적 스캔에서 승인된 한 개의 저수준 persister 외 INSERT가 없어야 한다.
- 런타임 텔레메트리에서 모든 신규 전표가 공개 boundary를 거쳐야 한다.
- 같은 source/request를 재시도해도 두 번째 전표가 생기지 않아야 한다.
- 동시 요청, timeout 후 재시도, cron 중복 실행을 모두 시험한다.

#### TODO

- [ ] 모든 direct writer와 core caller 목록 동결
- [ ] 호출량과 마지막 사용 시점 계측
- [ ] 감가상각/선급비용/이연비용부터 이관
- [ ] 급여, 기초잔액, 마감, 취소, mirror 순으로 이관
- [ ] zero-use 후 우회 함수와 직접 DML 권한 제거

### 문제 5 — `journal_type`이 서로 다른 책임을 한 컬럼에 담음

#### 왜 문제인가

`journal_type`은 opening/closing/adjustment 같은 lifecycle, sale/purchase 같은
업무 분류, general 같은 기본값, 일부 validation 예외에 동시에 쓰인다.
이미 존재하는 `journal_detail_type`, `erp_event_kind`, 기간 통제, reversal 관계와
책임이 겹친다. 그러나 25개 함수, 5개 view, 2개 trigger 및 외부 RPC 인자에
의존성이 있어 지금 삭제하면 런타임 장애가 난다.

#### 해결방안

- 업무 분류는 `journal_detail_type`과 `erp_event_kind`로 이동한다.
- opening/closing은 명시적 이벤트/상세 유형과 기간 정책으로 표현한다.
- adjustment는 상세 메타데이터/정책으로 표현한다.
- reversal/cancellation은 관계 컬럼으로 표현한다.
- 레거시 RPC의 `p_journal_type`은 호환 adapter에서만 유지하고 deprecation한다.
- 모든 의존성이 0이 된 후 독립 maintenance release에서 컬럼을 삭제한다.

#### 검증방안

- DB catalog 검색, 함수 본문 검색, 앱/Edge/report 검색이 모두 0이어야 한다.
- 신규 `journal_type` write가 합의된 관찰 기간 동안 0이어야 한다.
- 월말/연말 결산, 기초잔액, 취소/역분개의 지문이 이전과 같아야 한다.
- 삭제 직전 스키마/데이터/원장 지문과 rollback artifact를 확보한다.

#### TODO

- [ ] 25개 함수의 의미별 대체 필드 매핑
- [ ] 5개 view와 2개 trigger 이관
- [ ] 앱·Edge Function·BI·리포트 사용처 조사
- [ ] 월말을 포함한 관찰 기간 합의
- [ ] 연말을 포함하지 못하면 annual closing dry-run 수행
- [ ] 참조 0 확인 후 별도 릴리스로 컬럼 삭제

### 문제 6 — 무결성 테이블의 역할이 과도해질 수 있음

#### 왜 문제인가

`integrity_check_registry`가 모든 검증의 정의를 보유하더라도, 잘못된 전표가
commit된 후 나중에 발견되는 구조라면 재무 무결성을 보장할 수 없다.
반대로 모든 정책을 하나의 writer에 하드코딩하면 SRP와 확장성이 무너진다.

#### 해결방안

검증을 세 층으로 나눈다.

| 층 | 역할 | 예시 |
|---|---|---|
| 예방 제약 | 잘못된 committed state를 불가능하게 함 | FK, CHECK, UNIQUE, deferred constraint trigger |
| 전기 정책 | 업무 문맥을 포함한 command 검증 | 권한, 기간, 분류, 차원, 멱등성 |
| 탐지 통제 | 우회·과거 drift·조정 차이를 발견 | integrity registry, cron, reconciliation |

`integrity_check_registry`는 세 번째 층의 SSOT이며 첫 번째와 두 번째 층을
대체하지 않는다.

#### 검증방안

- 실패해야 하는 command는 commit 전에 전체 rollback되어야 한다.
- registry 실행 오류와 실제 위반을 서로 다른 상태로 기록해야 한다.
- 알려진 baseline은 문서화하고, 신규 production-zero 위반만 즉시 경보한다.
- check 정의 변경은 검토 가능한 migration으로 관리한다.

#### TODO

- [ ] Release 0의 12개 check 정의 검토
- [ ] 먼저 production-zero 4개만 활성화
- [ ] baseline 8개는 원인/정리 계획 승인 후 단계 활성화
- [ ] runner 실패, NULL, timeout, 권한 오류 시험
- [ ] cron 실행과 경보 전달 경로 검증

### 문제 7 — 회계기간이 회사 범위 없이 선택됨

#### 왜 문제인가

`_journal_write_core`와 counterparty mirror는 전기일만으로
`fiscal_periods`를 조회한다. 회사는 `fiscal_years.company_id`에 있는데
이를 조인하거나 필터하지 않는다.

2026-07-24 읽기 전용 실측에서 활성·확정 전표 41,850건 중:

- 39,047건은 다른 회사 fiscal year의 `period_id`를 참조한다.
- 2,762건은 `period_id`가 NULL이다.
- 25건은 전기일이 저장된 기간 범위를 벗어난다.
- 현재 선택기를 1,159개 회사/일자 조합에 재현하면 1,159개 전부 다른 회사
  기간을 선택한다.

회사 범위로 올바르게 다시 찾으면 41,850건 중 7,117건만 기간 후보가 정확히
하나이고 34,733건은 자기 회사에 해당 날짜의 기간이 없다. 특히 2026년 실제
회사 전표 33,967건 중 coverage가 있는 것은 132건뿐이며, 조사일을 포괄하는
실제 회사는 9개 중 4개다. 따라서 selector만 즉시 교체하면 업무 중단이
발생한다.

이는 기간별 보고, 마감 통제, 멀티테넌트 경계를 동시에 훼손하는 P0
무결성 문제다.

#### 해결방안

- 기간은 반드시 `fiscal_years.company_id = p_company_id`로 한정한다.
- 먼저 회사별 fiscal calendar 정책과 현재/익년 기간을 선생성한다.
- onboarding과 annual rollover가 기간을 준비하고 writer는 생성하지 않는다.
- 0건 또는 2건 이상이면 임의 선택하지 않고 전기를 실패시킨다.
- mirror도 상대회사와 원래 회계일을 기준으로 독립적으로 기간을 결정한다.
- 신규 오류 차단과 기존 데이터 교정은 별도 release로 분리한다.
- 기존 39,047건은 보고/마감 영향과 후보 기간을 산출한 후 회계 승인으로만
  교정한다.

#### 검증방안

- 신규 전표의 period company와 journal company가 항상 같다.
- 각 회사/전기일의 후보 기간이 정확히 1개다.
- 기간 경계일, 윤일, UTC/회사 timezone 경계를 시험한다.
- 기존 데이터 교정 전후 금액·계정 지문과 기간별 보고 차이를 모두 보존한다.

#### TODO

- [ ] 회사 범위 period resolver를 additive로 작성
- [ ] 현재일 coverage 없는 실제 회사 5개의 2026 회계기간 준비
- [ ] onboarding/annual rollover 기간 선생성 workflow 설계
- [ ] 100% coverage 후 신규 writer 차단 패치를 Release 2A로 전환
- [ ] 39,047건의 후보 기간 및 보고 영향 산출
- [ ] NULL 2,762건과 범위 밖 25건의 원인 분류
- [ ] 별도 backfill 승인·감사·rollback 계획 작성

### 문제 8 — GL 균형과 보조원장 일치가 별개임

#### 왜 문제인가

`journal_entries`와 `journal_lines`가 균형이어도 cash, debt, fixed asset,
prepaid, inventory, payroll 보조부가 같은 거래를 완전하게 반영했다는 보장은
없다. 읽기 전용 preflight에서 hard missing target은 0이지만 다음이 확인됐다.

- cash line without flow 7건
- cash balance-chain mismatch 31 locations / 159 transitions
- fixed asset acquisition 금액 mismatch 1건
- inventory company 13/13, store 16/16 reconciliation gap
- active line에서 deleted salary target 참조 168건
- debt·prepaid·payroll의 GL 금액 의미 계약 미확정

`integrity_check_registry`로 사후 탐지만 하면 부분 commit을 예방할 수 없고,
반대로 모든 domain 규칙을 공개 writer 한 함수에 넣으면 SRP와 확장성이
무너진다.

#### 해결방안

- 공개 writer는 `PostingCommand` 접수와 transaction boundary만 소유한다.
- 각 domain은 `ReconciliationContract`와 작은 posting-effect validator로
  분리한다.
- 검증된 header, lines, 필요한 subledger effect는 같은 transaction에서
  `_journal_write_core`가 원자적으로 persist한다.
- 신규 오류는 strict-zero로 차단하고 기존 오류는 fingerprint cohort로
  동결한 뒤 승인된 repair release에서만 줄인다.
- reversal/cancellation은 GL뿐 아니라 각 보조부 effect도 역대칭으로 만든다.
- registry/view/cron은 예방 규칙의 대체물이 아니라 drift 탐지자다.

이 구조에서 “객체화”는 테이블마다 거대한 객체를 만드는 뜻이 아니다.
`PostingCommand`, `ResolvedClassification`, `ResolvedPeriod`,
`ValidatedJournalAggregate`, `SubledgerEffect`, `ReconciliationResult`처럼
책임과 불변식이 다른 값/전략을 분리하는 것이다.

#### 검증방안

- header/line/subledger 중 어느 단계에서 실패해도 잔여 row 0
- 동일 source/request의 순차·동시 retry에서 effect 정확히 1회
- 신규 cash line↔flow 1:1, 신규 inventory gap 0
- 타 회사/store 보조부 target 주입 실패
- 취소·역분개 전후 GL과 subledger aggregate가 역대칭
- 기존 cohort count/fingerprint 예상 외 증가 0
- domain별 fault injection과 concurrency test PASS

#### TODO

- [x] 보조원장 catalog/FK/aggregate 읽기 전용 감사
- [x] 보조원장 preflight 12/12 실행 검증
- [ ] debt/prepaid/payroll/fixed-asset depreciation 의미 계약 승인
- [ ] cash 7/31/159 및 ownership mismatch cohort 원인 분류
- [ ] inventory 13 company/16 store/3,471 invoice cohort 원인 분류
- [ ] domain별 posting-effect interface와 lock order 설계
- [ ] repair migration, rollback, delta manifest 작성
- [ ] 신규 strict-zero constraint/trigger를 shadow 후 단계 활성화

### 문제 9 — 멱등성 입력과 실행 정책을 같은 hash에 섞을 위험

#### 왜 문제인가

통화 정밀도, 회계기간, 분류 catalog는 시간이 지나며 바뀐다. 이 값을
`InputHash`에 포함하면 과거에 성공한 동일 요청을 재시도했을 때 정책 변경만으로
payload conflict가 발생한다. 반대로 raw JSON을 그대로 hash하면 UUID 대소문자,
시간대 표기, `100`/`100.00`, 라인 순서 차이로 같은 업무가 다른 요청이 된다.

기존 15개 인자 writer에는 request identity가 없고, 현재 line JSON은 nested
effect와 flat existing-object ID가 혼재한다. 이를 곧바로 새 writer의 내부
객체로 사용하면 레거시 호환 책임과 회계 실행 책임이 다시 결합된다.

#### 해결방안

- `InputHash`는 versioned adapter가 만든 정책 독립적 업무 의도와
  server-derived actor만 사용한다.
- numeric은 `trim_scale`로 표기만 정규화하고 값은 바꾸지 않는다.
- 기간·분류·통화 scale·rounding·결과 journal 역할은 `ExecutionPlanHash`에
  둔다.
- 승인된 namespace와 operation/result-role 계약은 수정하지 않고 새
  contract version을 추가하며, claim/key가 사용 version을 snapshot한다.
- 기존 15개 인자 형식은 compatibility adapter 한 곳에서만 해석한다.
- 신규 invoice/payroll/closing/mirror는 업무별 adapter와 planner를 사용하되
  같은 `PostingCommand`/`ExecutionPlan` 인터페이스를 구현한다.
- adapter는 parse·shape normalization만, integrity policy는 resolver/validator,
  저장은 `_journal_write_core`만 담당한다.

#### 검증방안

- UUID 대소문자·동일 instant의 timezone·numeric 표기·라인 순서 permutation은
  같은 `InputHash`
- 금액·설명·dimension의 실제 변경은 다른 `InputHash`
- 정책 version/기간/분류 변경은 같은 `InputHash`, 다른 `ExecutionPlanHash`
- duplicate line multiplicity 보존
- unknown key, 부분 request/source tuple, create와 existing ID 동시 지정은 거부
- legacy adapter와 workflow adapter가 같은 canonical 계약을 생성

#### TODO

- [x] 정책 독립 canonical adapter SQL 초안
- [x] `trim_scale(numeric)` 운영 지원 확인
- [x] synthetic golden vector 6/6 재실행
- [x] finalized registry 불변성과 claim contract-version snapshot 설계
- [ ] 실제 Storebase payload golden vector 확보
- [ ] invoice/payroll/closing/mirror 전용 adapter 계약 작성
- [x] 최소 로컬 PG18 clone에서 adapter 설치 및 오류 벡터 실행
- [ ] shadow hash drift가 설명 가능한 0건이 될 때까지 caller별 비교

## 4. 릴리스 순서와 중단 조건

| Release | 작업 | 통과 조건 | 즉시 중단 조건 |
|---|---|---|---|
| 0 Observe | 무결성 check를 비활성 설치 후 검증 | 오류 없이 baseline 설명 가능 | `CHECK_ERROR`, 예상 외 production 위반 |
| 1 Classification expand | 새 resolver와 shadow 비교 | 29개 event 통과, 차이 모두 설명 | 운영 이력 자동 변경, 미해결 system event |
| 2A-0 Calendar | 회사별 현재/익년 기간 선생성 | 허용 전기일 coverage 100% | 미승인 회계연도 가정 |
| 2A-1/2 Period guard | 회사 범위 resolver shadow 후 전환 | 신규 cross-company period 0 | missing period로 업무 중단 |
| 2B–2F Writer expand | typed command와 SRP helper | golden/failure/concurrency 테스트 통과 | 회계 지문 변화, 부분 commit |
| 2G Subledger shadow | domain 계약·기존 부채 cohort·shadow 대사 | hard missing 0, 기존/신규 delta 분리 | 미정 금액 의미를 임의 구현 |
| 3 Caller migration | 업무 흐름별 우회 제거 | 각 흐름의 retry/rollback 동일성 | cron/결산 회귀, source trace 유실 |
| 3B Subledger enforce | repair 후 신규 strict-zero·원자 effect 강제 | 신규 보조부 gap 0 | 기존 부채로 정상 업무 차단 |
| 4 Lifecycle/readers | `journal_type` 의미 분해 | DB·외부 참조 0 | 호환 RPC 또는 보고서 사용 발견 |
| 5 Security | 권한 최소화 | 정상 흐름 성공, 우회 시도 실패 | 신뢰된 cron/system caller 차단 |
| 6 Contract | 레거시 컬럼/매핑 삭제 | 전체 회귀 및 rollback 준비 완료 | 신규 write/참조 한 건이라도 존재 |

각 릴리스는 독립 rollback이 가능해야 한다. Release 6 이전에는
`journal_type`이나 중복 매핑 컬럼을 삭제하지 않는다.

Release 5의 상세 순서는 credential rotation → `SECURITY DEFINER`
hardening → actor/system capability 분리 → caller migration → 함수 ACL 회수
→ direct table DML/default privilege 잠금이다. 권한을 먼저 회수하면 정상
앱과 cron을 중단시킬 수 있다. 상세 근거와 검증 SQL은 다음 문서가 SSOT다.

- `erp_journal_security_privilege_plan_ko.md`
- `erp_journal_security_preflight_readonly.sql`
- `erp_journal_regression_concurrency_cron_plan_ko.md`
- `erp_journal_regression_preflight_readonly.sql`
- `erp_journal_concurrency_fault_runner_spec_ko.md`
- `erp_journal_subledger_reconciliation_plan_ko.md`
- `erp_journal_subledger_preflight_readonly.sql`
- `erp_journal_domain_semantic_contract_plan_ko.md`
- `erp_journal_domain_dependency_preflight_readonly.sql`
- `erp_journal_schedule_occurrence_preflight_readonly.sql`
- `erp_journal_debt_semantic_preflight_readonly.sql`
- `erp_journal_payroll_semantic_preflight_readonly.sql`
- `erp_journal_amortization_semantic_preflight_readonly.sql`
- `erp_journal_fixed_asset_semantic_preflight_readonly.sql`
- `erp_journal_external_dependency_migration_plan_ko.md`
- `erp_journal_external_dependency_preflight_readonly.sql`
- `erp_journal_caller_inventory_preflight_readonly.sql`
- `erp_journal_posting_request_claim_plan_ko.md`
- `erp_journal_release2c_posting_claim_draft.sql`
- `erp_journal_posting_claim_preflight_readonly.sql`
- `erp_journal_normalized_command_hash_v1_plan_ko.md`
- `erp_journal_normalized_command_preflight_readonly.sql`
- `erp_journal_release2b_policy_registry_draft.sql`
- `erp_journal_release2b_canonical_adapter_draft.sql`
- `erp_journal_hash_v1_golden_vectors_readonly.sql`

## 5. 검증 매트릭스

### 회계 무결성

- 차변 합계 = 대변 합계
- 통화 정밀도와 반올림 일치
- 정상 전표는 유효 라인 2개 이상
- 계정과 모든 차원이 같은 회사/허용 범위에 속함
- 닫힌 기간에 INSERT/UPDATE/DELETE/취소 우회 불가
- reversal은 원전표와 금액·차원이 역대칭이고 관계가 1:1
- period의 fiscal year 회사 = journal 회사
- 전기일에 대한 회사별 period 후보 = 정확히 1개

### 분류

- 29개 event catalog 전수
- event + 충돌 manual detail
- event 없음 + 유효 manual detail
- event 없음 + manual 없음 + 추론 가능
- event 없음 + 추론 불가
- inactive/missing event와 inactive detail
- 기존 6개 차이 사례 회귀

### 트랜잭션과 멱등성

- header 성공 후 line 실패
- 보조 객체 성공 후 journal 실패
- 같은 request의 순차/동시 재시도
- 네트워크 timeout 후 재호출
- cron이 겹쳐 실행되는 경우

### 특수 회계 흐름

- 기초잔액
- 월말/연말 마감
- 결산 조정과 차기 역분개
- 감가상각
- 선급/이연 상각
- 급여
- 재고 입고/판매/원가/실사/폐기
- 취소, soft delete, mirror/counterparty

### 보안

- 익명/일반 사용자의 core 직접 실행 실패
- `PUBLIC`/`anon` executable journal writer 0
- 타 회사/타 매장 차원 주입 실패
- client가 system actor를 위조해도 실패
- 승인된 cron과 maintenance role만 system 경로 성공
- journal `SECURITY DEFINER` unsafe/missing search path 0
- DB function credential literal signal 0 및 기존 credential 폐기
- 신규 function/table default privilege가 자동 노출을 만들지 않음

## 6. 전체 TODO 체크리스트

### 지금 수행할 작업

- [ ] 본 플랜의 분류 우선순위와 수동 상세 유형 정책 승인
- [x] Release 0 무결성 기준선과 읽기 전용 검증안 작성
- [x] Release 1 resolver/shadow 설계 작성, 운영 미적용
- [x] journal/subledger 회귀 지문과 읽기 전용 preflight 작성·실행
- [x] debt/prepaid/payroll/fixed-asset 함수·trigger·cron dependency 감사
- [x] domain 의미 계약 초안과 dependency preflight 8/8 실행
- [x] schedule occurrence·fixed-asset existing-debt preflight 8/8 실행
- [x] domain table RLS·ACL·runtime DML surface 감사
- [x] debt 2,559건 원금·잔액·journal·취소 cohort 및 의미 preflight 8/8 실행
- [x] payroll 189건 금액식·journal allocation·funding cohort 및 의미 preflight 8/8 실행
- [x] prepaid/deferred 계산식·schedule·lineage cohort 및 의미 preflight 8/8 실행
- [x] fixed-asset 두 engine shadow·누계·schedule·취득 lineage 및 의미 preflight 8/8 실행
- [x] DB trigger·reader·writer·cron·workflow caller inventory preflight 9/9 실행
- [x] concurrency·fault injection·cron rehearsal C01–C16 실행 명세 작성
- [x] PostingRequestClaim 객체·다중 identity key·retention 설계
- [x] Release 2C additive draft와 read-only preflight 9/9 실행
- [x] InputHash/ExecutionPlanHash 분리와 canonical object v1 설계
- [x] `p_base_amount` dead parameter·통화 precision SSOT 부재 확인
- [x] canonical-command/hash preflight 10/10 운영 실행
- [x] currency policy·identity namespace·result-role registry additive draft
- [x] active currency NULL 176건·non-NULL base mismatch 4건 기준선 분리
- [x] InputHash/PlanHash synthetic golden vector 6/6 실행
- [x] 정책 독립 canonical adapter SQL 초안 및 PL/pgSQL parse 검증
- [x] policy-independent golden hash 재동결
- [ ] debt settlement 상태 전이·통화·reversal 의미 계약 승인
- [ ] payroll 환율/base amount·tax·inter-branch reciprocal 계약 승인
- [ ] prepaid 완료 2건 delta 504,179 및 partial lineage 회계 정책 승인
- [ ] fixed-asset 취득월·반올림·손상 후 재측정·처분 의미 계약 승인
- [x] 최소 로컬 PG18 clone에서 16-session concurrency runner 구현·실행
- [x] 최소 로컬 PG18 clone에서 Release 2C schema/deferred trigger 설치 검증
- [x] canonical hash v1 synthetic golden vector 고정
- [ ] workflow 실 payload golden vector 승인
- [ ] company/currency별 ledger·settlement·exchange precision 정책 승인
- [ ] 기존 currency NULL 176건·mismatch 4건의 원거래 통화 증빙 검토
- [ ] cron 41/67 rehearsal
- [ ] 실제 회사 5개의 2026 calendar coverage를 승인된 정책으로 준비
- [x] Release 2A 구조적 기간 resolver를 비운영 PG18에서 우선 검증
- [ ] period lifecycle SSOT와 writer shadow 연결을 비운영 환경에서 검증
- [ ] 기존 39,047건의 기간 교정 영향 보고서 작성
- [ ] 운영 3건과 테스트 3건의 차이를 검토 티켓으로 고정
- [x] DB 내부 외부-caller 관측 범위와 삭제 금지 gate 확정
- [ ] 실제 Storebase 앱·Edge·BI source/static dependency 연결
- [ ] 세 credential literal 후보의 소유자·효력·rotation 승인
- [ ] 실제 앱/Edge/cron caller inventory와 ACL 이관 순서 확정

### 적용 전

- [ ] 운영 백업과 함수 정의 snapshot 확보
- [ ] 회계 지문 기준값 확보
- [ ] rollback SQL 검토
- [ ] 배포/관찰 기간과 책임자 결정
- [ ] 월말·cron·연말 시나리오 일정 반영

### 완료 기준

- [ ] 모든 신규 원장이 공개 writer 한 곳을 통과
- [ ] 이벤트 매핑 SSOT가 `erp_event_catalog` 한 곳뿐임
- [ ] 수동 분류와 자동 분류의 결정 근거가 추적 가능함
- [ ] 모든 우회 DML과 core 공개 권한이 제거됨
- [ ] `journal_type` 참조와 신규 쓰기가 0임
- [ ] 삭제 후 전체 회귀 테스트와 무결성 check가 통과함

## 7. 현재 권고 결정

지금 승인해야 할 것은 컬럼 삭제가 아니라 다음 계약이다.

1. 이벤트가 있으면 catalog가 절대 우선한다.
2. 이벤트가 없는 수동 전표에서는 검증된 명시 상세값을 업무 의도로 보존한다.
3. 라인 추론은 명시값이 없을 때만 사용하는 보조 수단이다.
4. 기존 전표는 자동 재분류하지 않는다.
5. `integrity_check_registry`는 탐지 통제이며 commit 전 검증을 대체하지 않는다.
6. 모든 쓰기 경로 이관과 참조 0 확인 전에는 `journal_type`을 삭제하지 않는다.
7. 회사 범위가 검증되지 않은 회계기간 선택을 P0로 차단하고, 과거 교정은
   별도 회계 승인 release로 수행한다.
8. `InputHash`는 정책 독립 업무 입력, `ExecutionPlanHash`는 당시 적용 정책을
   증명하며 retry conflict는 `InputHash`로만 판정한다.
9. 기존 15개 인자 RPC는 compatibility adapter이고, multi-journal workflow의
   업무 오케스트레이터나 무결성 엔진 자체가 아니다.

이 계약이 확정되면 Release 1 shadow 구현은 운영 데이터 변경 없이 진행할 수
있다.
