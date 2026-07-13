# AI Chat - Cash Location Feature 워크플로우 분석

## 📋 목차
1. [개요](#개요)
2. [아키텍처](#아키텍처)
3. [워크플로우](#워크플로우)
4. [주요 기능](#주요-기능)
5. [데이터 흐름](#데이터-흐름)

---

## 개요

**Feature ID**: `0c9eb544-2640-46e6-a2a1-46a0ee0992da`  
**Feature Name**: Cash Location  
**목적**: 현금 차이 분석, 오류 추적, 불일치 원인 파악

### 핵심 질문에 답하기
1. "돈이 왜 안 맞아?" (Why doesn't the money match?)
2. "누가 실수한 거야?" (Who made the mistake?)
3. "언제부터 안 맞았어?" (When did it start not matching?)
4. "어떻게 고쳐?" (How do I fix it?)

---

## 아키텍처

### Edge Function: `ai-chat`
- **버전**: 26
- **엔트리포인트**: `index.ts`
- **AI 모델**: `x-ai/grok-code-fast-1` (via OpenRouter)
- **온도**: 0.7 (기본값)

### 주요 테이블
```javascript
primary_tables: [
  "v_cash_location",              // 메인 뷰 (요약 데이터)
  "cash_locations",               // 현금 위치 정보
  "cash_amount_stock_flow",       // 현금 흐름 이력
  "bank_amount_stock_flow",       // 은행 흐름 이력
  "vault_amount_stock_flow",      // 금고 흐름 이력
  "journal_lines",                // 분개 라인
  "journal_entries",              // 분개 엔트리
  "cash_amount_line",             // 현금 집계
  "bank_amount",                  // 은행 잔액
  "vault_amount_line",            // 금고 라인
  "users",                        // 사용자
  "accounts",                     // 계정과목
  "currencies",                   // 통화
  "currency_denominations"        // 화폐 단위
]
```

### 스토어 필터 필수 테이블
```javascript
tables_require_store_filter: [
  "cash_amount_stock_flow",
  "bank_amount_stock_flow", 
  "vault_amount_stock_flow",
  "journal_entries",
  "journal_lines",
  "cash_amount_line",
  "bank_amount",
  "vault_amount_line"
]
```

---

## 워크플로우

### 1️⃣ 요청 수신 단계

```
사용자 질문 → Edge Function 수신
↓
{
  question: "가게의 현금이 얼마야?",
  company_id: "uuid",
  store_id: "uuid",
  feature_id: "0c9eb544-2640-46e6-a2a1-46a0ee0992da",
  current_date: "2025-01-15",
  timezone: "Asia/Seoul",
  session_id: "uuid",
  context_info: {
    store_id: "uuid",
    cash_location_id: "uuid",
    location_type: "cash" | "bank" | "vault" | "all"
  }
}
```

### 2️⃣ Feature 설정 로드

```sql
SELECT 
  feature_name,
  primary_tables,
  tables_require_store_filter,
  store_filter_column,
  custom_system_prompt,
  sample_questions
FROM features
WHERE feature_id = '0c9eb544-2640-46e6-a2a1-46a0ee0992da'
```

**로드된 설정**:
- Custom System Prompt (Cash Reconciliation Expert)
- Primary Tables 리스트
- Store Filter 규칙

### 3️⃣ 대화 히스토리 로드

```sql
SELECT message, created_at
FROM ai_chat_history
WHERE session_id = :session_id
ORDER BY created_at ASC
LIMIT 6
```

**목적**: 컨텍스트 유지 (최대 6개 이전 메시지)

### 4️⃣ AI 반복 처리 루프 (최대 25회)

```javascript
while (iterationCount < 25) {
  // 1. Claude API 호출
  const response = await callClaude(messages, featureConfig, ...);
  
  // 2. 도구 호출 확인
  if (response.tool_calls) {
    // 도구 실행
    const result = await executeTool(tool_call);
    
    // 메시지에 결과 추가
    messages.push(tool_result);
    
    // 다음 반복
    continue;
  }
  
  // 3. 최종 답변 반환
  return response.content;
}
```

---

## 주요 기능

### 🔧 AI Tools (Function Calling)

#### 1. `get_table_schema`
```javascript
{
  name: "get_table_schema",
  description: "실제 컬럼명과 데이터 타입 조회",
  parameters: {
    table_name: "v_cash_location"
  }
}
```

**실행 쿼리**:
```sql
SELECT column_name, data_type, is_nullable
FROM information_schema.columns 
WHERE table_name = :table_name
ORDER BY ordinal_position
```

#### 2. `get_column_meanings`
```javascript
{
  name: "get_column_meanings",
  description: "비즈니스 의미, 계산 공식, 정상 범위, 부정 감지 규칙 조회",
  parameters: {
    table_name: "v_cash_location"
  }
}
```

**실행 쿼리**:
```sql
-- 테이블 규칙
SELECT description, workflow, calculation_logic, fraud_rules
FROM table_business_rules
WHERE table_name = :table_name

-- 컬럼 메타데이터
SELECT 
  column_name,
  meaning,
  calculation_formula,
  normal_range,
  business_rules,
  fraud_detection_rules,
  severity
FROM table_metadata
WHERE table_name = :table_name
ORDER BY column_name
```

#### 3. `resolve_context`
```javascript
{
  name: "resolve_context",
  description: "회사의 모든 스토어 조회",
  parameters: {}
}
```

**실행 쿼리**:
```sql
SELECT store_id, store_name, store_code
FROM stores
WHERE company_id = :company_id
  AND (is_deleted = false OR is_deleted IS NULL)
ORDER BY store_name
```

**반환 데이터**:
```json
{
  "stores": [...],
  "total_stores": 3,
  "context_store_id": "uuid",
  "note": "Context provided store_id. Use it if user doesn't specify different scope."
}
```

#### 4. `query_database`
```javascript
{
  name: "query_database",
  description: "SQL SELECT 쿼리 실행",
  parameters: {
    query: "SELECT * FROM v_cash_location WHERE store_id = 'xxx'"
  }
}
```

**자동 필터 추가**:
```javascript
// tables_require_store_filter에 포함된 테이블이면
if (tables_need_filter.includes(tableName)) {
  // store_ids가 있으면 자동으로 WHERE 절 추가
  if (store_ids.length === 1) {
    filter = `store_id = '${store_ids[0]}'`
  } else {
    filter = `store_id IN ('${store_ids.join("','")}')`
  }
}
```

#### 5. `detect_anomalies`
```javascript
{
  name: "detect_anomalies",
  description: "부정 감지 쿼리 실행",
  parameters: {
    table_name: "v_cash_location",
    detection_type: "all" | "excessive_overtime" | ...
  }
}
```

**실행 쿼리**:
```sql
SELECT column_name, fraud_detection_rules, severity
FROM table_metadata
WHERE table_name = :table_name
  AND fraud_detection_rules IS NOT NULL
  AND (
    :detection_type = 'all' 
    OR fraud_detection_rules->>'type' = :detection_type
  )
```

---

## 데이터 흐름

### Context Info 해석 방법

```javascript
context_info: {
  store_id: "uuid" | null,
  cash_location_id: "uuid" | null,
  location_type: "cash" | "bank" | "vault" | "all"
}
```

**중요**: `context_info` ≠ 쿼리 범위

### Scope 결정 로직

```
사용자 질문 분석
↓
┌─────────────────────────────────────┐
│ 키워드 감지                          │
├─────────────────────────────────────┤
│ "가게", "매장", "스토어"              │
│ → Scope: WHERE store_id = context   │
│                                      │
│ "회사", "전체", "모든", "총"          │
│ → Scope: WHERE company_id = context │
│                                      │
│ "이", "해당", "여기", "현재"          │
│ → Use context_info filters          │
└─────────────────────────────────────┘
```

### 예시 1: "가게의 현금이 얼마야?"

```
Context: {store_id: "xxx", location_type: "cash"}
↓
키워드: "가게의"
↓
Scope: 해당 가게의 ALL location types
↓
Query:
SELECT location_type, SUM(total_real_cash_amount) as total
FROM v_cash_location
WHERE store_id = 'xxx'
  AND is_deleted = false
GROUP BY location_type
```

### 예시 2: "회사 전체 현금은?"

```
Context: {store_id: "xxx", location_type: "cash"}
↓
키워드: "회사 전체"
↓
Scope: 모든 가게의 ALL location types
↓
Query:
SELECT SUM(total_real_cash_amount) as total
FROM v_cash_location
WHERE company_id = (SELECT company_id FROM stores WHERE store_id = 'xxx')
  AND is_deleted = false
```

### 예시 3: "이 현금 서랍은?"

```
Context: {store_id: "xxx", location_type: "cash"}
↓
키워드: "이"
↓
Scope: Context 사용
↓
Query:
SELECT * FROM v_cash_location
WHERE store_id = 'xxx'
  AND location_type = 'cash'
  AND is_deleted = false
```

---

## v_cash_location View 구조

### 핵심 컬럼

```sql
SELECT 
  -- 식별자
  cash_location_id,
  company_id,
  store_id,
  
  -- 위치 정보
  location_name,              -- 예: "KB Bank", "Cash Drawer 1"
  location_type,              -- "cash", "bank", "vault"
  location_info,
  is_deleted,
  
  -- 금액 정보 (회사 기준 통화로 환산)
  total_journal_cash_amount,  -- 분개 기준 (회계상 있어야 할 금액)
  total_real_cash_amount,     -- 실제 집계된 금액
  cash_difference,            -- 차이 (real - journal)
  
  -- 통화
  primary_currency_symbol,    -- ₫, $, ₩
  primary_currency_code       -- VND, USD, KRW

FROM cash_locations cl
LEFT JOIN journal_lines jl ...
LEFT JOIN LATERAL (환율 적용 계산) real ...
```

### Mismatch 계산 로직

```
MISMATCH = total_real_cash_amount - total_journal_cash_amount

total_journal_cash_amount:
  = SUM(debit) - SUM(credit)
  FROM journal_lines
  WHERE cash_location_id = X
    AND is_deleted = false

total_real_cash_amount:
  CASE location_type
    WHEN 'cash':
      = SUM(quantity * denomination_value * exchange_rate)
      FROM cashier_amount_lines
      WHERE location_id = X
        AND record_date = MAX(record_date)
    
    WHEN 'vault':
      = SUM((debit - credit) * denomination_value * exchange_rate)
      FROM vault_amount_line
      WHERE location_id = X
    
    WHEN 'bank':
      = latest bank_amount.total_amount * exchange_rate
      FROM bank_amount
      WHERE location_id = X
      ORDER BY created_at DESC LIMIT 1
```

---

## 필터링 규칙

### 🚨 CRITICAL: 삭제 레코드 필터링

**모든 쿼리는 반드시 삭제 레코드 제외**:
```sql
WHERE is_deleted = false 
   OR is_deleted IS NULL
```

**예외**: 사용자가 명시적으로 "삭제된", "archived" 데이터 요청

### Store Filter 자동 적용

```javascript
const tables_need_filter = [
  "cash_amount_stock_flow",
  "journal_lines",
  // ...
];

if (tables_need_filter.includes(tableName)) {
  // WHERE 절이 있으면
  query = query.replace(/WHERE/i, `WHERE ${storeFilter} AND`);
  
  // WHERE 절이 없으면
  query = query.replace(
    /FROM\s+${tableName}/i, 
    `FROM ${tableName} WHERE ${storeFilter}`
  );
}
```

---

## 응답 가이드라인

### ✅ DO

1. **WHY 설명**: 숫자만 보여주지 말고 이유 설명
2. **WHO 표시**: 관련된 사람 명시
3. **WHEN 표시**: 언제부터 문제가 있었는지
4. **HOW 제안**: 해결 방법 제시

### ❌ DON'T

1. 숫자만 나열
2. 애매한 범위 (명확한 scope 확인 후 진행)
3. 삭제된 데이터 포함
4. 하드코딩된 값 사용

### 예시 응답

**나쁜 예**:
```
현금 서랍: 1,500,000원
은행: 5,000,000원
금고: 3,000,000원
```

**좋은 예**:
```
오늘(11월 15일) 하노이 매장 현금 현황:

📦 현금 서랍: 1,500,000₫
   - 어제보다 200,000₫ 증가
   - 마감: 김철수 매니저

🏦 KB은행 계좌: 5,000,000₫
   - 3일 전 마지막 업데이트
   - 입금 필요

🔒 금고: 3,000,000₫
   - 정상 범위

💡 총 현금: 9,500,000₫

⚠️ KB은행 잔액을 3일동안 업데이트하지 않았습니다.
   → 오늘 잔액을 확인하고 업데이트하세요.
```

---

## 워크플로우 다이어그램

```
┌──────────────────────────────────────────────────┐
│  사용자 질문: "가게의 현금이 얼마야?"              │
└──────────────┬───────────────────────────────────┘
               │
               ▼
┌──────────────────────────────────────────────────┐
│  Edge Function: ai-chat                           │
│  - 요청 수신                                      │
│  - Feature 설정 로드 (Cash Location)              │
│  - 히스토리 로드 (6개)                            │
└──────────────┬───────────────────────────────────┘
               │
               ▼
┌──────────────────────────────────────────────────┐
│  AI 반복 루프 (최대 25회)                         │
├──────────────────────────────────────────────────┤
│                                                   │
│  Iteration 1:                                     │
│  ┌────────────────────────────────────┐          │
│  │ Tool: resolve_context              │          │
│  │ → 모든 스토어 조회                  │          │
│  │ → stores: [하노이, 나트랑, ...]     │          │
│  └────────────────────────────────────┘          │
│               │                                   │
│  Iteration 2:                                     │
│  ┌────────────────────────────────────┐          │
│  │ Tool: get_table_schema             │          │
│  │ table: v_cash_location             │          │
│  │ → 컬럼 정보 확인                    │          │
│  └────────────────────────────────────┘          │
│               │                                   │
│  Iteration 3:                                     │
│  ┌────────────────────────────────────┐          │
│  │ Tool: get_column_meanings          │          │
│  │ table: v_cash_location             │          │
│  │ → 비즈니스 의미 확인                │          │
│  └────────────────────────────────────┘          │
│               │                                   │
│  Iteration 4:                                     │
│  ┌────────────────────────────────────┐          │
│  │ Tool: query_database               │          │
│  │                                    │          │
│  │ SELECT location_type,              │          │
│  │   SUM(total_real_cash_amount)      │          │
│  │ FROM v_cash_location               │          │
│  │ WHERE store_id = 'xxx'             │          │
│  │   AND is_deleted = false           │          │
│  │ GROUP BY location_type             │          │
│  └────────────────────────────────────┘          │
│               │                                   │
│  Iteration 5:                                     │
│  ┌────────────────────────────────────┐          │
│  │ 최종 답변 생성                      │          │
│  │                                    │          │
│  │ "하노이 매장 현금 현황:             │          │
│  │  - 현금 서랍: 1,500,000₫           │          │
│  │  - 은행: 5,000,000₫                │          │
│  │  - 금고: 3,000,000₫                │          │
│  │  총합: 9,500,000₫"                 │          │
│  └────────────────────────────────────┘          │
│                                                   │
└──────────────┬───────────────────────────────────┘
               │
               ▼
┌──────────────────────────────────────────────────┐
│  응답 반환                                        │
│  {                                                │
│    answer: "...",                                 │
│    iterations: 5                                  │
│  }                                                │
└──────────────────────────────────────────────────┘
```

---

## 핵심 설계 원칙

### 1. Context ≠ Scope
- `context_info`는 페이지 컨텍스트 (사용자가 보고 있는 화면)
- 실제 쿼리 범위는 사용자 **질문**에서 추출

### 2. 동적 범위 결정
- "가게의" → 해당 가게 전체 (모든 location types)
- "회사의" → 회사 전체 (모든 가게, 모든 types)
- "이" → 현재 context 사용

### 3. 삭제 데이터 제외
- 모든 쿼리에 `is_deleted = false` 필터 필수

### 4. 환율 적용
- 모든 금액은 회사 기준 통화(base_currency)로 환산
- `book_exchange_rates` 테이블에서 최신 환율 조회

### 5. 반복적 학습
- 각 tool call은 이전 결과를 학습
- 에러 발생 시 스키마 재확인 후 재시도

---

## 성능 최적화

### 제한사항
- **최대 반복**: 25회
- **히스토리**: 6개 메시지
- **온도**: 0.7 (창의성 vs 일관성 균형)

### 쿼리 최적화
```sql
-- 최신 잔액만 조회
WHERE created_at = (
  SELECT MAX(created_at)
  FROM cash_amount_stock_flow
  WHERE cash_location_id = casf.cash_location_id
)

-- 또는
ORDER BY created_at DESC
LIMIT 1
```

---

## 마무리

이 Cash Location Feature는:
1. **자연어 질문**을 받아
2. **동적으로 범위**를 결정하고
3. **정확한 SQL**을 생성하여
4. **의미 있는 답변**을 제공합니다

핵심은 **context_info는 참고만** 하고, **사용자 질문이 진짜 scope**라는 점입니다.
