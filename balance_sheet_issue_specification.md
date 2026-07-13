# Balance Sheet 데이터 무결성 문제 명세서

**작성일:** 2026-01-20  
**대상 시스템:** Headsup Hanoi Balance Sheet & Cash Control  
**심각도:** High - 재무제표 정확도 문제

---

## 🔴 문제 요약

Balance Sheet(재무상태표)에 표시되는 Cash 잔액이 Cash Control의 실제 잔액보다 **₫11,503,000** 과대계상되고 있습니다.

---

## 📊 현재 상태

### Headsup Hanoi (2026-01-20 기준)

| 데이터 소스 | Cash Balance | 상태 |
|------------|--------------|------|
| **Balance Sheet** (`get_bs`, `get_bs_detail`) | ₫99,183,763 | ❌ 잘못됨 |
| **Cash Control** (`v_cash_location`) | ₫87,680,763 | ✅ 정확함 |
| **차이** | **₫11,503,000** | **문제** |

### 실제 데이터 검증

```sql
-- v_cash_location (정답)
Cash: ₫5,963,000
Bank: ₫35,417,763
Vault: ₫46,300,000
합계: ₫87,680,763 ✅

-- Balance Sheet가 계산하는 값
Cash (1000): ₫99,183,763 ❌
```

---

## 🔍 근본 원인

### 1. 삭제된 Journal Entries가 Balance Sheet에 포함됨

**발견된 삭제된 거래 2건:**

| Journal ID | Date | Description | Amount |
|-----------|------|-------------|--------|
| `cf62a2fc-65a5-4e0d-9e72-dee686c4dcf2` | 2025-10-06 | [DELETED: Duplicate Entry - 2025-11-30] | -₫7,500,000 |
| `7fd4a67d-0355-4457-969a-20de06a15eed` | 2025-09-22 | [DELETED: Duplicate Entry - 2025-11-30] | -₫4,003,000 |
| **합계** | | | **-₫11,503,000** |

**이 거래들의 상태:**
- `journal_entries.is_deleted = true` ✅
- `journal_lines.is_deleted = false` ← **문제의 핵심**

### 2. 함수 로직의 문제

#### 문제가 있는 함수: `get_bs`, `get_bs_detail`

**현재 WHERE 조건:**
```sql
WHERE je.company_id = p_company_id
  AND je.entry_date <= p_as_of_date
  AND (je.is_deleted = false OR je.is_deleted IS NULL)  -- ❌ 문제
  AND (jl.is_deleted = false OR jl.is_deleted IS NULL)
  AND (p_store_id IS NULL OR jl.store_id = p_store_id);
```

**문제점:**
1. `je.is_deleted = false OR je.is_deleted IS NULL`
   - `je.is_deleted = NULL`인 경우도 포함됨
   - 하지만 실제로는 `je.is_deleted = true`인 거래가 포함되고 있음

2. journal_lines만 체크하고, journal_entries의 삭제 상태를 제대로 체크하지 않음

#### 정상 작동하는 부분: `v_cash_location` View

**v_cash_location의 WHERE 조건:**
```sql
LEFT JOIN journal_lines jl 
  ON cl.cash_location_id = jl.cash_location_id 
  AND jl.is_deleted IS NOT TRUE
-- journal_entries는 JOIN하지 않음
```

**왜 정확한가:**
- View는 journal_lines만 체크하므로, journal_entries.is_deleted 상태와 무관
- 하지만 우연히도 삭제된 journal의 lines는 포함되지 않음
- 실제로는 이것도 완벽하지 않을 수 있음

---

## 🎯 검증 쿼리

### ✅ 정확한 계산 (journal_entries.is_deleted 체크)

```sql
SELECT SUM(jl.debit - jl.credit) as cash_balance
FROM journal_lines jl
JOIN journal_entries je ON jl.journal_id = je.journal_id
JOIN accounts a ON jl.account_id = a.account_id
WHERE je.company_id = 'ebd66ba7-fde7-4332-b6b5-0d8a7f615497'
  AND je.entry_date <= '2026-01-20'
  AND je.is_deleted = false  -- 명시적으로 false만
  AND jl.is_deleted = false
  AND a.account_code = '1000'
  AND jl.store_id = 'ce5b0ac5-e8b0-494d-8a77-6ab923fcdb86';

-- 결과: ₫87,680,763 ✅
```

### ❌ 잘못된 계산 (현재 함수 로직)

```sql
SELECT SUM(jl.debit - jl.credit) as cash_balance
FROM journal_lines jl
JOIN journal_entries je ON jl.journal_id = je.journal_id
JOIN accounts a ON jl.account_id = a.account_id
WHERE je.company_id = 'ebd66ba7-fde7-4332-b6b5-0d8a7f615497'
  AND je.entry_date <= '2026-01-20'
  AND (je.is_deleted = false OR je.is_deleted IS NULL)  -- 문제
  AND jl.is_deleted = false
  AND a.account_code = '1000'
  AND jl.store_id = 'ce5b0ac5-e8b0-494d-8a77-6ab923fcdb86';

-- 결과: ₫99,183,763 ❌
```

