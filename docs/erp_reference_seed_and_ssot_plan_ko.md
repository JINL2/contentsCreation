# Storebase ERP Reference Seed와 분류 SSOT 계획

> 프로젝트: `atkekzwgukdvucqntryo`  
> 기준일: 2026-07-24  
> 상태: production 읽기 전용 실측, 운영 변경 없음

## 1. 결론

세 객체의 책임을 다음처럼 고정한다.

| 객체 | 단일 책임 | 관계 |
|---|---|---|
| `journal_detail_types` | 회계 상세유형의 속성·라벨·family·입력 메타데이터 | 분류 master |
| `erp_event_catalog` | 기술/업무 이벤트를 상세유형에 매핑 | event N → detail 1 |
| `integrity_check_registry` | commit 후 drift를 탐지하는 검사 정의 | code-as-data |

`journal_detail_types.erp_event_kind`는 제거 대상이다. 이벤트 매핑을
`erp_event_catalog`와 역방향 컬럼 두 곳에 저장하므로 DRY와 SSOT를 위반하고,
실제 1:N 관계도 표현하지 못한다.

단, 지금 즉시 컬럼을 삭제하면 안 된다. routine/index/app 의존성 0과 branch
regression green을 확인한 독립 contract migration에서
`DROP COLUMN ... RESTRICT`로만 제거한다.

## 2. 문제

### 2.1 이벤트 매핑 중복

운영 실측:

| 항목 | 값 |
|---|---:|
| `journal_detail_types` | 60 |
| active detail | 60 |
| `journal_detail_types.erp_event_kind` 값 있음 | 2 |
| `erp_event_catalog` | 29 |
| active event | 29 |
| event가 가리키는 detail FK 누락 | 0 |
| 하나의 detail에 여러 event | 2 |
| duplicate event PK | 0 |
| catalog 중 역방향 컬럼으로 표현되지 않는 row | 27 |

`inventoryAdjustIn`에는 7개 event, `inventoryLoss`에는 3개 event가 연결된다.
따라서 detail row에 event 하나를 저장하는 역방향 모델은 구조적으로
불완전하다.

### 2.2 migration history 불완전

원격 2,567개 migration statement 검색 결과:

| 객체 | 관련 history |
|---|---:|
| `journal_detail_types` | 16 |
| `erp_event_catalog` | 0 |
| `integrity_check_registry` | 0 |

현재 운영 DB에 존재한다고 해서 새 data-less branch에 재현되는 것이 아니다.
두 SSOT 객체는 migration history 밖에서 만들어졌을 가능성이 있으며, 현재
repo에도 완전한 create+seed 원본이 없다.

### 2.3 registry의 동적 의존성

`integrity_check_registry.count_sql` 자체의 직접 `journal_type` 문자열 참조는
0이지만, legacy `journal_type`을 읽는 view를 이름으로 참조하는 edge가
4개다. 이 관계는 `pg_depend`가 보호하지 않는다.

따라서 view를 먼저 삭제하면 migration은 성공해도 daily integrity cron이
런타임에서 실패할 수 있다.

## 3. 왜 문제인지

### DRY

event→detail 매핑이 두 장소에 존재해 한쪽만 수정될 수 있다. 현재 27개
catalog row가 역방향 컬럼으로 표현되지 않는 상태가 그 증거다.

### SRP

- detail master는 상세유형의 회계 속성만 책임진다.
- event catalog는 외부/업무 event의 변환만 책임진다.
- integrity registry는 사후 검사를 등록·실행한다.

registry가 writer의 commit-time 예방 통제를 대신해서는 안 된다.

### SSOT

장부 row에는 확정된 `journal_detail_type` snapshot과 원인이 된
`erp_event_kind`를 함께 저장할 수 있다. 그러나 둘의 유효한 매핑은
`erp_event_catalog` 한 곳에서만 결정해야 한다.

### 확장성

새 이벤트가 기존 detail로 매핑되는 것은 catalog row 추가만으로 가능해야
한다. detail master schema 변경이나 역방향 컬럼 갱신이 필요하면 모듈 간
결합도가 다시 커진다.

