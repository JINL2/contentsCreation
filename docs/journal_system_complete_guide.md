{
  `path`: `/Applications/XAMPP/xamppfiles/htdocs/mysite/docs/journal_system_complete_guide.md`,
  `content`: `# 분개 시스템 완전 가이드 (Journal System Complete Guide)

> **지원 플랫폼**: JavaScript/TypeScript (Web), Dart (Flutter)

## 📋 목차
1. [시스템 개요](#시스템-개요)
2. [핵심 개념](#핵심-개념)
3. [데이터베이스 스키마](#데이터베이스-스키마)
4. [RPC 함수 상세](#rpc-함수-상세)
5. [데이터 흐름](#데이터-흐름)
6. [실제 사용 예시](#실제-사용-예시)
7. [내부 거래 미러 분개](#내부-거래-미러-분개)
8. [중요 개념 정리](#중요-개념-정리)

---

## 시스템 개요

### 목적
이 시스템은 **이중 부기 회계 시스템**으로, 분개(Journal Entry) 템플릿을 사용하여 빠르고 정확한 회계 처리를 지원합니다.

### 핵심 기능
1. **템플릿 기반 분개**: 자주 사용하는 거래를 템플릿으로 저장
2. **자동 미러 분개**: 내부 회사 간 거래 시 양쪽 장부 자동 생성
3. **차대 균형 검증**: 차변/대변 합계 자동 검증
4. **채권/채무 추적**: 외상 거래 자동 추적
5. **고정자산 관리**: 자산 취득 시 자동 등록

---

## 핵심 개념

### 1. 이중 부기 (Double-Entry Bookkeeping)
- 모든 거래는 **차변(Debit)**과 **대변(Credit)**으로 구성
- 차변 합계 = 대변 합계 (필수!)

### 2. 분개 구조
```
journal_entry (헤더)
  ├─ journal_line 1 (차변 또는 대변)
  ├─ journal_line 2 (차변 또는 대변)
  └─ journal_line N (차변 또는 대변)
```

### 3. 내부 거래 (Inter-company Transaction)
- 내가 소유한 2개 이상의 회사 간 거래
- **미러 분개 (Mirror Entry)**: 양쪽 회사 장부에 자동으로 반대 분개 생성
- 예: A회사 → B회사 송금
  - A회사: \"B회사에 송금\" 분개
  - B회사: \"A회사로부터 수령\" 분개 (자동 생성)

### 4. 템플릿 (Template)
- 자주 사용하는 거래의 **구조**만 저장
- 금액은 `\"0\"`으로 저장 (사용 시 실제 금액 입력)

---

## 데이터베이스 스키마

### 1. transaction_templates (템플릿 테이블)

**용도**: 자주 사용하는 분개 패턴을 저장

**주요 컬럼**:
```sql
- template_id (UUID, PK): 템플릿 고유 ID
- name (TEXT): 템플릿 이름 (예: \"현금 매출\")
- data (JSONB): 분개 라인 배열 (핵심!)
- company_id (UUID): 회사 ID
- store_id (UUID): 매장 ID
- counterparty_id (UUID): 거래처 ID
- counterparty_cash_location_id (UUID): 거래처 현금 위치 ID
- permission (VARCHAR): 권한 ID (features 테이블 참조)
- visibility_level (VARCHAR): 'public' 또는 'private'
- tags (JSONB): 필터링용 태그
- template_description (TEXT): 설명
```

**data JSONB 구조**:
```json
[
  {
    \"type\": \"debit\",                    // UI용 (RPC는 무시)
    \"debit\": \"0\",                       // 차변 금액 (기본값)
    \"credit\": \"0\",                      // 대변 금액 (기본값)
    \"amount\": \"0\",                      // UI용
    \"account_id\": \"uuid\",               // 계정과목 ID
    \"account_name\": \"Cash\",             // 계정과목 이름 (UI용)
    \"description\": \"설명\",               // 라인 설명
    \"category_tag\": \"cash\",             // 카테고리 (UI용)
    \"cash_location_id\": \"uuid\",         // 현금 위치 ID
    \"cash_location_name\": \"Cashier\",    // 현금 위치 이름 (UI용)
    \"counterparty_id\": \"uuid\",          // 거래처 ID
    \"counterparty_name\": \"거래처명\",     // 거래처 이름 (UI용)
    
    // 선택적 객체들
    \"cash\": {                           // 현금 관련
      \"cash_location_id\": \"uuid\"
    },
    \"debt\": {                           // 채권/채무 관련
      \"counterparty_id\": \"uuid\",
      \"direction\": \"receivable\",        // 또는 \"payable\"
      \"category\": \"sales\",
      \"interest_rate\": \"5.0\",
      \"interest_account_id\": \"uuid\",
      \"interest_due_day\": \"25\",
      \"issue_date\": \"2025-01-01\",
      \"due_date\": \"2025-12-31\",
      \"description\": \"외상 판매\",
      \"linkedCounterparty_companyId\": \"uuid\",      // 내부 회사 ID
      \"linkedCounterparty_store_id\": \"uuid\"        // 내부 회사 매장 ID
    },
    \"fix_asset\": {                      // 고정자산 관련
      \"asset_name\": \"컴퓨터\",
      \"acquisition_date\": \"2025-01-01\",
      \"useful_life_years\": \"5\",
      \"salvage_value\": \"100000\"
    }
  }
]
```

**조회 방법**:
```sql
SELECT template_id, name, data, counterparty_id, counterparty_cash_location_id
FROM transaction_templates
WHERE company_id = 'your-company-uuid'
  AND is_active = true;
```

---

### 2. journal_entries (분개 헤더 테이블)

**용도**: 분개의 헤더 정보 저장

**주요 컬럼**:
```sql
- journal_id (UUID, PK): 분개 고유 ID
- company_id (UUID, NOT NULL): 회사 ID
- store_id (UUID): 매장 ID
- entry_date (DATE, NOT NULL): 분개 일자
- period_id (UUID): 회계기간 ID (자동 계산)
- currency_id (UUID): 통화 ID (자동 계산)
- exchange_rate (NUMERIC): 환율 (기본값 1.0)
- base_amount (NUMERIC): 총 금액 (차변 합계)
- description (TEXT): 분개 설명
- journal_type (TEXT): 분개 유형 (현재 사용 안함)
- counterparty_id (UUID): 거래처 ID
- created_by (UUID): 생성자 ID
- approved_by (UUID): 승인자 ID
- approved_at (TIMESTAMP): 승인 시간
- created_at (TIMESTAMP): 생성 시간
- is_deleted (BOOLEAN): 삭제 여부
- is_auto_created (BOOLEAN): 미러 분개 여부
- is_draft (BOOLEAN): 임시저장 여부
- reference_number (TEXT): 참조 번호
```

**조회 방법**:
```sql
SELECT * FROM journal_entries
WHERE company_id = 'your-company-uuid'
  AND entry_date BETWEEN '2025-01-01' AND '2025-12-31'
  AND is_deleted = false
ORDER BY entry_date DESC;
```

---

### 3. journal_lines (분개 라인 테이블)

**용도**: 분개의 각 차변/대변 항목 저장

**주요 컬럼**:
```sql
- line_id (UUID, PK): 라인 고유 ID
- journal_id (UUID, NOT NULL, FK): 분개 ID
- account_id (UUID, NOT NULL, FK): 계정과목 ID
- description (TEXT): 라인 설명
- debit (NUMERIC): 차변 금액 (기본값 0)
- credit (NUMERIC): 대변 금액 (기본값 0)
- store_id (UUID): 매장 ID
- created_at (TIMESTAMP): 생성 시간
- counterparty_id (UUID): 거래처 ID
- is_deleted (BOOLEAN): 삭제 여부
- fixed_asset_id (UUID, FK): 고정자산 ID
- debt_id (UUID, FK): 채권/채무 ID
- cash_location_id (UUID, FK): 현금 위치 ID
```

**조회 방법**:
```sql
SELECT jl.*, a.account_name, a.account_type
FROM journal_lines jl
JOIN accounts a ON jl.account_id = a.account_id
WHERE jl.journal_id = 'your-journal-uuid'
  AND jl.is_deleted = false
ORDER BY jl.created_at;
```

---

### 4. debts_receivable (채권/채무 테이블)

**용도**: 외상 거래 추적

**주요 컬럼**:
```sql
- debt_id (UUID, PK): 채권/채무 ID
- company_id (UUID): 회사 ID
- store_id (UUID): 매장 ID
- counterparty_id (UUID): 거래처 ID
- direction (TEXT): 'receivable' (받을돈) 또는 'payable' (줄돈)
- category (TEXT): 거래 유형 (sales, purchase, loan 등)
- account_id (UUID): 계정과목 ID
- related_journal_id (UUID): 관련 분개 ID
- original_amount (NUMERIC): 원래 금액
- remaining_amount (NUMERIC): 남은 금액
- interest_rate (NUMERIC): 이자율
- interest_account_id (UUID): 이자 계정과목 ID
- interest_due_day (INT): 이자 납부일
- issue_date (DATE): 발생일
- due_date (DATE): 만기일
- status (TEXT): 상태 ('unpaid', 'paid', 'partial' 등)
- description (TEXT): 설명
- linked_company_id (UUID): 내부 회사 ID (내부 거래인 경우)
- linked_company_store_id (UUID): 내부 회사 매장 ID
- is_active (BOOLEAN): 활성 여부
```

**조회 방법**:
```sql
SELECT d.*, c.counterparty_name
FROM debts_receivable d
JOIN counterparties c ON d.counterparty_id = c.counterparty_id
WHERE d.company_id = 'your-company-uuid'
  AND d.status = 'unpaid'
  AND d.is_active = true;
```

---

### 5. fixed_assets (고정자산 테이블)

**용도**: 고정자산 관리

**주요 컬럼**:
```sql
- asset_id (UUID, PK): 자산 ID
- company_id (UUID): 회사 ID
- store_id (UUID): 매장 ID
- account_id (UUID): 계정과목 ID
- asset_name (TEXT): 자산 이름
- acquisition_date (DATE): 취득일
- acquisition_cost (NUMERIC): 취득 원가
- useful_life_years (INT): 내용연수
- salvage_value (NUMERIC): 잔존 가치
- depreciation_method_id (UUID): 감가상각 방법 ID
- related_journal_line_id (UUID): 관련 분개 라인 ID
- is_active (BOOLEAN): 활성 여부
```

---

### 6. account_mappings (계정 매핑 테이블)

**용도**: 내부 거래 시 계정과목 자동 매핑

**주요 컬럼**:
```sql
- mapping_id (UUID, PK): 매핑 ID
- my_company_id (UUID): 내 회사 ID
- my_account_id (UUID): 내 계정과목 ID
- counterparty_id (UUID): 거래처 ID (상대 회사)
- linked_account_id (UUID): 상대 회사 계정과목 ID
- direction (TEXT): 방향 (용도 불명확, 현재 사용 안함)
```

**예시**:
```sql
-- A회사의 외상매출금 ↔ B회사의 외상매입금 매핑
INSERT INTO account_mappings (
  my_company_id, my_account_id, counterparty_id, linked_account_id
) VALUES (
  'a-company-uuid',
  'accounts-receivable-uuid',
  'b-company-as-counterparty-uuid',
  'accounts-payable-uuid'
);
```

---

### 7. counterparties (거래처 테이블)

**용도**: 거래처 정보 관리

**주요 컬럼**:
```sql
- counterparty_id (UUID, PK): 거래처 ID
- company_id (UUID): 소유 회사 ID
- counterparty_name (TEXT): 거래처 이름
- linked_company_id (UUID): 내부 회사 ID (내부 거래처인 경우)
```

**내부 거래처 vs 외부 거래처**:
```sql
-- 외부 거래처 (일반 고객/공급업체)
{
  counterparty_id: \"external-uuid\",
  counterparty_name: \"삼성전자\",
  linked_company_id: NULL  ← 내 회사 아님
}

-- 내부 거래처 (내가 소유한 다른 회사)
{
  counterparty_id: \"internal-uuid\",
  counterparty_name: \"우리 B지점\",
  linked_company_id: \"b-company-uuid\"  ← companies 테이블의 실제 회사 ID
}
```

---

### 8. cash_locations (현금 위치 테이블)

**용도**: 현금, 은행, 금고 위치 관리

**주요 컬럼**:
```sql
- cash_location_id (UUID, PK): 위치 ID
- company_id (UUID): 회사 ID
- store_id (UUID): 매장 ID
- location_name (TEXT): 위치 이름
- location_type (TEXT): 'cash', 'bank', 'vault'
- currency_id (UUID): 통화 ID
- bank_account (TEXT): 은행 계좌번호
- bank_name (TEXT): 은행 이름
```

---

### 9. accounts (계정과목 테이블)

**용도**: 계정과목 정의

**주요 컬럼**:
```sql
- account_id (UUID, PK): 계정과목 ID
- account_name (TEXT): 계정과목 이름
- account_type (TEXT): 'asset', 'liability', 'equity', 'income', 'expense'
- account_code (VARCHAR): 계정 코드
- company_id (UUID): 회사 ID (NULL이면 기본 계정)
- is_default (BOOLEAN): 시스템 기본 계정 여부
```

---

## RPC 함수 상세

### 1. insert_journal_with_everything

**목적**: 분개 생성 및 관련 데이터 자동 처리

**함수 시그니처**:
```sql
CREATE FUNCTION insert_journal_with_everything(
  p_base_amount NUMERIC,              -- 총 금액 (검증용)
  p_company_id UUID,                   -- 회사 ID
  p_created_by UUID,                   -- 생성자 ID
  p_description TEXT,                  -- 분개 설명
  p_entry_date TIMESTAMP,              -- 분개 일자
  p_lines JSONB,                       -- 분개 라인 배열 (핵심!)
  p_counterparty_id TEXT DEFAULT NULL, -- 거래처 ID
  p_if_cash_location_id TEXT DEFAULT NULL, -- 상대방 현금 위치 ID
  p_store_id TEXT DEFAULT NULL         -- 매장 ID
) RETURNS UUID
```

**파라미터 상세**:

| 파라미터 | 타입 | 필수 | 설명 | 예시 |
|---------|------|------|------|------|
| `p_base_amount` | NUMERIC | ✅ | 차변 합계 (검증용) | 1000000 |
| `p_company_id` | UUID | ✅ | 회사 ID | \"a-company-uuid\" |
| `p_created_by` | UUID | ✅ | 생성자 사용자 ID | \"user-uuid\" |
| `p_description` | TEXT | ✅ | 분개 설명 | \"현금 매출\" |
| `p_entry_date` | TIMESTAMP | ✅ | 분개 일자 | \"2025-10-04\" |
| `p_lines` | JSONB | ✅ | 분개 라인 배열 | [라인1, 라인2] |
| `p_counterparty_id` | TEXT | ❌ | 거래처 ID | \"counterparty-uuid\" |
| `p_if_cash_location_id` | TEXT | ❌ | 상대방 현금 위치 ID (내부 거래 시) | \"b-vault-uuid\" |
| `p_store_id` | TEXT | ❌ | 매장 ID | \"store-uuid\" |

**주요 로직**:

#### Step 1: 회계기간 자동 조회
```sql
SELECT f.period_id INTO _period_id
FROM fiscal_periods f
WHERE f.start_date <= p_entry_date 
  AND f.end_date >= p_entry_date
ORDER BY f.start_date DESC
LIMIT 1;
```

#### Step 2: 통화 정보 자동 조회
```sql
SELECT c.base_currency_id INTO currency_id
FROM companies c
WHERE c.company_id = p_company_id;
```

#### Step 3: 차대 균형 검증
```sql
total_debit := 0;
total_credit := 0;

FOR line IN SELECT * FROM jsonb_array_elements(p_lines)
LOOP
  total_debit := total_debit + COALESCE((line->>'debit')::NUMERIC, 0);
  total_credit := total_credit + COALESCE((line->>'credit')::NUMERIC, 0);
END LOOP;

IF total_debit != total_credit THEN
  RAISE EXCEPTION '차변과 대변의 합계가 일치하지 않습니다.';
END IF;
```

#### Step 4: journal_entries 생성
```sql
INSERT INTO journal_entries (
  journal_id, company_id, store_id, entry_date, period_id,
  currency_id, exchange_rate, base_amount, description,
  counterparty_id, created_by, created_at
) VALUES (
  new_journal_id, 
  p_company_id, 
  p_store_id::UUID, 
  p_entry_date,
  _period_id, 
  currency_id, 
  1.0,  -- exchange_rate
  total_debit,  -- base_amount
  p_description,
  p_counterparty_id::UUID, 
  p_created_by, 
  p_entry_date
);
```

#### Step 5: journal_lines 생성 및 특수 처리
```sql
FOR line IN SELECT * FROM jsonb_array_elements(p_lines)
LOOP
  -- 5-1. cash 객체 처리
  IF line ? 'cash' THEN
    cash_location := (line->'cash'->>'cash_location_id')::UUID;
  END IF;

  -- 5-2. debt 객체 처리
  IF line ? 'debt' THEN
    -- debts_receivable 테이블에 채권/채무 생성
    INSERT INTO debts_receivable (...) VALUES (...);
    
    -- 내부 거래인 경우 미러 분개 생성
    IF _linked_company_id IS NOT NULL THEN
      PERFORM create_mirror_journal_for_counterparty(...);
    END IF;
  END IF;

  -- 5-3. journal_lines 생성
  INSERT INTO journal_lines (
    line_id, journal_id, account_id, description,
    debit, credit, store_id, created_at,
    counterparty_id, debt_id, cash_location_id
  ) VALUES (...);

  -- 5-4. fix_asset 객체 처리
  IF line ? 'fix_asset' THEN
    -- fixed_assets 테이블에 고정자산 생성
    INSERT INTO fixed_assets (...) VALUES (...);
    
    -- journal_lines의 fixed_asset_id 업데이트
    UPDATE journal_lines
    SET fixed_asset_id = new_asset_id
    WHERE line_id = _line_id;
  END IF;
END LOOP;
```

#### Step 6: journal_id 반환
```sql
RETURN new_journal_id;
```

**호출 예시**:
```sql
SELECT insert_journal_with_everything(
  1000000,                    -- p_base_amount
  'a-company-uuid'::UUID,     -- p_company_id
  'user-uuid'::UUID,          -- p_created_by
  '현금 매출',                -- p_description
  '2025-10-04'::TIMESTAMP,    -- p_entry_date
  '[
    {
      \"account_id\": \"cash-uuid\",
      \"debit\": \"1000000\",
      \"credit\": \"0\",
      \"description\": \"현금 수령\",
      \"cash\": {\"cash_location_id\": \"cashier-uuid\"}
    },
    {
      \"account_id\": \"sales-uuid\",
      \"debit\": \"0\",
      \"credit\": \"1000000\",
      \"description\": \"매출\"
    }
  ]'::JSONB,                  -- p_lines
  NULL,                       -- p_counterparty_id
  NULL,                       -- p_if_cash_location_id
  'store-uuid'                -- p_store_id
);
```

---

### 2. create_mirror_journal_for_counterparty

**목적**: 내부 거래 시 상대 회사의 미러 분개 자동 생성

**함수 시그니처**:
```sql
CREATE FUNCTION create_mirror_journal_for_counterparty(
  p_company_id UUID,              -- 원본 회사 ID
  p_store_id UUID,                -- 원본 매장 ID
  p_debt JSONB,                   -- debt 정보
  p_entry_date TIMESTAMP,         -- 분개 일자
  p_description TEXT,             -- 분개 설명
  p_created_by UUID,              -- 생성자 ID
  p_lines JSONB,                  -- 원본 분개 라인들
  p_if_cash_location_id UUID      -- 상대방 현금 위치 ID
) RETURNS VOID
```

**주요 로직**:

#### Step 1: 내부 거래 검증
```sql
-- linkedCounterparty_companyId가 있는지 확인
IF p_debt->>'linkedCounterparty_companyId' IS NULL THEN
  RETURN;  -- 외부 거래면 종료
END IF;

_linked_company_id := (p_debt->>'linkedCounterparty_companyId')::UUID;
_linked_company_store_id := (p_debt->>'linkedCounterparty_store_id')::UUID;
```

#### Step 2: 원본 차변/대변 추출
```sql
-- debt 라인의 debit/credit
SELECT 
  COALESCE((elem->>'debit')::NUMERIC, 0),
  COALESCE((elem->>'credit')::NUMERIC, 0)
INTO 
  _original_debt_debit,
  _original_debt_credit
FROM jsonb_array_elements(p_lines) elem
WHERE elem ? 'debt'
LIMIT 1;

-- cash 라인의 debit/credit
SELECT 
  COALESCE((elem->>'debit')::NUMERIC, 0),
  COALESCE((elem->>'credit')::NUMERIC, 0)
INTO 
  _original_cash_debit,
  _original_cash_credit
FROM jsonb_array_elements(p_lines) elem
WHERE NOT (elem ? 'debt')
LIMIT 1;
```

#### Step 3: 미러 차변/대변 계산 (완전 반전!)
```sql
_mirror_debt_debit := _original_debt_credit;   -- 반전!
_mirror_debt_credit := _original_debt_debit;   -- 반전!
_mirror_cash_debit := _original_cash_credit;   -- 반전!
_mirror_cash_credit := _original_cash_debit;   -- 반전!
```

**예시**:
```
A회사 원본:
  debt: debit=1000000, credit=0
  cash: debit=0, credit=1000000

B회사 미러:
  debt: debit=0, credit=1000000  ← 완전 반대!
  cash: debit=1000000, credit=0  ← 완전 반대!
```

#### Step 4: direction 반전
```sql
IF _original_direction = 'payable' THEN
  _reverse_direction := 'receivable';
ELSIF _original_direction = 'receivable' THEN
  _reverse_direction := 'payable';
END IF;
```

#### Step 5: 상대방 counterparty_id 찾기
```sql
-- B회사의 counterparties 테이블에서 A회사를 참조하는 레코드 찾기
SELECT c.counterparty_id INTO _mirror_counterparty_id
FROM counterparties c
WHERE c.company_id = _linked_company_id        -- B회사
  AND c.linked_company_id = p_company_id       -- A회사
LIMIT 1;
```

#### Step 6: 계정과목 매핑
```sql
-- account_mappings 테이블에서 매핑된 계정과목 찾기
SELECT a.linked_account_id INTO _mirror_account_id
FROM account_mappings a
WHERE a.my_company_id = p_company_id           -- A회사
  AND a.counterparty_id = (p_debt->>'counterparty_id')::UUID  -- B회사
  AND a.my_account_id = _original_account_id   -- 외상매출금
LIMIT 1;
```

**예시**:
```
account_mappings 테이블:
  my_company_id: A회사
  my_account_id: 외상매출금 UUID
  counterparty_id: B회사
  linked_account_id: 외상매입금 UUID  ← 이걸 찾음!

결과:
  A회사: account_id = 외상매출금
  B회사: account_id = 외상매입금 (자동 매핑)
```

#### Step 7: 미러 journal_entries 생성
```sql
INSERT INTO journal_entries (
  journal_id, company_id, store_id, entry_date,
  period_id, currency_id, exchange_rate, base_amount,
  description, counterparty_id, created_by, created_at,
  is_auto_created  -- TRUE!
) VALUES (
  new_mirror_journal_id,
  _linked_company_id,  -- B회사
  _linked_company_store_id,
  p_entry_date,
  _period_id,
  _currency_id,
  1.0,
  _amount,
  p_description || ' [Mirror]',
  _mirror_counterparty_id,
  p_created_by,
  p_entry_date,
  TRUE  -- 미러 분개 표시
);
```

#### Step 8: 미러 debts_receivable 생성
```sql
INSERT INTO debts_receivable (
  debt_id, company_id, store_id, counterparty_id,
  direction,  -- 반전된 direction!
  category, account_id, related_journal_id,
  original_amount, remaining_amount,
  interest_rate, interest_account_id, interest_due_day,
  issue_date, due_date, status, description,
  linked_company_id, linked_company_store_id,
  is_active, created_at
) VALUES (
  new_mirror_debt_id,
  _linked_company_id,  -- B회사
  _linked_company_store_id,
  _mirror_counterparty_id,
  _reverse_direction,  -- receivable ↔ payable
  p_debt->>'category',
  _mirror_account_id,  -- 매핑된 계정과목
  new_mirror_journal_id,
  _amount,
  _amount,
  (p_debt->>'interest_rate')::NUMERIC,
  NULLIF(p_debt->>'interest_account_id', '')::UUID,
  (p_debt->>'interest_due_day')::INT,
  (p_debt->>'issue_date')::DATE,
  (p_debt->>'due_date')::DATE,
  'unpaid',
  p_debt->>'description',
  p_company_id,  -- A회사
  p_store_id,
  TRUE,
  p_entry_date
);
```

#### Step 9: 미러 journal_lines 생성 (2개)
```sql
-- Line 1: Debt 계정
INSERT INTO journal_lines (
  line_id, journal_id, account_id, description,
  debit, credit, store_id, created_at,
  counterparty_id, debt_id
) VALUES (
  new_mirror_line1_id,
  new_mirror_journal_id,
  _mirror_account_id,  -- 매핑된 계정과목
  p_debt->>'description',
  _mirror_debt_debit,   -- 반전된 차변
  _mirror_debt_credit,  -- 반전된 대변
  _linked_company_store_id,
  p_entry_date,
  _mirror_counterparty_id,
  new_mirror_debt_id
);

-- Line 2: Cash 계정
INSERT INTO journal_lines (
  line_id, journal_id, account_id, description,
  debit, credit, store_id, created_at,
  cash_location_id  -- p_if_cash_location_id 사용!
) VALUES (
  new_mirror_line2_id,
  new_mirror_journal_id,
  _balancing_account_id,  -- 원본의 cash 계정과목
  p_debt->>'description',
  _mirror_cash_debit,   -- 반전된 차변
  _mirror_cash_credit,  -- 반전된 대변
  _linked_company_store_id,
  p_entry_date,
  p_if_cash_location_id  -- 상대방 현금 위치!
);
```

---

## 데이터 흐름

### 1. 템플릿 사용 전체 흐름

```
┌─────────────────────────────────────────────────────────────┐
│ 1. 사용자가 템플릿 선택                                     │
│    - UI에서 transaction_templates 조회                      │
│    - template.data (JSONB 배열) 가져오기                    │
└─────────────────────────────────────────────────────────────┘
                            ↓
┌─────────────────────────────────────────────────────────────┐
│ 2. 사용자가 실제 금액 입력                                  │
│    - template.data[0].debit = 사용자 입력값                 │
│    - template.data[1].credit = 사용자 입력값                │
│    - 기타 필요한 정보 입력 (날짜, 설명 등)                  │
└─────────────────────────────────────────────────────────────┘
                            ↓
┌─────────────────────────────────────────────────────────────┐
│ 3. insert_journal_with_everything RPC 호출                  │
│    - p_lines = 수정된 template.data                         │
│    - 기타 파라미터 전달                                      │
└─────────────────────────────────────────────────────────────┘
                            ↓
┌─────────────────────────────────────────────────────────────┐
│ 4. RPC 내부 처리                                             │
│    4-1. period_id 자동 조회 (회계기간)                      │
│    4-2. currency_id 자동 조회 (통화)                        │
│    4-3. 차대 균형 검증                                       │
│    4-4. journal_entries 생성                                 │
│    4-5. journal_lines 생성 (반복)                           │
│    4-6. debt 객체 있으면 → debts_receivable 생성            │
│    4-7. fix_asset 객체 있으면 → fixed_assets 생성           │
│    4-8. linked_company_id 있으면 → 미러 분개 생성           │
└─────────────────────────────────────────────────────────────┘
                            ↓
┌─────────────────────────────────────────────────────────────┐
│ 5. 결과 반환                                                 │
│    - journal_id (UUID) 반환                                  │
│    - 프론트엔드에서 성공 메시지 표시                         │
└─────────────────────────────────────────────────────────────┘
```

---

### 2. 내부 거래 미러 분개 흐름

```
┌─────────────────────────────────────────────────────────────┐
│ A회사가 B회사에 외상 판매 (내부 거래)                       │
└─────────────────────────────────────────────────────────────┘
                            ↓
┌─────────────────────────────────────────────────────────────┐
│ 1. A회사 분개 생성                                           │
│    - insert_journal_with_everything 호출                     │
│    - p_lines에 debt 객체 포함                                │
│    - debt.linkedCounterparty_companyId = B회사 UUID         │
└─────────────────────────────────────────────────────────────┘
                            ↓
┌─────────────────────────────────────────────────────────────┐
│ 2. RPC가 linked_company_id 확인                              │
│    - counterparties 테이블에서 조회                          │
│    - linked_company_id가 있으면 내부 거래로 판단            │
└─────────────────────────────────────────────────────────────┘
                            ↓
┌─────────────────────────────────────────────────────────────┐
│ 3. create_mirror_journal_for_counterparty 호출               │
│    - 자동으로 B회사 미러 분개 생성                           │
└─────────────────────────────────────────────────────────────┘
                            ↓
┌─────────────────────────────────────────────────────────────┐
│ 4. 미러 분개 생성 과정                                       │
│    4-1. 차변/대변 완전 반전                                  │
│    4-2. direction 반전 (receivable ↔ payable)               │
│    4-3. counterparty_id 찾기 (B회사 입장의 A회사)           │
│    4-4. account_mappings에서 계정과목 매핑                   │
│    4-5. B회사 journal_entries 생성 (is_auto_created=TRUE)   │
│    4-6. B회사 debts_receivable 생성                          │
│    4-7. B회사 journal_lines 생성 (2개)                       │
└─────────────────────────────────────────────────────────────┘
                            ↓
┌─────────────────────────────────────────────────────────────┐
│ 5. 결과                                                      │
│    - A회사 장부: 외상매출금 증가                             │
│    - B회사 장부: 외상매입금 증가 (자동)                      │
│    - 데이터 무결성 유지!                                     │
└─────────────────────────────────────────────────────────────┘
```

---

## 실제 사용 예시

### 예시 1: 현금 매출

**시나리오**: 현금으로 100만원 매출

**템플릿 데이터**:
```json
{
  \"template_id\": \"cash-sales-template-uuid\",
  \"name\": \"현금 매출\",
  \"data\": [
    {
      \"account_id\": \"cash-account-uuid\",
      \"debit\": \"0\",
      \"credit\": \"0\",
      \"description\": \"현금 수령\",
      \"cash\": {
        \"cash_location_id\": \"cashier-uuid\"
      }
    },
    {
      \"account_id\": \"sales-revenue-uuid\",
      \"debit\": \"0\",
      \"credit\": \"0\",
      \"description\": \"매출\"
    }
  ]
}
```

**사용자 입력 후**:

**JavaScript**:
```javascript
// UI에서 금액 입력
template.data[0].debit = 1000000;
template.data[1].credit = 1000000;

// RPC 호출
const journalId = await supabase.rpc('insert_journal_with_everything', {
  p_base_amount: 1000000,
  p_company_id: 'my-company-uuid',
  p_created_by: 'user-uuid',
  p_description: '오늘 현금 매출',
  p_entry_date: '2025-10-04',
  p_lines: template.data,
  p_counterparty_id: null,
  p_if_cash_location_id: null,
  p_store_id: 'store-uuid'
});
```

**Dart**:
```dart
// 템플릿 데이터 복사 및 금액 수정
final lines = List<Map<String, dynamic>>.from(
  (template['data'] as List).map((item) => Map<String, dynamic>.from(item))
);
lines[0]['debit'] = '1000000';
lines[1]['credit'] = '1000000';

// RPC 호출
final journalId = await supabase.rpc(
  'insert_journal_with_everything',
  params: {
    'p_base_amount': 1000000,
    'p_company_id': 'my-company-uuid',
    'p_created_by': 'user-uuid',
    'p_description': '오늘 현금 매출',
    'p_entry_date': DateTime.now().toIso8601String(),
    'p_lines': lines,
    'p_counterparty_id': null,
    'p_if_cash_location_id': null,
    'p_store_id': 'store-uuid'
  },
);
```

**결과**:
- `journal_entries` 1개 생성
- `journal_lines` 2개 생성:
  - Line 1: Cash (차변) +1,000,000
  - Line 2: Sales Revenue (대변) +1,000,000

---

### 예시 2: 외상 매출 (외부 거래처)

**시나리오**: 삼성전자에 300만원 외상 판매

**템플릿 데이터**:
```json
{
  \"template_id\": \"credit-sales-template-uuid\",
  \"name\": \"외상 매출\",
  \"data\": [
    {
      \"account_id\": \"accounts-receivable-uuid\",
      \"debit\": \"0\",
      \"credit\": \"0\",
      \"description\": \"외상 판매\",
      \"debt\": {
        \"counterparty_id\": \"samsung-uuid\",
        \"direction\": \"receivable\",
        \"category\": \"sales\",
        \"due_date\": \"2025-12-31\"
      }
    },
    {
      \"account_id\": \"sales-revenue-uuid\",
      \"debit\": \"0\",
      \"credit\": \"0\",
      \"description\": \"매출\"
    }
  ]
}
```

**RPC 호출**:

**JavaScript**:
```javascript
const journalId = await supabase.rpc('insert_journal_with_everything', {
  p_base_amount: 3000000,
  p_company_id: 'my-company-uuid',
  p_created_by: 'user-uuid',
  p_description: '삼성전자 외상 판매',
  p_entry_date: '2025-10-04',
  p_lines: [
    {
      account_id: 'accounts-receivable-uuid',
      debit: 3000000,
      credit: 0,
      description: '외상 판매',
      debt: {
        counterparty_id: 'samsung-uuid',
        direction: 'receivable',
        category: 'sales',
        due_date: '2025-12-31'
      }
    },
    {
      account_id: 'sales-revenue-uuid',
      debit: 0,
      credit: 3000000,
      description: '매출'
    }
  ],
  p_counterparty_id: 'samsung-uuid',
  p_if_cash_location_id: null,
  p_store_id: 'store-uuid'
});
```

**Dart**:
```dart
final journalId = await supabase.rpc(
  'insert_journal_with_everything',
  params: {
    'p_base_amount': 3000000,
    'p_company_id': 'my-company-uuid',
    'p_created_by': 'user-uuid',
    'p_description': '삼성전자 외상 판매',
    'p_entry_date': '2025-10-04',
    'p_lines': [
      {
        'account_id': 'accounts-receivable-uuid',
        'debit': '3000000',
        'credit': '0',
        'description': '외상 판매',
        'debt': {
          'counterparty_id': 'samsung-uuid',
          'direction': 'receivable',
          'category': 'sales',
          'due_date': '2025-12-31'
        }
      },
      {
        'account_id': 'sales-revenue-uuid',
        'debit': '0',
        'credit': '3000000',
        'description': '매출'
      }
    ],
    'p_counterparty_id': 'samsung-uuid',
    'p_if_cash_location_id': null,
    'p_store_id': 'store-uuid'
  },
);
```

**결과**:
- `journal_entries` 1개 생성
- `journal_lines` 2개 생성
- `debts_receivable` 1개 생성:
  - direction: 'receivable'
  - original_amount: 3,000,000
  - remaining_amount: 3,000,000
  - status: 'unpaid'
- **미러 분개 없음** (외부 거래처이므로)

---

### 예시 3: 내부 회사 간 외상 거래 (미러 분개 생성)

**시나리오**: 
- A회사가 B회사에 500만원 외상 판매
- 두 회사 모두 내가 소유 (내부 거래)

**전제 조건**:
```sql
-- A회사의 counterparties 테이블
{
  counterparty_id: \"b-company-as-counterparty-uuid\",
  counterparty_name: \"우리 B지점\",
  company_id: \"a-company-uuid\",
  linked_company_id: \"b-company-uuid\"  ← 내부 회사!
}

-- B회사의 counterparties 테이블
{
  counterparty_id: \"a-company-as-counterparty-uuid\",
  counterparty_name: \"우리 A지점\",
  company_id: \"b-company-uuid\",
  linked_company_id: \"a-company-uuid\"  ← 내부 회사!
}

-- account_mappings 테이블
{
  my_company_id: \"a-company-uuid\",
  my_account_id: \"accounts-receivable-uuid\",  -- A회사 외상매출금
  counterparty_id: \"b-company-as-counterparty-uuid\",
  linked_account_id: \"accounts-payable-uuid\"  -- B회사 외상매입금
}
```

**A회사 RPC 호출**:

**JavaScript**:
```javascript
const journalId = await supabase.rpc('insert_journal_with_everything', {
  p_base_amount: 5000000,
  p_company_id: 'a-company-uuid',
  p_created_by: 'user-uuid',
  p_description: 'B지점에 상품 외상 판매',
  p_entry_date: '2025-10-04',
  p_lines: [
    {
      account_id: 'accounts-receivable-uuid',
      debit: 5000000,
      credit: 0,
      description: 'B지점 외상 판매',
      debt: {
        counterparty_id: 'b-company-as-counterparty-uuid',
        direction: 'receivable',
        category: 'sales',
        linkedCounterparty_companyId: 'b-company-uuid',  // ← 핵심!
        linkedCounterparty_store_id: 'b-store-uuid',
        due_date: '2025-12-31'
      }
    },
    {
      account_id: 'sales-revenue-uuid',
      debit: 0,
      credit: 5000000,
      description: '매출'
    }
  ],
  p_counterparty_id: 'b-company-as-counterparty-uuid',
  p_if_cash_location_id: null,
  p_store_id: 'a-store-uuid'
});
```

**Dart**:
```dart
final journalId = await supabase.rpc(
  'insert_journal_with_everything',
  params: {
    'p_base_amount': 5000000,
    'p_company_id': 'a-company-uuid',
    'p_created_by': 'user-uuid',
    'p_description': 'B지점에 상품 외상 판매',
    'p_entry_date': '2025-10-04',
    'p_lines': [
      {
        'account_id': 'accounts-receivable-uuid',
        'debit': '5000000',
        'credit': '0',
        'description': 'B지점 외상 판매',
        'debt': {
          'counterparty_id': 'b-company-as-counterparty-uuid',
          'direction': 'receivable',
          'category': 'sales',
          'linkedCounterparty_companyId': 'b-company-uuid',  // ← 핵심!
          'linkedCounterparty_store_id': 'b-store-uuid',
          'due_date': '2025-12-31'
        }
      },
      {
        'account_id': 'sales-revenue-uuid',
        'debit': '0',
        'credit': '5000000',
        'description': '매출'
      }
    ],
    'p_counterparty_id': 'b-company-as-counterparty-uuid',
    'p_if_cash_location_id': null,
    'p_store_id': 'a-store-uuid'
  },
);
```

**자동 생성되는 B회사 미러 분개**:
```javascript
// RPC가 자동으로 생성!
{
  company_id: 'b-company-uuid',
  description: 'B지점에 상품 외상 판매 [Mirror]',
  counterparty_id: 'a-company-as-counterparty-uuid',
  is_auto_created: true,  // ← 미러 분개 표시
  lines: [
    {
      account_id: 'accounts-payable-uuid',  // ← 매핑됨!
      debit: 0,          // ← 반전!
      credit: 5000000,   // ← 반전!
      description: 'B지점 외상 판매',
      debt: {
        counterparty_id: 'a-company-as-counterparty-uuid',
        direction: 'payable',  // ← 반전!
        category: 'sales',
        linkedCounterparty_companyId: 'a-company-uuid',
        linkedCounterparty_store_id: 'a-store-uuid'
      }
    },
    {
      account_id: 'purchases-uuid',  // ← 매핑됨!
      debit: 5000000,    // ← 반전!
      credit: 0,         // ← 반전!
      description: '매출'
    }
  ]
}
```

**최종 결과**:
- **A회사 장부**:
  - journal_entries 1개
  - journal_lines 2개
  - debts_receivable 1개 (receivable, +5,000,000)
  
- **B회사 장부 (자동 생성)**:
  - journal_entries 1개 (is_auto_created=TRUE)
  - journal_lines 2개
  - debts_receivable 1개 (payable, +5,000,000)

- **데이터 무결성**: ✅ 양쪽 장부 완벽히 일치!

---

### 예시 4: 내부 회사 간 현금 이동

**시나리오**: A회사 금고 → B회사 금고로 200만원 이동

**A회사 RPC 호출**:

**JavaScript**:
```javascript
const journalId = await supabase.rpc('insert_journal_with_everything', {
  p_base_amount: 2000000,
  p_company_id: 'a-company-uuid',
  p_created_by: 'user-uuid',
  p_description: 'B지점으로 현금 이동',
  p_entry_date: '2025-10-04',
  p_lines: [
    {
      account_id: 'accounts-receivable-uuid',
      debit: 2000000,
      credit: 0,
      description: 'B지점으로 현금 이동',
      debt: {
        counterparty_id: 'b-company-as-counterparty-uuid',
        direction: 'receivable',
        category: 'transfer',
        linkedCounterparty_companyId: 'b-company-uuid',
        linkedCounterparty_store_id: 'b-store-uuid'
      }
    },
    {
      account_id: 'cash-uuid',
      debit: 0,
      credit: 2000000,
      description: 'A금고 출금',
      cash: {
        cash_location_id: 'a-vault-uuid'  // A회사 금고
      }
    }
  ],
  p_counterparty_id: 'b-company-as-counterparty-uuid',
  p_if_cash_location_id: 'b-vault-uuid',  // ← B회사 금고!
  p_store_id: 'a-store-uuid'
});
```

**Dart**:
```dart
final journalId = await supabase.rpc(
  'insert_journal_with_everything',
  params: {
    'p_base_amount': 2000000,
    'p_company_id': 'a-company-uuid',
    'p_created_by': 'user-uuid',
    'p_description': 'B지점으로 현금 이동',
    'p_entry_date': '2025-10-04',
    'p_lines': [
      {
        'account_id': 'accounts-receivable-uuid',
        'debit': '2000000',
        'credit': '0',
        'description': 'B지점으로 현금 이동',
        'debt': {
          'counterparty_id': 'b-company-as-counterparty-uuid',
          'direction': 'receivable',
          'category': 'transfer',
          'linkedCounterparty_companyId': 'b-company-uuid',
          'linkedCounterparty_store_id': 'b-store-uuid'
        }
      },
      {
        'account_id': 'cash-uuid',
        'debit': '0',
        'credit': '2000000',
        'description': 'A금고 출금',
        'cash': {
          'cash_location_id': 'a-vault-uuid'  // A회사 금고
        }
      }
    ],
    'p_counterparty_id': 'b-company-as-counterparty-uuid',
    'p_if_cash_location_id': 'b-vault-uuid',  // ← B회사 금고!
    'p_store_id': 'a-store-uuid'
  },
);
```

**자동 생성되는 B회사 미러 분개**:
```javascript
{
  company_id: 'b-company-uuid',
  lines: [
    {
      account_id: 'cash-uuid',
      debit: 2000000,    // ← 반전!
      credit: 0,
      description: 'A금고 출금',
      cash_location_id: 'b-vault-uuid'  // ← p_if_cash_location_id 사용!
    },
    {
      account_id: 'accounts-payable-uuid',
      debit: 0,
      credit: 2000000,
      description: 'B지점으로 현금 이동'
    }
  ]
}
```

**핵심 포인트**:
- A회사: `cash_location_id = \"a-vault-uuid\"` (내 금고)
- B회사: `cash_location_id = \"b-vault-uuid\"` (p_if_cash_location_id)
- 양쪽 금고 잔액 자동 업데이트!

---

## 내부 거래 미러 분개

### 1. 미러 분개가 필요한 이유

**문제 상황 (미러 분개 없이)**:
```
A회사 장부: \"B회사에 500만원 송금\" ✅
B회사 장부: (기록 없음) ❌
→ 데이터 불일치! B회사 입장에서 500만원이 어디서 왔는지 모름
```

**해결 (미러 분개 자동 생성)**:
```
A회사 장부: \"B회사에 500만원 송금\" ✅
B회사 장부: \"A회사로부터 500만원 수령\" ✅ (자동 생성)
→ 데이터 일치! 양쪽 장부 모두 정확함
```

---

### 2. 내부 거래 vs 외부 거래

| 항목 | 내부 거래 | 외부 거래 |
|------|-----------|-----------|
| **counterparty_id** | 있음 | 있음 |
| **linked_company_id** | 있음 (companies.company_id) | NULL |
| **미러 분개 생성** | ✅ 자동 생성 | ❌ 생성 안함 |
| **cash_location_id** | 2개 필요 (양쪽 회사) | 1개만 (내 회사만) |
| **데이터 무결성** | 양쪽 장부 동기화 | 단방향 기록만 |

---

### 3. 미러 분개 자동 반전 규칙

#### 차변/대변 완전 반전
```
A회사 원본:
  Line 1: debit=1000000, credit=0
  Line 2: debit=0, credit=1000000

B회사 미러:
  Line 1: debit=0, credit=1000000  ← 완전 반대!
  Line 2: debit=1000000, credit=0  ← 완전 반대!
```

#### direction 자동 반전
```
A회사: direction = \"receivable\" (받을돈)
B회사: direction = \"payable\"    (줄돈)
```

#### 계정과목 자동 매핑
```
A회사: account_id = 외상매출금 UUID
B회사: account_id = 외상매입금 UUID (account_mappings에서 자동 매핑)
```

#### cash_location_id 자동 할당
```
A회사 입력:
  - p_if_cash_location_id: \"b-vault-uuid\" (상대방 금고)
  - p_lines[i].cash.cash_location_id: \"a-vault-uuid\" (내 금고)

B회사 미러 분개 (자동):
  - cash_location_id: \"b-vault-uuid\" (p_if_cash_location_id 사용)
```

---

### 4. account_mappings 설정 방법

내부 거래가 제대로 작동하려면 `account_mappings` 테이블에 매핑 정보가 있어야 합니다.

**예시: A회사 ↔ B회사 외상 거래 매핑**:
```sql
-- A회사 입장
INSERT INTO account_mappings (
  my_company_id,
  my_account_id,
  counterparty_id,
  linked_account_id
) VALUES (
  'a-company-uuid',
  'a-accounts-receivable-uuid',  -- A회사 외상매출금
  'b-company-as-counterparty-uuid',
  'b-accounts-payable-uuid'      -- B회사 외상매입금
);

-- B회사 입장 (역방향)
INSERT INTO account_mappings (
  my_company_id,
  my_account_id,
  counterparty_id,
  linked_account_id
) VALUES (
  'b-company-uuid',
  'b-accounts-payable-uuid',     -- B회사 외상매입금
  'a-company-as-counterparty-uuid',
  'a-accounts-receivable-uuid'   -- A회사 외상매출금
);
```

**조회 방법**:
```sql
SELECT 
  c1.company_name as my_company,
  a1.account_name as my_account,
  c2.counterparty_name as counterparty,
  a2.account_name as linked_account
FROM account_mappings am
JOIN companies c1 ON am.my_company_id = c1.company_id
JOIN accounts a1 ON am.my_account_id = a1.account_id
JOIN counterparties c2 ON am.counterparty_id = c2.counterparty_id
JOIN accounts a2 ON am.linked_account_id = a2.account_id
WHERE am.my_company_id = 'your-company-uuid';
```

---

## 중요 개념 정리

### 1. 템플릿 사용 워크플로우

```
1. 템플릿 조회
   ↓
2. 금액 입력 (debit/credit 업데이트)
   ↓
3. RPC 호출 (insert_journal_with_everything)
   ↓
4. 분개 생성
   ↓
5. 미러 분개 자동 생성 (내부 거래인 경우)
```

---

### 2. 차대 균형 검증

모든 분개는 **차변 합계 = 대변 합계** 필수!

```javascript
// ✅ 올바른 분개
{
  lines: [
    {debit: 1000000, credit: 0},      // 차변
    {debit: 0, credit: 1000000}       // 대변
  ]
  // 차변 합계: 1000000
  // 대변 합계: 1000000
  // ✅ 균형!
}

// ❌ 잘못된 분개
{
  lines: [
    {debit: 1000000, credit: 0},
    {debit: 0, credit: 500000}
  ]
  // 차변 합계: 1000000
  // 대변 합계: 500000
  // ❌ 불균형! RPC 에러 발생
}
```

---

### 3. p_if_cash_location_id 사용 시기

| 상황 | p_if_cash_location_id | 설명 |
|------|----------------------|------|
| 외부 거래 | NULL | 상대방 현금 위치 불필요 |
| 내부 거래 (현금 없음) | NULL | 현금 이동 없으면 불필요 |
| 내부 거래 (현금 이동) | 상대방 금고 UUID | 필수! |

---

### 4. debt 객체 필수 필드

```json
{
  \"debt\": {
    \"counterparty_id\": \"uuid\",           // ✅ 필수
    \"direction\": \"receivable|payable\",   // ✅ 필수
    \"category\": \"sales|purchase|loan\",   // ✅ 필수
    \"due_date\": \"2025-12-31\",            // ❌ 선택
    \"interest_rate\": \"5.0\",              // ❌ 선택
    \"linkedCounterparty_companyId\": \"uuid\"  // ❌ 선택 (내부 거래 시 필수)
  }
}
```

---

### 5. 미러 분개 확인 방법

**A회사에서 생성한 분개 조회**:
```sql
SELECT * FROM journal_entries
WHERE company_id = 'a-company-uuid'
  AND journal_id = 'your-journal-uuid';
-- is_auto_created = FALSE
```

**B회사에 자동 생성된 미러 분개 조회**:
```sql
SELECT * FROM journal_entries
WHERE company_id = 'b-company-uuid'
  AND is_auto_created = TRUE
  AND description LIKE '%[Mirror]%';
-- is_auto_created = TRUE ← 미러 분개 표시!
```

---

### 6. 디버깅 가이드

#### 문제: 미러 분개가 생성되지 않음

**체크리스트**:
1. `debt.linkedCounterparty_companyId` 존재하는지 확인
2. `counterparties` 테이블에 `linked_company_id` 있는지 확인
3. `account_mappings` 테이블에 매핑 정보 있는지 확인
4. 상대방 회사의 `counterparties`에 역방향 레코드 있는지 확인

**조회 쿼리**:
```sql
-- 1. counterparty 확인
SELECT counterparty_id, counterparty_name, linked_company_id
FROM counterparties
WHERE counterparty_id = 'b-company-as-counterparty-uuid';

-- 2. account_mappings 확인
SELECT * FROM account_mappings
WHERE my_company_id = 'a-company-uuid'
  AND counterparty_id = 'b-company-as-counterparty-uuid';

-- 3. 역방향 counterparty 확인
SELECT counterparty_id, counterparty_name, linked_company_id
FROM counterparties
WHERE company_id = 'b-company-uuid'
  AND linked_company_id = 'a-company-uuid';
```

---

#### 문제: 차대 균형 에러

**에러 메시지**:
```
차변과 대변의 합계가 일치하지 않습니다. 차변: 1000000, 대변: 500000
```

**해결 방법**:
```javascript
// 차변 합계 계산
const totalDebit = lines.reduce((sum, line) => 
  sum + parseFloat(line.debit || 0), 0
);

// 대변 합계 계산
const totalCredit = lines.reduce((sum, line) => 
  sum + parseFloat(line.credit || 0), 0
);

// 검증
if (totalDebit !== totalCredit) {
  alert('차변과 대변이 일치하지 않습니다!');
  return;
}
```

---

#### 문제: period_id가 NULL

**원인**: 회계기간이 설정되지 않음

**해결 방법**:
```sql
-- 회계기간 생성
INSERT INTO fiscal_periods (
  period_id, fiscal_year_id, period_name,
  start_date, end_date
) VALUES (
  gen_random_uuid(),
  'fiscal-year-uuid',
  '2025년 1월',
  '2025-01-01',
  '2025-01-31'
);
```

---

### 7. 권한 시스템

**템플릿 권한 체크**:
```
transaction_templates.permission = feature_id
                    ↓
        features (feature_id)
                    ↓
        role_permissions (feature_id, role_id)
                    ↓
        user_roles (role_id, user_id)
                    ↓
        사용자가 권한 있으면 템플릿 사용 가능
```

**조회 예시**:
```sql
-- 사용자가 사용 가능한 템플릿 조회
SELECT t.*
FROM transaction_templates t
LEFT JOIN features f ON t.permission = f.feature_id::VARCHAR
LEFT JOIN role_permissions rp ON f.feature_id = rp.feature_id
LEFT JOIN user_roles ur ON rp.role_id = ur.role_id
WHERE t.company_id = 'your-company-uuid'
  AND t.is_active = true
  AND (
    t.permission IS NULL  -- 권한 없는 템플릿
    OR ur.user_id = 'your-user-uuid'  -- 권한 있는 템플릿
  );
```

---

### 8. visibility_level

| Level | 설명 | 누가 볼 수 있나? |
|-------|------|------------------|
| `public` | 공개 템플릿 | 회사 내 모든 사용자 |
| `private` | 비공개 템플릿 | 생성자만 |

---

## AI를 위한 빠른 시작 가이드

### Supabase 접근이 가능한 AI가 이 시스템을 이해하는 순서:

1. **테이블 구조 확인**:
```sql
-- 핵심 테이블 조회
SELECT * FROM transaction_templates LIMIT 3;
SELECT * FROM journal_entries LIMIT 3;
SELECT * FROM journal_lines LIMIT 3;
SELECT * FROM debts_receivable LIMIT 3;
SELECT * FROM account_mappings LIMIT 3;
```

2. **RPC 함수 정의 확인**:
```sql
-- insert_journal_with_everything 함수 정의
SELECT pg_get_functiondef(oid)
FROM pg_proc
WHERE proname = 'insert_journal_with_everything';

-- create_mirror_journal_for_counterparty 함수 정의
SELECT pg_get_functiondef(oid)
FROM pg_proc
WHERE proname = 'create_mirror_journal_for_counterparty';
```

3. **실제 데이터 흐름 추적**:
```sql
-- 특정 분개와 연결된 모든 데이터 조회
SELECT 
  je.journal_id,
  je.description,
  je.is_auto_created,
  jl.account_id,
  jl.debit,
  jl.credit,
  a.account_name,
  d.direction,
  d.original_amount
FROM journal_entries je
LEFT JOIN journal_lines jl ON je.journal_id = jl.journal_id
LEFT JOIN accounts a ON jl.account_id = a.account_id
LEFT JOIN debts_receivable d ON jl.debt_id = d.debt_id
WHERE je.journal_id = 'your-journal-uuid';
```

4. **미러 분개 확인**:
```sql
-- 원본 분개와 미러 분개 함께 조회
WITH original AS (
  SELECT * FROM journal_entries 
  WHERE journal_id = 'original-journal-uuid'
)
SELECT 
  je.*,
  CASE WHEN je.is_auto_created THEN 'Mirror' ELSE 'Original' END as type
FROM journal_entries je
WHERE je.journal_id = (SELECT journal_id FROM original)
   OR (je.is_auto_created = TRUE 
       AND je.entry_date = (SELECT entry_date FROM original)
       AND je.description LIKE '%' || (SELECT description FROM original) || '%');
```

---

## 마치며

이 문서는 분개 시스템의 **완전한 가이드**입니다. 

**핵심 요약**:
1. 템플릿은 **구조만** 저장 (금액은 \"0\")
2. 사용 시 **금액 입력** 후 RPC 호출
3. 내부 거래 시 **미러 분개 자동 생성**
4. 차변/대변은 **자동 완전 반전**
5. 계정과목은 **account_mappings로 자동 매핑**

이 문서를 참고하면 처음 보는 AI도 시스템을 완벽히 이해하고 사용할 수 있습니다! 🎉
`
}