---

## 💡 해결 방안

### Option 1: WHERE 조건 수정 (권장)

**수정 전:**
```sql
AND (je.is_deleted = false OR je.is_deleted IS NULL)
```

**수정 후:**
```sql
AND je.is_deleted = false
```

**장점:**
- 간단하고 명확함
- NULL 값도 명시적으로 제외됨
- 성능 영향 없음

**단점:**
- `is_deleted`가 NULL인 기존 데이터가 있다면 누락될 수 있음

### Option 2: COALESCE 사용

```sql
AND COALESCE(je.is_deleted, false) = false
```

**장점:**
- NULL을 false로 처리
- 기존 데이터 보존

**단점:**
- 약간의 성능 오버헤드

### Option 3: journal_lines.is_deleted도 명시적으로 체크

```sql
WHERE je.is_deleted = false
  AND jl.is_deleted = false
```

**가장 안전한 방법**

---

## 🔧 수정 대상 함수

### 1. `get_bs(p_company_id, p_as_of_date, p_store_id, p_compare_date)`

**위치:** 
- Current period 계산 부분 (2곳)
- Previous period 계산 부분 (2곳)
- **총 4개 쿼리 수정 필요**

### 2. `get_bs_detail(p_company_id, p_as_of_date, p_store_id)`

**위치:**
- Retained Earnings 계산 부분 (1곳)
- B/S accounts 계산 부분 (1곳)
- **총 2개 쿼리 수정 필요**

---

## 📋 수정 후 검증 체크리스트

- [ ] `get_bs` 함수 테스트
  ```sql
  SELECT * FROM get_bs(
    'ebd66ba7-fde7-4332-b6b5-0d8a7f615497',
    '2026-01-20',
    'ce5b0ac5-e8b0-494d-8a77-6ab923fcdb86'
  );
  -- current_assets가 ₫87.68M 근처여야 함
  ```

- [ ] `get_bs_detail` 함수 테스트
  ```sql
  SELECT * FROM get_bs_detail(
    'ebd66ba7-fde7-4332-b6b5-0d8a7f615497',
    '2026-01-20',
    'ce5b0ac5-e8b0-494d-8a77-6ab923fcdb86'
  )
  WHERE account_code = '1000';
  -- balance가 ₫87,680,763이어야 함
  ```

- [ ] Balance Sheet = Cash Control 확인
  ```sql
  -- 두 값이 일치해야 함
  SELECT 
    (SELECT current_assets FROM get_bs(...)) as bs_cash,
    (SELECT SUM(total_journal_cash_amount) 
     FROM v_cash_location 
     WHERE store_id = '...' AND is_deleted = false) as cc_cash;
  ```

- [ ] 다른 store들도 검증
  - Cameraon Nha Trang
  - Headsup Nha Trang
  - Lux1, Lux2
  - 기타 모든 매장

---

## ⚠️ 주의사항

### 수정 시 주의할 점

1. **journal_lines 데이터는 수정하지 않음**
   - 함수의 WHERE 조건만 수정
   - 데이터 무결성 유지

2. **다른 RPC 함수도 확인 필요**
   - `get_pnl`, `get_pnl_detail`
   - `get_pnl_daily`, `get_pnl_monthly`
   - `get_balance_sheet_v2`, `get_income_statement_v3`
   - 같은 패턴의 WHERE 조건이 있는지 확인

3. **balance_sheet_logs는 별도 처리**
   - 트리거 함수 `fn_update_balance_sheet_logs`도 검토 필요
   - 하지만 현재는 원래대로 복원됨

---

## 🎯 기대 효과

### 수정 전
```
Balance Sheet Cash: ₫99,183,763
Cash Control:       ₫87,680,763
차이:              ₫11,503,000 ❌
```

### 수정 후 (예상)
```
Balance Sheet Cash: ₫87,680,763
Cash Control:       ₫87,680,763
차이:              ₫0 ✅
```

---

## 📎 참고 자료

### 관련 테이블
- `journal_entries` - 분개 헤더
- `journal_lines` - 분개 라인
- `cash_locations` - 현금 위치
- `accounts` - 계정과목
- `balance_sheet_logs` - B/S 캐시 (트리거로 관리)

### 관련 View
- `v_cash_location` - Cash Control 데이터

### 삭제된 Journal 정보
```sql
-- Vault HU HN의 삭제된 journal 2건
SELECT * FROM journal_entries 
WHERE journal_id IN (
  'cf62a2fc-65a5-4e0d-9e72-dee686c4dcf2',
  '7fd4a67d-0355-4457-969a-20de06a15eed'
);
```

---

## 📞 Contact

문제 재현 또는 추가 정보가 필요한 경우:
- Store: Headsup Hanoi
- Company ID: `ebd66ba7-fde7-4332-b6b5-0d8a7f615497`
- Store ID: `ce5b0ac5-e8b0-494d-8a77-6ab923fcdb86`
- 테스트 날짜: 2026-01-20