## 4. 객체 모델

```mermaid
flowchart LR
    CMD["JournalPostingCommand<br/>event/source/amount/lines"]
      --> RESOLVER["ClassificationResolver"]
    EVENT["erp_event_catalog<br/>event → detail SSOT"]
      --> RESOLVER
    DETAIL["journal_detail_types<br/>detail metadata SSOT"]
      --> RESOLVER
    RESOLVER --> POSTING["CanonicalPostingService"]
    POSTING --> JE["journal_entries<br/>resolved snapshot"]
    POSTING --> JL["journal_lines"]
    JE --> CHECK["integrity_check_registry<br/>post-commit detection"]
    JL --> CHECK
```

목표 객체:

- `JournalPostingCommand`: 사용자/업무 모듈의 입력 value object
- `ClassificationResolver`: event, explicit manual detail, line inference의
  우선순위를 한 곳에서 적용
- `PostingRequestClaim`: timeout/retry/concurrency identity
- `PostingResult`: 한 요청이 만든 header/line/result-role 집합
- `IntegrityCheckDefinition`: 사후 탐지 query와 severity

공개 함수 `insert_journal_with_everything_utc`는 호환 facade로 유지하고,
위 객체들의 private orchestration을 호출한다. 실제 header/line persistence는
승인된 core 하나만 담당한다.

## 5. 해결방안과 배포 순서

### R0 — Evidence

1. `erp_reference_seed_preflight_readonly.sql` 결과 보존
2. 현재 rowset hash와 table/function/constraint hash 보존
3. 운영 migration history에 없는 객체임을 release evidence에 기록

현재 hash:

| 객체 | row | canonical seed hash |
|---|---:|---|
| `journal_detail_types` | 60 | `5e5ae9af480f1c065305b17dcbc351a6` |
| `erp_event_catalog` | 29 | `23838b5bca442a2b3bc25f1ead06c961` |
| `integrity_check_registry` | 41 | `7f7b51cb9e278199cf657b10663d06bc` |

detail의 physical hash는 중복 역방향 컬럼을 포함해
`06707ed969da91b83587171d3c015a14`다.

### R1 — Schema baseline

빈 PG15에 table, PK/FK/CHECK, index, RLS/ACL의 최종 정의를 설치한다.
과거 16개 detail migration을 순서대로 재생하는 대신 현재 final DDL을
하나의 검증된 baseline으로 만든다.

세 reference table의 목표 DDL은
`erp_reference_schema_baseline_draft.sql`에 고정했다.

- `journal_detail_types.erp_event_kind` 없음
- `uq_jdt_erp_event_kind` 없음
- required-input validator trigger 유지
- validator 함수는 명시적 `search_path`와 qualified call 사용
- 세 table 모두 RLS 활성화
- authenticated는 detail metadata만 조회 가능
- event catalog와 integrity registry는 authenticated 직접 조회 0

### R2 — Deterministic seed

적용 순서:

1. `journal_detail_types` — `erp_event_kind` 제외
2. `erp_event_catalog` — detail FK 검증
3. 모든 대상 view/function 설치
4. `integrity_check_registry` — 처음에는 disabled
5. 각 `count_sql` parse/execute smoke
6. 검사가 모두 green일 때 enabled 상태 복원

모든 seed는 stable text key 기반 UPSERT이며 두 번 실행해도 같은 hash여야
한다. `created_at`은 hash와 의미 비교에서 제외한다.

실제 artifact:

- `erp_reference_seed_draft.sql`
- `erp_integrity_registry_plan_preflight_readonly.sql`
- `erp_integrity_registry_smoke_readonly.sql`
- `erp_integrity_registry_activate_draft.sql`
- `run_erp_reference_seed_minlab.sh`

2026-07-24 PostgreSQL 18.3 빈 클러스터 실측:

| Gate | 결과 |
|---|---|
| target reference schema install | pass |
| seed 첫 적용 | pass |
| seed 두 번째 적용 | pass |
| detail/event/registry hash | pass |
| target detail에 inverse event column | 0 |
| authenticated RLS result | `60 / 0 / 0` |
| invalid `required_inputs` 차단 | pass |
| registry activation final hash | pass |

