# 분개 시스템 실전 구현 가이드 (Journal System Implementation Guide)

> **지원 플랫폼**: JavaScript/TypeScript (Web), Dart (Flutter)

## 📋 목차
1. [빠른 시작](#빠른-시작)
2. [시스템 개요](#시스템-개요)
3. [핵심 개념](#핵심-개념)
4. [데이터베이스 스키마](#데이터베이스-스키마)
5. [RPC 함수 상세](#rpc-함수-상세)
6. [p_lines JSONB 구조 완전 가이드](#p_lines-jsonb-구조-완전-가이드)
7. [플랫폼별 구현 코드](#플랫폼별-구현-코드)
8. [에러 처리 가이드](#에러-처리-가이드)
9. [실제 사용 예시](#실제-사용-예시)
10. [내부 거래 미러 분개](#내부-거래-미러-분개)
11. [디버깅 가이드](#디버깅-가이드)

---

## 빠른 시작

### JavaScript/TypeScript (5분 안에 첫 분개 생성)

```javascript
import { createClient } from '@supabase/supabase-js';

const supabase = createClient('YOUR_SUPABASE_URL', 'YOUR_SUPABASE_KEY');

async function createCashSale() {
  const { data, error } = await supabase.rpc('insert_journal_with_everything', {
    p_base_amount: 1000000,
    p_company_id: 'your-company-uuid',
    p_created_by: 'your-user-uuid',
    p_description: '현금 매출',
    p_entry_date: new Date().toISOString(),
    p_lines: [
      {
        account_id: 'cash-account-uuid',
        debit: '1000000',
        credit: '0',
        description: '현금 수령',
        cash: { cash_location_id: 'cashier-uuid' }
      },
      {
        account_id: 'sales-account-uuid',
        debit: '0',
        credit: '1000000',
        description: '매출'
      }
    ],
    p_store_id: 'store-uuid'
  });

  if (error) {
    console.error('Error:', error);
    return;
  }

  console.log('분개 생성 완료! Journal ID:', data);
}
```

### Dart/Flutter (5분 안에 첫 분개 생성)

```dart
import 'package:supabase_flutter/supabase_flutter.dart';

final supabase = Supabase.instance.client;

Future<void> createCashSale() async {
  try {
    final response = await supabase.rpc(
      'insert_journal_with_everything',
      params: {
        'p_base_amount': 1000000,
        'p_company_id': 'your-company-uuid',
        'p_created_by': 'your-user-uuid',
        'p_description': '현금 매출',
        'p_entry_date': DateTime.now().toIso8601String(),
        'p_lines': [
          {
            'account_id': 'cash-account-uuid',
            'debit': '1000000',
            'credit': '0',
            'description': '현금 수령',
            'cash': {'cash_location_id': 'cashier-uuid'}
          },
          {
            'account_id': 'sales-account-uuid',
            'debit': '0',
            'credit': '1000000',
            'description': '매출'
          }
        ],
        'p_store_id': 'store-uuid'
      },
    );

    print('분개 생성 완료! Journal ID: $response');
  } catch (e) {
    print('Error: $e');
  }
}
```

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

### 4. 템플릿 (Template)
- 자주 사용하는 거래의 **구조**만 저장
- 금액은 `"0"`으로 저장 (사용 시 실제 금액 입력)

---

## 데이터베이스 스키마

### 핵심 테이블 요약

| 테이블 | 용도 | 핵심 컬럼 |
|--------|------|-----------|
| `transaction_templates` | 템플릿 저장 | `data` (JSONB) |
| `journal_entries` | 분개 헤더 | `journal_id`, `is_auto_created` |
| `journal_lines` | 분개 라인 | `debit`, `credit`, `account_id` |
| `debts_receivable` | 채권/채무 | `direction`, `remaining_amount` |
| `account_mappings` | 계정 매핑 | `my_account_id`, `linked_account_id` |
| `counterparties` | 거래처 | `linked_company_id` |
| `cash_locations` | 현금 위치 | `location_type` |

자세한 스키마는 [완전 가이드 문서](./journal_system_complete_guide.md)를 참조하세요.

---

## RPC 함수 상세

### insert_journal_with_everything

**필수 파라미터**:

| 파라미터 | 타입 | 설명 |
|---------|------|------|
| `p_base_amount` | NUMERIC | 차변 합계 |
| `p_company_id` | UUID | 회사 ID |
| `p_created_by` | UUID | 사용자 ID |
| `p_description` | TEXT | 분개 설명 |
| `p_entry_date` | TIMESTAMP | 분개 일자 |
| `p_lines` | JSONB | 분개 라인 배열 |

**선택 파라미터**:

| 파라미터 | 타입 | 설명 |
|---------|------|------|
| `p_counterparty_id` | TEXT | 거래처 ID |
| `p_if_cash_location_id` | TEXT | 상대방 현금 위치 (내부 거래) |
| `p_store_id` | TEXT | 매장 ID |

---

## p_lines JSONB 구조 완전 가이드

### 최소 필수 구조

**JavaScript**:
```javascript
[
  {
    account_id: "account-uuid",
    debit: "1000000",
    credit: "0"
  },
  {
    account_id: "account-uuid",
    debit: "0",
    credit: "1000000"
  }
]
```

**Dart**:
```dart
[
  {
    'account_id': 'account-uuid',
    'debit': '1000000',
    'credit': '0'
  },
  {
    'account_id': 'account-uuid',
    'debit': '0',
    'credit': '1000000'
  }
]
```

### 필드 분류

```
✅ 필수 필드:
  - account_id
  - debit
  - credit

⚠️ 선택 필드 (권장):
  - description

❌ UI 전용 (RPC 무시):
  - type
  - amount
  - account_name
  - category_tag
  - counterparty_name
```

### 현금 거래 (cash 객체)

**JavaScript**:
```javascript
{
  account_id: "cash-uuid",
  debit: "1000000",
  credit: "0",
  description: "현금 수령",
  cash: {                           // ✅ 필수!
    cash_location_id: "cashier-uuid"
  }
}
```

**Dart**:
```dart
{
  'account_id': 'cash-uuid',
  'debit': '1000000',
  'credit': '0',
  'description': '현금 수령',
  'cash': {                          // ✅ 필수!
    'cash_location_id': 'cashier-uuid'
  }
}
```

### 외상 거래 (debt 객체)

**JavaScript**:
```javascript
{
  account_id: "receivable-uuid",
  debit: "1000000",
  credit: "0",
  description: "외상 판매",
  debt: {
    counterparty_id: "uuid",        // ✅ 필수
    direction: "receivable",        // ✅ 필수
    category: "sales",              // ✅ 필수
    due_date: "2025-12-31",         // ⚠️ 선택
    
    // 내부 거래인 경우
    linkedCounterparty_companyId: "b-company-uuid",
    linkedCounterparty_store_id: "b-store-uuid"
  }
}
```

**Dart**:
```dart
{
  'account_id': 'receivable-uuid',
  'debit': '1000000',
  'credit': '0',
  'description': '외상 판매',
  'debt': {
    'counterparty_id': 'uuid',        // ✅ 필수
    'direction': 'receivable',        // ✅ 필수
    'category': 'sales',              // ✅ 필수
    'due_date': '2025-12-31',         // ⚠️ 선택
    
    // 내부 거래인 경우
    'linkedCounterparty_companyId': 'b-company-uuid',
    'linkedCounterparty_store_id': 'b-store-uuid'
  }
}
```

### 고정자산 (fix_asset 객체)

**JavaScript**:
```javascript
{
  account_id: "fixed-asset-uuid",
  debit: "5000000",
  credit: "0",
  description: "컴퓨터 구입",
  fix_asset: {
    asset_name: "노트북",           // ✅ 필수
    acquisition_date: "2025-01-01", // ✅ 필수
    useful_life_years: "5",         // ✅ 필수
    salvage_value: "100000"         // ⚠️ 선택
  }
}
```

**Dart**:
```dart
{
  'account_id': 'fixed-asset-uuid',
  'debit': '5000000',
  'credit': '0',
  'description': '컴퓨터 구입',
  'fix_asset': {
    'asset_name': '노트북',           // ✅ 필수
    'acquisition_date': '2025-01-01', // ✅ 필수
    'useful_life_years': '5',         // ✅ 필수
    'salvage_value': '100000'         // ⚠️ 선택
  }
}
```

---

## 플랫폼별 구현 코드

### JavaScript/TypeScript

#### 1. Supabase 초기화

```javascript
// supabaseClient.js
import { createClient } from '@supabase/supabase-js';

const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
const supabaseKey = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY;

export const supabase = createClient(supabaseUrl, supabaseKey);
```

#### 2. 템플릿 조회

```javascript
async function fetchTemplates(companyId) {
  const { data, error } = await supabase
    .from('transaction_templates')
    .select('template_id, name, data, counterparty_id, counterparty_cash_location_id')
    .eq('company_id', companyId)
    .eq('is_active', true)
    .order('name');

  if (error) throw error;
  return data;
}
```

#### 3. 템플릿 데이터 수정

```javascript
function modifyTemplateData(template, amount) {
  // Deep Copy
  const lines = JSON.parse(JSON.stringify(template.data));
  
  lines.forEach(line => {
    if (line.debit !== '0') line.debit = amount.toString();
    if (line.credit !== '0') line.credit = amount.toString();
  });
  
  return lines;
}
```

#### 4. 차대 균형 검증

```javascript
function validateBalance(lines) {
  let totalDebit = 0;
  let totalCredit = 0;

  lines.forEach(line => {
    totalDebit += parseFloat(line.debit || 0);
    totalCredit += parseFloat(line.credit || 0);
  });

  return {
    isValid: totalDebit === totalCredit,
    totalDebit,
    totalCredit,
    difference: totalDebit - totalCredit
  };
}
```

#### 5. 분개 생성

```javascript
async function createJournal({
  companyId,
  userId,
  storeId,
  description,
  amount,
  lines,
  counterpartyId = null,
  ifCashLocationId = null
}) {
  try {
    const balance = validateBalance(lines);
    if (!balance.isValid) {
      throw new Error(`차대 불균형: 차변 ${balance.totalDebit}, 대변 ${balance.totalCredit}`);
    }

    const { data, error } = await supabase.rpc('insert_journal_with_everything', {
      p_base_amount: amount,
      p_company_id: companyId,
      p_created_by: userId,
      p_description: description,
      p_entry_date: new Date().toISOString(),
      p_lines: lines,
      p_counterparty_id: counterpartyId,
      p_if_cash_location_id: ifCashLocationId,
      p_store_id: storeId
    });

    if (error) throw error;
    return data;

  } catch (error) {
    console.error('분개 생성 실패:', error);
    throw error;
  }
}
```

---

### Dart/Flutter

#### 1. Supabase 초기화

```dart
// lib/services/supabase_service.dart
import 'package:supabase_flutter/supabase_flutter.dart';

class SupabaseService {
  static SupabaseClient get client => Supabase.instance.client;
  
  static Future<void> initialize() async {
    await Supabase.initialize(
      url: 'YOUR_SUPABASE_URL',
      anonKey: 'YOUR_SUPABASE_ANON_KEY',
    );
  }
}
```

#### 2. 템플릿 조회

```dart
Future<List<Map<String, dynamic>>> fetchTemplates(String companyId) async {
  try {
    final response = await SupabaseService.client
        .from('transaction_templates')
        .select('template_id, name, data, counterparty_id, counterparty_cash_location_id')
        .eq('company_id', companyId)
        .eq('is_active', true)
        .order('name');

    return List<Map<String, dynamic>>.from(response);
  } catch (e) {
    print('템플릿 조회 실패: $e');
    rethrow;
  }
}
```

#### 3. 템플릿 데이터 수정

```dart
List<Map<String, dynamic>> modifyTemplateData(
  Map<String, dynamic> template, 
  double amount
) {
  // Deep Copy
  final data = template['data'] as List;
  final lines = List<Map<String, dynamic>>.from(
    data.map((item) => Map<String, dynamic>.from(item))
  );

  // 금액 수정
  for (var line in lines) {
    if (line['debit'] != '0') {
      line['debit'] = amount.toString();
    }
    if (line['credit'] != '0') {
      line['credit'] = amount.toString();
    }
  }

  return lines;
}
```

#### 4. 차대 균형 검증

```dart
Map<String, dynamic> validateBalance(List<Map<String, dynamic>> lines) {
  double totalDebit = 0;
  double totalCredit = 0;

  for (var line in lines) {
    totalDebit += double.tryParse(line['debit']?.toString() ?? '0') ?? 0;
    totalCredit += double.tryParse(line['credit']?.toString() ?? '0') ?? 0;
  }

  return {
    'isValid': totalDebit == totalCredit,
    'totalDebit': totalDebit,
    'totalCredit': totalCredit,
    'difference': totalDebit - totalCredit,
  };
}
```

#### 5. 분개 생성

```dart
Future<String?> createJournal({
  required String companyId,
  required String userId,
  required String description,
  required double amount,
  required List<Map<String, dynamic>> lines,
  String? storeId,
  String? counterpartyId,
  String? ifCashLocationId,
}) async {
  try {
    // 차대 균형 검증
    final balance = validateBalance(lines);
    if (balance['isValid'] != true) {
      throw Exception(
        '차대 불균형: 차변 ${balance['totalDebit']}, 대변 ${balance['totalCredit']}'
      );
    }

    // RPC 호출
    final response = await SupabaseService.client.rpc(
      'insert_journal_with_everything',
      params: {
        'p_base_amount': amount,
        'p_company_id': companyId,
        'p_created_by': userId,
        'p_description': description,
        'p_entry_date': DateTime.now().toIso8601String(),
        'p_lines': lines,
        'p_counterparty_id': counterpartyId,
        'p_if_cash_location_id': ifCashLocationId,
        'p_store_id': storeId,
      },
    );

    return response as String;

  } catch (e) {
    print('분개 생성 실패: $e');
    rethrow;
  }
}
```

#### 6. Flutter Widget 예시

```dart
import 'package:flutter/material.dart';

class JournalForm extends StatefulWidget {
  final String companyId;
  final String userId;
  final String? storeId;

  const JournalForm({
    Key? key,
    required this.companyId,
    required this.userId,
    this.storeId,
  }) : super(key: key);

  @override
  State<JournalForm> createState() => _JournalFormState();
}

class _JournalFormState extends State<JournalForm> {
  List<Map<String, dynamic>> _templates = [];
  Map<String, dynamic>? _selectedTemplate;
  final _amountController = TextEditingController();
  final _descriptionController = TextEditingController();
  bool _isLoading = false;

  @override
  void initState() {
    super.initState();
    _loadTemplates();
  }

  Future<void> _loadTemplates() async {
    setState(() => _isLoading = true);
    try {
      final templates = await fetchTemplates(widget.companyId);
      setState(() => _templates = templates);
    } catch (e) {
      _showError('템플릿 로드 실패: $e');
    } finally {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _createJournal() async {
    if (_selectedTemplate == null) {
      _showError('템플릿을 선택하세요');
      return;
    }

    final amount = double.tryParse(_amountController.text);
    if (amount == null || amount <= 0) {
      _showError('올바른 금액을 입력하세요');
      return;
    }

    setState(() => _isLoading = true);
    try {
      final lines = modifyTemplateData(_selectedTemplate!, amount);
      
      final journalId = await createJournal(
        companyId: widget.companyId,
        userId: widget.userId,
        storeId: widget.storeId,
        description: _descriptionController.text.isEmpty 
            ? _selectedTemplate!['name'] 
            : _descriptionController.text,
        amount: amount,
        lines: lines,
        counterpartyId: _selectedTemplate!['counterparty_id'],
        ifCashLocationId: _selectedTemplate!['counterparty_cash_location_id'],
      );

      if (journalId != null) {
        _showSuccess('분개 생성 완료!');
        _resetForm();
      }
    } catch (e) {
      _showError('생성 실패: $e');
    } finally {
      setState(() => _isLoading = false);
    }
  }

  void _resetForm() {
    setState(() {
      _selectedTemplate = null;
      _amountController.clear();
      _descriptionController.clear();
    });
  }

  void _showError(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: Colors.red),
    );
  }

  void _showSuccess(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: Colors.green),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('분개 생성')),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : Padding(
              padding: const EdgeInsets.all(16.0),
              child: Column(
                children: [
                  DropdownButtonFormField<Map<String, dynamic>>(
                    value: _selectedTemplate,
                    decoration: const InputDecoration(
                      labelText: '템플릿 선택',
                      border: OutlineInputBorder(),
                    ),
                    items: _templates.map((template) {
                      return DropdownMenuItem(
                        value: template,
                        child: Text(template['name']),
                      );
                    }).toList(),
                    onChanged: (value) => setState(() => _selectedTemplate = value),
                  ),
                  const SizedBox(height: 16),
                  
                  TextField(
                    controller: _amountController,
                    decoration: const InputDecoration(
                      labelText: '금액',
                      border: OutlineInputBorder(),
                    ),
                    keyboardType: TextInputType.number,
                  ),
                  const SizedBox(height: 16),
                  
                  TextField(
                    controller: _descriptionController,
                    decoration: InputDecoration(
                      labelText: '설명 (선택)',
                      hintText: _selectedTemplate?['name'] ?? '',
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 24),
                  
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton(
                      onPressed: _selectedTemplate == null ? null : _createJournal,
                      child: const Padding(
                        padding: EdgeInsets.all(16.0),
                        child: Text('분개 생성'),
                      ),
                    ),
                  ),
                ],
              ),
            ),
    );
  }

  @override
  void dispose() {
    _amountController.dispose();
    _descriptionController.dispose();
    super.dispose();
  }
}
```

---

## 에러 처리 가이드

### JavaScript

```javascript
async function handleJournalError(error) {
  const errorMessage = error.message || error.toString();

  if (errorMessage.includes('차변과 대변')) {
    return {
      type: 'BALANCE_ERROR',
      message: '차변과 대변의 합계가 일치하지 않습니다.'
    };
  }

  if (errorMessage.includes('period_id')) {
    return {
      type: 'PERIOD_ERROR',
      message: '회계기간이 설정되지 않았습니다.'
    };
  }

  return {
    type: 'UNKNOWN_ERROR',
    message: errorMessage
  };
}
```

### Dart

```dart
Map<String, String> handleJournalError(dynamic error) {
  final errorMessage = error.toString();

  if (errorMessage.contains('차변과 대변')) {
    return {
      'type': 'BALANCE_ERROR',
      'message': '차변과 대변의 합계가 일치하지 않습니다.'
    };
  }

  if (errorMessage.contains('period_id')) {
    return {
      'type': 'PERIOD_ERROR',
      'message': '회계기간이 설정되지 않았습니다.'
    };
  }

  return {
    'type': 'UNKNOWN_ERROR',
    'message': errorMessage
  };
}
```

---

## 실제 사용 예시

### 예시 1: 현금 매출

**JavaScript**:
```javascript
async function createCashSale() {
  const journalId = await createJournal({
    companyId: 'company-uuid',
    userId: 'user-uuid',
    storeId: 'store-uuid',
    description: '현금 매출',
    amount: 1000000,
    lines: [
      {
        account_id: 'cash-account-uuid',
        debit: '1000000',
        credit: '0',
        description: '현금 수령',
        cash: { cash_location_id: 'cashier-uuid' }
      },
      {
        account_id: 'sales-account-uuid',
        debit: '0',
        credit: '1000000',
        description: '매출'
      }
    ]
  });
}
```

**Dart**:
```dart
Future<void> createCashSale() async {
  final journalId = await createJournal(
    companyId: 'company-uuid',
    userId: 'user-uuid',
    storeId: 'store-uuid',
    description: '현금 매출',
    amount: 1000000,
    lines: [
      {
        'account_id': 'cash-account-uuid',
        'debit': '1000000',
        'credit': '0',
        'description': '현금 수령',
        'cash': {'cash_location_id': 'cashier-uuid'}
      },
      {
        'account_id': 'sales-account-uuid',
        'debit': '0',
        'credit': '1000000',
        'description': '매출'
      }
    ],
  );
}
```

### 예시 2: 내부 거래 (미러 분개)

**JavaScript**:
```javascript
async function createIntercompanySale() {
  const journalId = await createJournal({
    companyId: 'a-company-uuid',
    userId: 'user-uuid',
    storeId: 'a-store-uuid',
    description: 'B지점에 상품 외상 판매',
    amount: 5000000,
    counterpartyId: 'b-company-as-counterparty-uuid',
    lines: [
      {
        account_id: 'accounts-receivable-uuid',
        debit: '5000000',
        credit: '0',
        description: 'B지점 외상 판매',
        debt: {
          counterparty_id: 'b-company-as-counterparty-uuid',
          direction: 'receivable',
          category: 'sales',
          linkedCounterparty_companyId: 'b-company-uuid',
          linkedCounterparty_store_id: 'b-store-uuid',
          due_date: '2025-12-31'
        }
      },
      {
        account_id: 'sales-account-uuid',
        debit: '0',
        credit: '5000000',
        description: '매출'
      }
    ]
  });
}
```

**Dart**:
```dart
Future<void> createIntercompanySale() async {
  final journalId = await createJournal(
    companyId: 'a-company-uuid',
    userId: 'user-uuid',
    storeId: 'a-store-uuid',
    description: 'B지점에 상품 외상 판매',
    amount: 5000000,
    counterpartyId: 'b-company-as-counterparty-uuid',
    lines: [
      {
        'account_id': 'accounts-receivable-uuid',
        'debit': '5000000',
        'credit': '0',
        'description': 'B지점 외상 판매',
        'debt': {
          'counterparty_id': 'b-company-as-counterparty-uuid',
          'direction': 'receivable',
          'category': 'sales',
          'linkedCounterparty_companyId': 'b-company-uuid',
          'linkedCounterparty_store_id': 'b-store-uuid',
          'due_date': '2025-12-31'
        }
      },
      {
        'account_id': 'sales-account-uuid',
        'debit': '0',
        'credit': '5000000',
        'description': '매출'
      }
    ],
  );
}
```

---

## 내부 거래 미러 분개

### 미러 분개 자동 생성 조건

1. `debt` 객체가 있어야 함
2. `debt.linkedCounterparty_companyId`가 있어야 함
3. `counterparties` 테이블에 `linked_company_id`가 설정되어 있어야 함
4. `account_mappings` 테이블에 계정과목 매핑 정보가 있어야 함

### 필수 설정

```sql
-- A회사의 counterparties
INSERT INTO counterparties (
  counterparty_id, company_id, counterparty_name, linked_company_id
) VALUES (
  'b-as-counterparty-uuid', 'a-company-uuid', '우리 B지점', 'b-company-uuid'
);

-- B회사의 counterparties (역방향)
INSERT INTO counterparties (
  counterparty_id, company_id, counterparty_name, linked_company_id
) VALUES (
  'a-as-counterparty-uuid', 'b-company-uuid', '우리 A지점', 'a-company-uuid'
);

-- account_mappings
INSERT INTO account_mappings (
  my_company_id, my_account_id, counterparty_id, linked_account_id
) VALUES (
  'a-company-uuid', 'a-receivable-uuid', 'b-as-counterparty-uuid', 'b-payable-uuid'
);
```

---

## 디버깅 가이드

### JavaScript

```javascript
function debugBalance(lines) {
  console.log('=== 차대 균형 디버깅 ===');
  
  let totalDebit = 0;
  let totalCredit = 0;

  lines.forEach((line, index) => {
    const debit = parseFloat(line.debit || 0);
    const credit = parseFloat(line.credit || 0);
    
    console.log(`Line ${index + 1}:`);
    console.log(`  Debit: ${debit}, Credit: ${credit}`);
    
    totalDebit += debit;
    totalCredit += credit;
  });

  console.log(`총 차변: ${totalDebit}, 총 대변: ${totalCredit}`);
}
```

### Dart

```dart
void debugBalance(List<Map<String, dynamic>> lines) {
  print('=== 차대 균형 디버깅 ===');
  
  double totalDebit = 0;
  double totalCredit = 0;

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final debit = double.tryParse(line['debit']?.toString() ?? '0') ?? 0;
    final credit = double.tryParse(line['credit']?.toString() ?? '0') ?? 0;
    
    print('Line ${i + 1}:');
    print('  Debit: $debit, Credit: $credit');
    
    totalDebit += debit;
    totalCredit += credit;
  }

  print('총 차변: $totalDebit, 총 대변: $totalCredit');
}
```

---

## 핵심 요약

### 필수 체크리스트

#### 분개 생성 전
- [ ] Supabase 클라이언트 초기화
- [ ] 회사 ID 확보
- [ ] 사용자 ID 확보
- [ ] 회계기간 설정
- [ ] 템플릿 또는 분개 라인 준비

#### p_lines 작성 시
- [ ] `account_id` 필수
- [ ] `debit` 또는 `credit` 필수
- [ ] 차변 합계 = 대변 합계
- [ ] 현금 거래면 `cash` 객체 포함
- [ ] 외상 거래면 `debt` 객체 포함

#### 내부 거래 시
- [ ] `debt.linkedCounterparty_companyId` 설정
- [ ] `counterparties`에 `linked_company_id` 설정
- [ ] `account_mappings`에 매핑 정보 설정

### 플랫폼별 주요 차이

| 항목 | JavaScript | Dart |
|------|-----------|------|
| **RPC 호출** | `supabase.rpc(name, {...})` | `supabase.rpc(name, params: {...})` |
| **JSON** | 네이티브 객체 | `Map<String, dynamic>` |
| **Deep Copy** | `JSON.parse(JSON.stringify())` | `List.from()`, `Map.from()` |
| **타입** | 느슨한 타입 | 강타입 필수 |

---

**이 문서로 JavaScript와 Flutter 모두에서 바로 실전 코딩이 가능합니다!**