운영 READ ONLY dependency plan-smoke도 registry 41개 중
`planned=41`, `failed=0`으로 통과했다.

### R3 — Shadow validation

- event가 있으면 active catalog mapping과 저장 detail이 일치해야 한다.
- manual detail은 허용된 operation에서만 직접 지정한다.
- line inference는 event/manual detail이 없고 모든 line이 완전할 때만 쓴다.
- 기존 `journal_detail_types.erp_event_kind`는 읽지 않고 mismatch만 관찰한다.

### R4 — Consumer migration

다음 routine을 catalog/detail/registry 계약에 맞게 먼저 이동한다.

- `private.erp_event`
- `fn_build_inference_basket`
- `fn_detail_type_label`
- `fn_infer_journal_detail_type`
- `fn_integrity_journal_check_run`
- `fn_integrity_run`
- `transaction_template_get_list`
- `trg_fill_journal_detail_type`

line trigger는 detail을 다시 쓰는 owner가 아니라 canonical writer 결과를
비교하는 guard로 축소한다.

### R5 — Contract

다음 gate가 모두 true인 별도 maintenance release에서만 실행한다.

1. DB routine/view/index/trigger reference 0
2. app/Edge/released client reference 0
3. event/detail golden matrix green
4. month-end/cron/integrity green
5. branch full regression green
6. rollback DDL과 fingerprint 보존

그 후 `journal_detail_types.erp_event_kind`와 관련 index를
`RESTRICT`로 제거한다.

## 6. 검증방안

| Gate | 기대값 |
|---|---:|
| event→missing detail FK | 0 |
| duplicate event key | 0 |
| inverse column의 unmatched 값 | 0 |
| event/detail stored mismatch | 0 |
| reference seed 2회 적용 hash drift | 0 |
| registry target relation missing | 0 |
| registry query exception | 0 |
| registry→legacy view edge, contract 직전 | 0 |
| 신규 writer의 inverse column read | 0 |
| direct journal header/line writer | 승인 core 외 0 |

branch에서는 cron과 outbound HTTP를 비활성화한 상태로 이 gate를 먼저
실행한다.

## 7. Branch 판단

지금 새 branch를 다시 만드는 것은 보류한다.

이유:

1. 확정된 data-less migration blocker가 있다.
2. event catalog와 integrity registry의 migration history가 0이다.
3. remote-only Edge Function 16개의 source가 repo에 없다.
4. cron 41개와 outbound routine 15개를 비활성화하는 installer가 아직 없다.
5. 임시 DB token은 PG17.6.1 이상만 지원하지만 운영은 PG15.8이다.

다음 조건 후 branch를 만든다.

1. PG15 schema baseline restore green
2. reference seed 2회 적용 green
3. operation manifest에서 cron/outbound default-off
4. synthetic company/auth/accounting fixture 준비
5. production UUID/secret/URL scan 0

이 순서는 기존 사용자를 건드리지 않으면서 실제 운영과 같은 계약을 검증한다.

## 8. TODO

- [x] 세 SSOT table 구조/constraint/routine dependency 조사
- [x] content row count와 hash 고정
- [x] event↔detail 1:N 관계와 중복 inverse 컬럼 판정
- [x] remote migration-history coverage 판정
- [x] 재실행 가능한 read-only preflight 작성
- [x] 세 reference table의 target DDL/RLS/ACL draft
- [x] 세 table의 deterministic seed artifact 생성
- [x] 운영 registry 41개 dependency plan-smoke
- [x] PG18 seed 2회 적용과 hash 검증
- [ ] DB password 또는 full catalog exporter로 전체 schema baseline
- [ ] branch에서 registry query 82회 실행 smoke
- [ ] PG15 seed 2회 적용과 hash 검증
- [ ] PG17/18 forward compatibility
- [ ] inactive cron/outbound installer
- [ ] baseline 기반 data-less branch
- [ ] full accounting/integrity/concurrency regression
