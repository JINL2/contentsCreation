/*
  DRAFT — DO NOT APPLY TO PRODUCTION WITHOUT THE BRANCH GATES

  Storebase deterministic ERP reference seed
  Snapshot: 2026-07-24
  Source: production REPEATABLE READ READ ONLY via Supabase MCP

  SSOT order:
    1. journal_detail_types metadata (legacy inverse erp_event_kind excluded)
    2. erp_event_catalog event -> detail mapping
    3. integrity_check_registry definitions, installed disabled

  This file is idempotent. Extra or drifted rows fail closed and roll back.
*/

BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DO $guard$
DECLARE
  v_missing text[];
BEGIN
  IF to_regclass('public.journal_detail_types') IS NULL
     OR to_regclass('public.erp_event_catalog') IS NULL
     OR to_regclass('public.integrity_check_registry') IS NULL THEN
    RAISE EXCEPTION
      'ERP_REFERENCE_SEED_SCHEMA_MISSING: install the reviewed schema baseline first';
  END IF;

  SELECT array_agg(required.column_name ORDER BY required.column_name)
  INTO v_missing
  FROM (
    VALUES
      ('journal_detail_types', 'kind'),
      ('journal_detail_types', 'required_inputs'),
      ('journal_detail_types', 'category_group'),
      ('erp_event_catalog', 'erp_event_kind'),
      ('erp_event_catalog', 'journal_detail_type'),
      ('integrity_check_registry', 'check_id'),
      ('integrity_check_registry', 'count_sql'),
      ('integrity_check_registry', 'enabled')
  ) AS required(table_name, column_name)
  WHERE NOT EXISTS (
    SELECT 1
    FROM information_schema.columns c
    WHERE c.table_schema = 'public'
      AND c.table_name = required.table_name
      AND c.column_name = required.column_name
  );

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION
      'ERP_REFERENCE_SEED_COLUMN_MISSING: %',
      array_to_string(v_missing, ', ');
  END IF;
END;
$guard$;

LOCK TABLE
  public.journal_detail_types,
  public.erp_event_catalog,
  public.integrity_check_registry
IN SHARE ROW EXCLUSIVE MODE;

WITH seed AS (
  SELECT *
  FROM jsonb_to_recordset(
    $erp_ref_seed_20260724$[
  {
    "kind": "accrueExpense",
    "family": "system",
    "category": "operating",
    "label_en": "Accrue Expense",
    "label_ko": "미지급 계상",
    "label_vi": "Trích trước chi phí",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 106,
    "description": "미지급비용 계상",
    "category_group": "others",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "apCredit",
    "family": "debt",
    "category": "operating",
    "label_en": "AP Credit",
    "label_ko": "외상 비용",
    "label_vi": "Mua chịu chi phí",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 35,
    "description": "외상으로 비용(갚을돈)",
    "category_group": "credit",
    "is_user_facing": true,
    "required_inputs": [
      "counterparty",
      "amount"
    ]
  },
  {
    "kind": "apSettleInventory",
    "family": "system",
    "category": "operating",
    "label_en": "AP Settle Inventory",
    "label_ko": "외상 재고 정산",
    "label_vi": "Tất toán AP bằng hàng",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 111,
    "description": "외상 재고 정산",
    "category_group": "others",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "apSettleNonCash",
    "family": "system",
    "category": "operating",
    "label_en": "AP Settle Non-Cash",
    "label_ko": "외상 비현금 정산",
    "label_vi": "Tất toán AP phi tiền",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 110,
    "description": "외상 비현금 정산",
    "category_group": "others",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "arCredit",
    "family": "debt",
    "category": "operating",
    "label_en": "AR Credit",
    "label_ko": "외상 매출",
    "label_vi": "Bán chịu",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 34,
    "description": "외상으로 매출(받을돈)",
    "category_group": "credit",
    "is_user_facing": true,
    "required_inputs": [
      "counterparty",
      "amount"
    ]
  },
  {
    "kind": "arInventoryReturn",
    "family": "system",
    "category": "operating",
    "label_en": "AR Inventory Return",
    "label_ko": "외상 재고 반품",
    "label_vi": "Trả hàng AR",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 112,
    "description": "외상매출 재고반품",
    "category_group": "others",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "assetDisposal",
    "family": "cash",
    "category": "investing",
    "label_en": "Sell equipment",
    "label_ko": "장비 팔기",
    "label_vi": "Bán thiết bị",
    "direction": "in",
    "is_active": true,
    "sort_order": 24,
    "description": "고정자산 처분 수입",
    "category_group": "in",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "assetImpairment",
    "family": "dedicated",
    "category": "operating",
    "label_en": "Equipment impairment",
    "label_ko": "장비 가치 하락",
    "label_vi": "Suy giảm thiết bị",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 51,
    "description": "장비 손상 차손",
    "category_group": "others",
    "is_user_facing": true,
    "required_inputs": [
      "asset",
      "recoverable"
    ]
  },
  {
    "kind": "borrow",
    "family": "debt",
    "category": "financing",
    "label_en": "Borrow money",
    "label_ko": "돈 빌림",
    "label_vi": "Đi vay",
    "direction": "in",
    "is_active": true,
    "sort_order": 31,
    "description": "돈 빌림(갚을돈 생김)",
    "category_group": "in",
    "is_user_facing": true,
    "required_inputs": [
      "counterparty",
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "buyAsset",
    "family": "dedicated",
    "category": "investing",
    "label_en": "Buy equipment",
    "label_ko": "장비 구매",
    "label_vi": "Mua thiết bị",
    "direction": "out",
    "is_active": true,
    "sort_order": 12,
    "description": "고정자산 현금 구매",
    "category_group": "out",
    "is_user_facing": true,
    "required_inputs": [
      "asset",
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "buyAssetOnCredit",
    "family": "debt",
    "category": "investing",
    "label_en": "Equipment on credit",
    "label_ko": "외상 장비 구매",
    "label_vi": "Mua chịu thiết bị",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 37,
    "description": "외상으로 자산구매",
    "category_group": "credit",
    "is_user_facing": true,
    "required_inputs": [
      "counterparty",
      "amount"
    ]
  },
  {
    "kind": "buyIntangible",
    "family": "dedicated",
    "category": "investing",
    "label_en": "Buy Intangible",
    "label_ko": "무형자산 구매",
    "label_vi": "Mua tài sản vô hình",
    "direction": "out",
    "is_active": true,
    "sort_order": 113,
    "description": "무형자산 구매",
    "category_group": "out",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "buyInventory",
    "family": "cash",
    "category": "operating",
    "label_en": "Buy inventory",
    "label_ko": "재고 구매",
    "label_vi": "Mua hàng tồn kho",
    "direction": "out",
    "is_active": true,
    "sort_order": 11,
    "description": "재고/상품 현금 구매",
    "category_group": "out",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "cashAdjust",
    "family": "cash",
    "category": "adjustment",
    "label_en": "Cash Adjustment",
    "label_ko": "현금 조정",
    "label_vi": "Điều chỉnh tiền mặt",
    "direction": "out",
    "is_active": true,
    "sort_order": 18,
    "description": "현금 과부족 조정",
    "category_group": "out",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "closingEntry",
    "family": "system",
    "category": "adjustment",
    "label_en": "Closing Entry",
    "label_ko": "마감 분개",
    "label_vi": "Bút toán kết chuyển",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 104,
    "description": "기말 마감",
    "category_group": "others",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "collect",
    "family": "debt",
    "category": "financing",
    "label_en": "Collect lending",
    "label_ko": "빌려준 돈 받음",
    "label_vi": "Thu nợ cho vay",
    "direction": "in",
    "is_active": true,
    "sort_order": 33,
    "description": "빌려준 돈 회수",
    "category_group": "in",
    "is_user_facing": true,
    "required_inputs": [
      "counterparty",
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "debtOffset",
    "family": "system",
    "category": "financing",
    "label_en": "Debt Offset",
    "label_ko": "채권채무 상계",
    "label_vi": "Bù trừ công nợ",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 109,
    "description": "채권채무 상계",
    "category_group": "others",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "depositRefund",
    "family": "cash",
    "category": "operating",
    "label_en": "Deposit Refund",
    "label_ko": "보증금 환급",
    "label_vi": "Hoàn tiền cọc",
    "direction": "in",
    "is_active": true,
    "sort_order": 115,
    "description": "보증금 환급",
    "category_group": "in",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "depreciation",
    "family": "system",
    "category": "adjustment",
    "label_en": "Depreciation",
    "label_ko": "감가상각",
    "label_vi": "Khấu hao",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 101,
    "description": "자동 감가상각",
    "category_group": "others",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "errorAdjustment",
    "family": "system",
    "category": "adjustment",
    "label_en": "Error Adjustment",
    "label_ko": "오류 조정",
    "label_vi": "Điều chỉnh sai sót",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 103,
    "description": "오류 수정 조정",
    "category_group": "others",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "expense",
    "family": "cash",
    "category": "operating",
    "label_en": "Expense",
    "label_ko": "비용",
    "label_vi": "Chi phí",
    "direction": "out",
    "is_active": true,
    "sort_order": 10,
    "description": "운영 비용 지출",
    "category_group": "out",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "expenseAccount",
      "amount"
    ]
  },
  {
    "kind": "fxRevaluation",
    "family": "system",
    "category": "adjustment",
    "label_en": "FX Revaluation",
    "label_ko": "환율 재평가",
    "label_vi": "Đánh giá lại tỷ giá",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 102,
    "description": "환율 변동 재평가",
    "category_group": "others",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "gearCalibration",
    "family": "system",
    "category": null,
    "label_en": "Inventory calibration",
    "label_ko": "재고 보정",
    "label_vi": "Hiệu chỉnh kho",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 999,
    "description": null,
    "category_group": null,
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "inventoryAdjustIn",
    "family": "system",
    "category": "operating",
    "label_en": "Inventory Adjust In",
    "label_ko": "재고 증가조정",
    "label_vi": "Điều chỉnh tăng hàng",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 105,
    "description": "재고 실사 증가",
    "category_group": "others",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "inventoryLoss",
    "family": "dedicated",
    "category": "operating",
    "label_en": "Inventory loss",
    "label_ko": "재고 손실/폐기",
    "label_vi": "Hao hụt/hủy hàng",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 50,
    "description": "재고 손실/폐기",
    "category_group": "others",
    "is_user_facing": true,
    "required_inputs": [
      "product",
      "quantity",
      "reasonType"
    ]
  },
  {
    "kind": "inventoryOnCredit",
    "family": "debt",
    "category": "operating",
    "label_en": "Inventory on credit",
    "label_ko": "외상 재고 구매",
    "label_vi": "Mua chịu hàng",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 36,
    "description": "외상으로 재고매입",
    "category_group": "credit",
    "is_user_facing": true,
    "required_inputs": [
      "counterparty",
      "amount"
    ]
  },
  {
    "kind": "lend",
    "family": "debt",
    "category": "financing",
    "label_en": "Lend money",
    "label_ko": "돈 빌려줌",
    "label_vi": "Cho vay",
    "direction": "out",
    "is_active": true,
    "sort_order": 30,
    "description": "남에게 돈 빌려줌(받을돈 생김)",
    "category_group": "out",
    "is_user_facing": true,
    "required_inputs": [
      "counterparty",
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "openingCash",
    "family": "opening",
    "category": null,
    "label_en": "Opening cash",
    "label_ko": "기초 현금",
    "label_vi": "Tiền mặt ban đầu",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 900,
    "description": "Opening balance item — created only by store_commit_opening_ledger",
    "category_group": null,
    "is_user_facing": true,
    "required_inputs": []
  },
  {
    "kind": "openingDeposit",
    "family": "opening",
    "category": null,
    "label_en": "Opening deposit",
    "label_ko": "기초 보증금",
    "label_vi": "Tiền đặt cọc ban đầu",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 901,
    "description": "Opening balance item — created only by store_commit_opening_ledger",
    "category_group": null,
    "is_user_facing": true,
    "required_inputs": []
  },
  {
    "kind": "openingEquipment",
    "family": "opening",
    "category": null,
    "label_en": "Opening equipment",
    "label_ko": "기초 장비",
    "label_vi": "Thiết bị ban đầu",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 905,
    "description": "Opening balance item — created only by store_commit_opening_ledger",
    "category_group": null,
    "is_user_facing": true,
    "required_inputs": []
  },
  {
    "kind": "openingInventory",
    "family": "opening",
    "category": null,
    "label_en": "Opening inventory",
    "label_ko": "기초 재고",
    "label_vi": "Hàng tồn kho ban đầu",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 906,
    "description": "Opening balance item — created only by store_commit_opening_ledger",
    "category_group": null,
    "is_user_facing": true,
    "required_inputs": []
  },
  {
    "kind": "openingLoan",
    "family": "opening",
    "category": null,
    "label_en": "Opening loan",
    "label_ko": "기초 대출",
    "label_vi": "Khoản vay ban đầu",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 904,
    "description": "Opening balance item — created only by store_commit_opening_ledger",
    "category_group": null,
    "is_user_facing": true,
    "required_inputs": []
  },
  {
    "kind": "openingPayable",
    "family": "opening",
    "category": null,
    "label_en": "Opening payable",
    "label_ko": "기초 갚을 돈",
    "label_vi": "Khoản phải trả ban đầu",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 903,
    "description": "Opening balance item — created only by store_commit_opening_ledger",
    "category_group": null,
    "is_user_facing": true,
    "required_inputs": []
  },
  {
    "kind": "openingReceivable",
    "family": "opening",
    "category": null,
    "label_en": "Opening receivable",
    "label_ko": "기초 받을 돈",
    "label_vi": "Khoản phải thu ban đầu",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 902,
    "description": "Opening balance item — created only by store_commit_opening_ledger",
    "category_group": null,
    "is_user_facing": true,
    "required_inputs": []
  },
  {
    "kind": "other",
    "family": "system",
    "category": "adjustment",
    "label_en": "Other",
    "label_ko": "기타",
    "label_vi": "Khác",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 200,
    "description": "역산이 분류 못 한 거래(미분류). 새 패턴 신호 — 모니터링 후 규칙 보완 대상.",
    "category_group": "others",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "ownerInvestment",
    "family": "cash",
    "category": "financing",
    "label_en": "Owner Investment",
    "label_ko": "사장님 투자",
    "label_vi": "Chủ góp vốn",
    "direction": "in",
    "is_active": true,
    "sort_order": 21,
    "description": "사장님이 자본 투입",
    "category_group": "in",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "ownerWithdrawal",
    "family": "cash",
    "category": "financing",
    "label_en": "Owner Withdrawal",
    "label_ko": "사장님 인출",
    "label_vi": "Chủ rút vốn",
    "direction": "out",
    "is_active": true,
    "sort_order": 13,
    "description": "사장님이 현금 인출",
    "category_group": "out",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "pastExpensePayment",
    "family": "cash",
    "category": "operating",
    "label_en": "Past expense paid",
    "label_ko": "후불 비용 지급",
    "label_vi": "Thanh toán chi phí trả sau",
    "direction": "out",
    "is_active": true,
    "sort_order": 27,
    "description": "과거 발생 비용을 오늘 지급(후불). 발생(accrueExpense)의 짝.",
    "category_group": "out",
    "is_user_facing": true,
    "required_inputs": []
  },
  {
    "kind": "payDeposit",
    "family": "cash",
    "category": "operating",
    "label_en": "Pay Deposit",
    "label_ko": "보증금 지급",
    "label_vi": "Trả tiền cọc",
    "direction": "out",
    "is_active": true,
    "sort_order": 114,
    "description": "보증금 지급",
    "category_group": "out",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "payInterest",
    "family": "cash",
    "category": "financing",
    "label_en": "Pay Interest",
    "label_ko": "이자 지급",
    "label_vi": "Trả lãi",
    "direction": "out",
    "is_active": true,
    "sort_order": 16,
    "description": "이자 현금 지급",
    "category_group": "out",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "payTax",
    "family": "cash",
    "category": "operating",
    "label_en": "Pay Tax",
    "label_ko": "세금 납부",
    "label_vi": "Nộp thuế",
    "direction": "out",
    "is_active": true,
    "sort_order": 15,
    "description": "세금 현금 납부",
    "category_group": "out",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "prepaidExpenseAmortize",
    "family": "system",
    "category": "operating",
    "label_en": "Prepaid Amortize",
    "label_ko": "선급비용 상각",
    "label_vi": "Phân bổ chi phí trả trước",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 107,
    "description": "선급비용 상각",
    "category_group": "others",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "prepaidExpenseSetup",
    "family": "system",
    "category": "operating",
    "label_en": "Prepaid Setup",
    "label_ko": "선급비용 설정",
    "label_vi": "Thiết lập chi phí trả trước",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 108,
    "description": "선급비용 전환",
    "category_group": "others",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "prepaidRent",
    "family": "prepaid",
    "category": "operating",
    "label_en": "Prepay rent",
    "label_ko": "임대료 선납",
    "label_vi": "Trả trước tiền thuê",
    "direction": "out",
    "is_active": true,
    "sort_order": 17,
    "description": "임대료 선납",
    "category_group": "out",
    "is_user_facing": true,
    "required_inputs": [
      "counterparty",
      "cashLocation",
      "amount",
      "prepaidPeriod",
      "startMonth",
      "payDay"
    ]
  },
  {
    "kind": "prepayVendor",
    "family": "cash",
    "category": null,
    "label_en": "Prepay supplier",
    "label_ko": "공급처 선급금",
    "label_vi": "Trả trước cho NCC",
    "direction": "out",
    "is_active": true,
    "sort_order": 999,
    "description": null,
    "category_group": null,
    "is_user_facing": true,
    "required_inputs": []
  },
  {
    "kind": "receiveInterest",
    "family": "cash",
    "category": "financing",
    "label_en": "Receive Interest",
    "label_ko": "이자 받음",
    "label_vi": "Nhận lãi",
    "direction": "in",
    "is_active": true,
    "sort_order": 26,
    "description": "이자 현금 수취",
    "category_group": "in",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "receiveInventory",
    "family": "inventory",
    "category": null,
    "label_en": "Inventory received",
    "label_ko": "재고 입고",
    "label_vi": "Nhập kho hàng",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 999,
    "description": null,
    "category_group": null,
    "is_user_facing": true,
    "required_inputs": []
  },
  {
    "kind": "refundCustomer",
    "family": "cash",
    "category": "operating",
    "label_en": "Refund Customer",
    "label_ko": "고객 환불",
    "label_vi": "Hoàn tiền khách",
    "direction": "out",
    "is_active": true,
    "sort_order": 14,
    "description": "고객에게 환불",
    "category_group": "out",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "refundExpense",
    "family": "cash",
    "category": "operating",
    "label_en": "Refund Expense",
    "label_ko": "비용 환불받음",
    "label_vi": "Nhận hoàn chi phí",
    "direction": "in",
    "is_active": true,
    "sort_order": 25,
    "description": "지출한 비용 환불받음",
    "category_group": "in",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "refundVendor",
    "family": "cash",
    "category": "operating",
    "label_en": "Refund from vendor",
    "label_ko": "거래처 환불받음",
    "label_vi": "Nhận hoàn từ NCC",
    "direction": "in",
    "is_active": true,
    "sort_order": 22,
    "description": "거래처에서 환불받음",
    "category_group": "in",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "repay",
    "family": "debt",
    "category": "financing",
    "label_en": "Repay debt",
    "label_ko": "빌린 돈 갚음",
    "label_vi": "Trả nợ",
    "direction": "out",
    "is_active": true,
    "sort_order": 32,
    "description": "빌린 돈 갚음",
    "category_group": "out",
    "is_user_facing": true,
    "required_inputs": [
      "counterparty",
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "revenue",
    "family": "cash",
    "category": "operating",
    "label_en": "Revenue",
    "label_ko": "매출",
    "label_vi": "Doanh thu",
    "direction": "in",
    "is_active": true,
    "sort_order": 20,
    "description": "상품/서비스 판매 수입",
    "category_group": "in",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "amount"
    ]
  },
  {
    "kind": "salaryPayment",
    "family": "cash",
    "category": "operating",
    "label_en": "Salary paid",
    "label_ko": "급여 지급",
    "label_vi": "Trả lương",
    "direction": "out",
    "is_active": true,
    "sort_order": 19,
    "description": "미지급급여를 현금으로 지급",
    "category_group": "out",
    "is_user_facing": true,
    "required_inputs": []
  },
  {
    "kind": "sellInventory",
    "family": "system",
    "category": "operating",
    "label_en": "Sell Inventory (COGS)",
    "label_ko": "판매원가 인식",
    "label_vi": "Ghi nhận giá vốn",
    "direction": "noncash",
    "is_active": true,
    "sort_order": 100,
    "description": "판매 시 자동 COGS 인식",
    "category_group": "others",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "transferCrossCompany",
    "family": "transfer",
    "category": "financing",
    "label_en": "Cash move between companies",
    "label_ko": "회사 간 현금 이동",
    "label_vi": "Chuyển tiền giữa công ty",
    "direction": "transfer",
    "is_active": true,
    "sort_order": 42,
    "description": "다른 회사로 이동(채권채무 생김)",
    "category_group": "move",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "toCompany",
      "toStore",
      "toCashLocation",
      "amount",
      "counterparty"
    ]
  },
  {
    "kind": "transferCrossCompanyReceive",
    "family": "transfer",
    "category": "financing",
    "label_en": "Transfer Cross Company (Receive)",
    "label_ko": "회사 간 받음",
    "label_vi": "Nhận chuyển giữa công ty",
    "direction": "in",
    "is_active": true,
    "sort_order": 44,
    "description": "다른 회사에서 보낸 돈을 받음(mirror). 시스템이 보냄거래의 짝으로 자동생성. 유저 입력 없음.",
    "category_group": "in",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "transferCrossStore",
    "family": "transfer",
    "category": "operating",
    "label_en": "Cash move between stores",
    "label_ko": "매장 간 현금 이동",
    "label_vi": "Chuyển tiền giữa cửa hàng",
    "direction": "transfer",
    "is_active": true,
    "sort_order": 41,
    "description": "다른 매장으로 이동",
    "category_group": "move",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "toStore",
      "toCashLocation",
      "amount",
      "counterparty"
    ]
  },
  {
    "kind": "transferCrossStoreReceive",
    "family": "transfer",
    "category": "operating",
    "label_en": "Transfer Cross Store (Receive)",
    "label_ko": "매장 간 받음",
    "label_vi": "Nhận chuyển giữa cửa hàng",
    "direction": "in",
    "is_active": true,
    "sort_order": 43,
    "description": "다른 매장에서 보낸 돈을 받음(mirror). 시스템이 보냄거래의 짝으로 자동생성. 유저 입력 없음.",
    "category_group": "in",
    "is_user_facing": false,
    "required_inputs": []
  },
  {
    "kind": "transferWithinStore",
    "family": "transfer",
    "category": "operating",
    "label_en": "Cash move within store",
    "label_ko": "매장 안 현금 이동",
    "label_vi": "Chuyển tiền trong cửa hàng",
    "direction": "transfer",
    "is_active": true,
    "sort_order": 40,
    "description": "같은 매장 내 현금 이동",
    "category_group": "move",
    "is_user_facing": true,
    "required_inputs": [
      "cashLocation",
      "toCashLocation",
      "amount"
    ]
  },
  {
    "kind": "unearnedRevenue",
    "family": "dedicated",
    "category": "operating",
    "label_en": "Deposit received",
    "label_ko": "선수금 받음",
    "label_vi": "Nhận tiền đặt cọc",
    "direction": "in",
    "is_active": true,
    "sort_order": 23,
    "description": "미리 받은 돈(선수금)",
    "category_group": "in",
    "is_user_facing": true,
    "required_inputs": [
      "counterparty",
      "cashLocation",
      "amount"
    ]
  }
]$erp_ref_seed_20260724$::jsonb
  ) AS x(
    kind text,
    label_ko text,
    label_vi text,
    label_en text,
    direction text,
    family text,
    category text,
    is_user_facing boolean,
    is_active boolean,
    sort_order integer,
    description text,
    required_inputs jsonb,
    category_group text
  )
)
INSERT INTO public.journal_detail_types (
  kind,
  label_ko,
  label_vi,
  label_en,
  direction,
  family,
  category,
  is_user_facing,
  is_active,
  sort_order,
  description,
  required_inputs,
  category_group
)
SELECT
  kind,
  label_ko,
  label_vi,
  label_en,
  direction,
  family,
  category,
  is_user_facing,
  is_active,
  sort_order,
  description,
  required_inputs,
  category_group
FROM seed
ON CONFLICT (kind) DO UPDATE
SET
  label_ko = EXCLUDED.label_ko,
  label_vi = EXCLUDED.label_vi,
  label_en = EXCLUDED.label_en,
  direction = EXCLUDED.direction,
  family = EXCLUDED.family,
  category = EXCLUDED.category,
  is_user_facing = EXCLUDED.is_user_facing,
  is_active = EXCLUDED.is_active,
  sort_order = EXCLUDED.sort_order,
  description = EXCLUDED.description,
  required_inputs = EXCLUDED.required_inputs,
  category_group = EXCLUDED.category_group;

WITH seed AS (
  SELECT *
  FROM jsonb_to_recordset(
    $erp_ref_seed_20260724$[
  {
    "module": "inventory",
    "is_active": true,
    "description": "인보이스 취소 경로",
    "erp_event_kind": "cancelled",
    "journal_detail_type": "other"
  },
  {
    "module": "closing",
    "is_active": true,
    "description": "마감 분개",
    "erp_event_kind": "closing",
    "journal_detail_type": "closingEntry"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "수령 컨펌·매입채무 확정",
    "erp_event_kind": "confirm_ap",
    "journal_detail_type": "inventoryAdjustIn"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "수령 컨펌·현금 지급",
    "erp_event_kind": "confirm_cash",
    "journal_detail_type": "inventoryAdjustIn"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "수령 컨펌·선급 정산",
    "erp_event_kind": "confirm_prepaid",
    "journal_detail_type": "inventoryAdjustIn"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "실사 되돌림(증가)",
    "erp_event_kind": "count_rollback_gain",
    "journal_detail_type": "inventoryAdjustIn"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "실사 되돌림(감소)",
    "erp_event_kind": "count_rollback_loss",
    "journal_detail_type": "inventoryLoss"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "실사 차액 정산",
    "erp_event_kind": "count_settle",
    "journal_detail_type": "inventoryAdjustIn"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "실사 이익",
    "erp_event_kind": "count_settle_gain",
    "journal_detail_type": "inventoryAdjustIn"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "실사 손실",
    "erp_event_kind": "count_settle_loss",
    "journal_detail_type": "inventoryLoss"
  },
  {
    "module": "system",
    "is_active": true,
    "description": "감가상각",
    "erp_event_kind": "depreciation",
    "journal_detail_type": "depreciation"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "재고 손상/폐기",
    "erp_event_kind": "disposal",
    "journal_detail_type": "inventoryLoss"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "원가층 응급 보정",
    "erp_event_kind": "emergency_layer",
    "journal_detail_type": "inventoryAdjustIn"
  },
  {
    "module": "expense",
    "is_active": true,
    "description": "후불비용 미지급 계상",
    "erp_event_kind": "expense_accrual",
    "journal_detail_type": "accrueExpense"
  },
  {
    "module": "expense",
    "is_active": true,
    "description": "선급비용 월말 상각(비용 인식)",
    "erp_event_kind": "expense_amortize",
    "journal_detail_type": "prepaidExpenseAmortize"
  },
  {
    "module": "expense",
    "is_active": true,
    "description": "후불비용 지급",
    "erp_event_kind": "expense_payment",
    "journal_detail_type": "pastExpensePayment"
  },
  {
    "module": "expense",
    "is_active": true,
    "description": "선급비용 설정(현금 먼저, 비용 나중)",
    "erp_event_kind": "expense_prepay",
    "journal_detail_type": "prepaidExpenseSetup"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "기어 체결 재고 보정",
    "erp_event_kind": "gear_calibration",
    "journal_detail_type": "gearCalibration"
  },
  {
    "module": "opening",
    "is_active": true,
    "description": "기초 현금",
    "erp_event_kind": "opening_cash",
    "journal_detail_type": "openingCash"
  },
  {
    "module": "opening",
    "is_active": true,
    "description": "기초 보증금",
    "erp_event_kind": "opening_deposit",
    "journal_detail_type": "openingDeposit"
  },
  {
    "module": "opening",
    "is_active": true,
    "description": "기초 장비",
    "erp_event_kind": "opening_equipment",
    "journal_detail_type": "openingEquipment"
  },
  {
    "module": "opening",
    "is_active": true,
    "description": "기초 재고",
    "erp_event_kind": "opening_inventory",
    "journal_detail_type": "openingInventory"
  },
  {
    "module": "opening",
    "is_active": true,
    "description": "기초 대출",
    "erp_event_kind": "opening_loan",
    "journal_detail_type": "openingLoan"
  },
  {
    "module": "opening",
    "is_active": true,
    "description": "기초 갚을 돈",
    "erp_event_kind": "opening_payable",
    "journal_detail_type": "openingPayable"
  },
  {
    "module": "opening",
    "is_active": true,
    "description": "기초 받을 돈",
    "erp_event_kind": "opening_receivable",
    "journal_detail_type": "openingReceivable"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "공급처 선급금",
    "erp_event_kind": "prepay",
    "journal_detail_type": "prepayVendor"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "미착 입고(Dr 재고/Cr GR-IR)",
    "erp_event_kind": "receive",
    "journal_detail_type": "receiveInventory"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "판매 매출",
    "erp_event_kind": "sale",
    "journal_detail_type": "revenue"
  },
  {
    "module": "inventory",
    "is_active": true,
    "description": "판매 원가(COGS)",
    "erp_event_kind": "sale_cogs",
    "journal_detail_type": "sellInventory"
  }
]$erp_ref_seed_20260724$::jsonb
  ) AS x(
    erp_event_kind text,
    journal_detail_type text,
    module text,
    description text,
    is_active boolean
  )
)
INSERT INTO public.erp_event_catalog (
  erp_event_kind,
  journal_detail_type,
  module,
  description,
  is_active
)
SELECT
  erp_event_kind,
  journal_detail_type,
  module,
  description,
  is_active
FROM seed
ON CONFLICT (erp_event_kind) DO UPDATE
SET
  journal_detail_type = EXCLUDED.journal_detail_type,
  module = EXCLUDED.module,
  description = EXCLUDED.description,
  is_active = EXCLUDED.is_active;

WITH seed AS (
  SELECT *
  FROM jsonb_to_recordset(
    $erp_ref_seed_20260724$[
  {
    "note": null,
    "enabled": false,
    "category": "attendance",
    "check_id": "attendance:checkout_before_checkin",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM public.shift_requests sr JOIN public.stores s ON s.store_id=sr.store_id JOIN public.companies c ON c.company_id=s.company_id AND c.is_test=$1 WHERE sr.is_approved=true AND sr.actual_start_time_utc IS NOT NULL AND sr.actual_end_time_utc IS NOT NULL AND sr.actual_end_time_utc < sr.actual_start_time_utc",
    "sort_order": 101,
    "is_baseline": false,
    "korean_label": "퇴근 시각이 출근보다 이름(불가능)"
  },
  {
    "note": null,
    "enabled": false,
    "category": "attendance",
    "check_id": "attendance:negative_payroll",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM public.shift_requests sr JOIN public.stores s ON s.store_id=sr.store_id JOIN public.companies c ON c.company_id=s.company_id AND c.is_test=$1 WHERE sr.is_approved=true AND sr.actual_start_time_utc IS NOT NULL AND sr.actual_end_time_utc IS NOT NULL AND (CASE WHEN sr.confirm_end_time_utc IS NOT NULL THEN sr.confirm_end_time_utc WHEN sr.actual_end_time_utc <= sr.end_time_utc THEN sr.actual_end_time_utc ELSE sr.end_time_utc END) < (CASE WHEN sr.confirm_start_time_utc IS NOT NULL THEN sr.confirm_start_time_utc WHEN sr.actual_start_time_utc <= sr.start_time_utc THEN sr.start_time_utc ELSE sr.actual_start_time_utc END)",
    "sort_order": 100,
    "is_baseline": false,
    "korean_label": "근무 급여시간 음수(퇴근<출근 확정)"
  },
  {
    "note": "거래 취소(역분개) 이상 — 금액 비대칭·불균형·페어링 깨짐·백데이트. 인지·승인된 정당한 예외는 integrity_known_exceptions에 등록되어 제외됨(투명). 여기 뜨면 미인지 신규 위반.",
    "enabled": false,
    "category": "cancel",
    "check_id": "cancel_anomaly",
    "severity": "medium",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_cancel_anomaly va\n    JOIN companies c ON c.company_id=va.company_id AND c.is_test=$1\n    WHERE NOT EXISTS (SELECT 1 FROM integrity_known_exceptions k\n      WHERE k.check_id='cancel_anomaly' AND k.ref_id=va.reversal_id)",
    "sort_order": 60,
    "is_baseline": false,
    "korean_label": "거래 취소 이상"
  },
  {
    "note": "현금이 움직인 라인인데 현금흐름(stock_flow) 기록이 안 생긴 것.",
    "enabled": false,
    "category": "cash",
    "check_id": "cash_line_without_stock_flow",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_cash_lines_without_stock_flow va JOIN journal_entries je ON je.journal_id=va.journal_id JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1",
    "sort_order": 50,
    "is_baseline": false,
    "korean_label": "현금 라인에 흐름 없음"
  },
  {
    "note": "현금흐름(stock_flow) 히스토리가 잘 작동하는지 검증. 각 금고의 흐름 마지막 잔액(balance_after) = 장부 총 flow값(v_cash_location.total_journal_cash_amount)인가. 다르면(흐름 계산 깨짐) 또는 장부엔 잔액 있는데 히스토리 없으면(흐름 누락) 카운트. 미사용 금고(장부0+히스토리없음)는 정상. 실측 0건=히스토리 건강.",
    "enabled": false,
    "category": "cash",
    "check_id": "cash_location_drift",
    "severity": "high",
    "count_sql": "SELECT public.fn_integrity_cash_drift_count($1)",
    "sort_order": 70,
    "is_baseline": false,
    "korean_label": "현금흐름 히스토리 불일치"
  },
  {
    "note": "마감(결산)된 기간에 속하는 거래·취소. 확정 장부 침범 감시. 잔재 112건은 결산 이전 정상 데이터(baseline).",
    "enabled": false,
    "category": "period",
    "check_id": "closed_period_violation",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_closed_period_violation va JOIN companies c ON c.company_id=va.company_id AND c.is_test=$1",
    "sort_order": 61,
    "is_baseline": true,
    "korean_label": "마감 기간 침범"
  },
  {
    "note": "내부거래 거래처의 연결 회사(linked_company)가 잘못 지정된 것.",
    "enabled": false,
    "category": "debt",
    "check_id": "counterparty_bad_link",
    "severity": "medium",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_counterparty_bad_link va JOIN companies c ON c.company_id=va.company_id AND c.is_test=$1",
    "sort_order": 40,
    "is_baseline": false,
    "korean_label": "거래처 잘못 연결"
  },
  {
    "note": "채무 계정(외상/어음/선급) 라인인데 어느 거래처인지 안 붙은 것. 누구와의 채무인지 추적 불가.",
    "enabled": false,
    "category": "debt",
    "check_id": "debt_line_no_cp",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM journal_lines jl\n   JOIN journal_entries je ON jl.journal_id=je.journal_id AND je.is_deleted=FALSE AND je.is_draft=FALSE\n   JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1\n   JOIN accounts a ON jl.account_id=a.account_id AND a.debt_tag IN ('accounts','note','prepaid')\n   WHERE (jl.is_deleted=FALSE OR jl.is_deleted IS NULL) AND jl.counterparty_id IS NULL",
    "sort_order": 34,
    "is_baseline": false,
    "korean_label": "채무 라인 거래처 없음"
  },
  {
    "note": "거래는 있는데 안에 라인이 하나도 없는 껍데기 저널.",
    "enabled": false,
    "category": "journal",
    "check_id": "empty_journals",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_empty_journals va JOIN journal_entries je ON je.journal_id=va.journal_id JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1",
    "sort_order": 21,
    "is_baseline": false,
    "korean_label": "빈 거래(라인 없음)"
  },
  {
    "note": null,
    "enabled": false,
    "category": "erp",
    "check_id": "erp:negative_inventory_gl",
    "severity": "high",
    "count_sql": "WITH engaged AS (SELECT cs.company_id FROM public.inventory_cost_settings cs WHERE cs.cost_method IN ('fifo','avg') AND EXISTS(SELECT 1 FROM public.inventory_posting_profiles pp WHERE pp.company_id=cs.company_id AND pp.scope_type='company_default' AND pp.is_active)) SELECT count(*)::bigint FROM (SELECT je.company_id FROM public.journal_lines jl JOIN public.journal_entries je ON je.journal_id=jl.journal_id JOIN public.accounts a ON a.account_id=jl.account_id JOIN engaged g ON g.company_id=je.company_id JOIN public.companies c ON c.company_id=je.company_id AND c.is_test=$1 WHERE a.account_code='1200' AND je.is_deleted=false GROUP BY je.company_id HAVING sum(jl.debit-jl.credit) < -1) z",
    "sort_order": 91,
    "is_baseline": false,
    "korean_label": "[기어] 재고 장부(1200) 마이너스"
  },
  {
    "note": null,
    "enabled": false,
    "category": "erp",
    "check_id": "erp:receive_no_journal",
    "severity": "high",
    "count_sql": "SELECT count(DISTINCT cl.source_ref_id)::bigint FROM public.inventory_cost_ledger cl JOIN public.companies c ON c.company_id=cl.company_id AND c.is_test=$1 WHERE cl.event_type='receive' AND cl.source_ref_type='receiving' AND NOT EXISTS(SELECT 1 FROM public.journal_entries je WHERE je.source_ref_id=cl.source_ref_id AND je.erp_event_kind='receive' AND je.is_deleted=false)",
    "sort_order": 92,
    "is_baseline": false,
    "korean_label": "[기어] 수령 원가층 있는데 재고 저널 누락"
  },
  {
    "note": null,
    "enabled": false,
    "category": "erp",
    "check_id": "erp:store_3way_delta",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM public.v_erp_store_inventory_delta d JOIN public.companies c ON c.company_id=d.company_id AND c.is_test=$1",
    "sort_order": 90,
    "is_baseline": false,
    "korean_label": "[기어] 재무=상품=재고금액 불일치(매장)"
  },
  {
    "note": "같은 자산·같은 달에 감가상각이 두 번 잡힌 것(이중 비용).",
    "enabled": false,
    "category": "asset",
    "check_id": "fa_deprec_double_posted",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_fa_deprec_double_posted va JOIN companies c ON c.company_id=va.company_id AND c.is_test=$1",
    "sort_order": 32,
    "is_baseline": false,
    "korean_label": "감가상각 이중 전기"
  },
  {
    "note": "자산 라인이 가리키는 자산이 비활성/삭제 등 이상.",
    "enabled": false,
    "category": "asset",
    "check_id": "fa_line_bad_asset",
    "severity": "medium",
    "count_sql": "SELECT count(*)::bigint FROM v_fa_line_bad_asset va JOIN journal_entries je ON je.journal_id=va.journal_id JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1",
    "sort_order": 31,
    "is_baseline": false,
    "korean_label": "자산 라인 오류"
  },
  {
    "note": "감가상각 누계가 취득가−잔존가를 초과(과다 상각).",
    "enabled": false,
    "category": "asset",
    "check_id": "fa_over_depreciated",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_fa_over_depreciated va JOIN companies c ON c.company_id=va.company_id AND c.is_test=$1",
    "sort_order": 33,
    "is_baseline": false,
    "korean_label": "과다 감가상각"
  },
  {
    "note": "금고를 붙이면 안 되는 계정에 금고가 붙은 것(비현금 계정 오염).",
    "enabled": false,
    "category": "journal",
    "check_id": "forbidden:cash_location_id",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_audit va JOIN journal_entries je ON je.journal_id=va.journal_id JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1 WHERE va.issue='forbidden:cash_location_id'",
    "sort_order": 14,
    "is_baseline": false,
    "korean_label": "현금 위치 금지 위반"
  },
  {
    "note": "거래처를 붙이면 안 되는 계정에 거래처가 붙은 것.",
    "enabled": false,
    "category": "journal",
    "check_id": "forbidden:counterparty_id",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_audit va JOIN journal_entries je ON je.journal_id=va.journal_id JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1 WHERE va.issue='forbidden:counterparty_id'",
    "sort_order": 15,
    "is_baseline": false,
    "korean_label": "거래처 금지 위반"
  },
  {
    "note": "채무를 붙이면 안 되는 계정에 채무가 붙은 것.",
    "enabled": false,
    "category": "journal",
    "check_id": "forbidden:debt_id",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_audit va JOIN journal_entries je ON je.journal_id=va.journal_id JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1 WHERE va.issue='forbidden:debt_id'",
    "sort_order": 16,
    "is_baseline": false,
    "korean_label": "채무 금지 위반"
  },
  {
    "note": "자산을 붙이면 안 되는 계정에 자산이 붙은 것.",
    "enabled": false,
    "category": "journal",
    "check_id": "forbidden:fixed_asset_id",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_audit va JOIN journal_entries je ON je.journal_id=va.journal_id JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1 WHERE va.issue='forbidden:fixed_asset_id'",
    "sort_order": 17,
    "is_baseline": false,
    "korean_label": "자산 금지 위반"
  },
  {
    "note": "거래 헤더에 지정된 거래처가 정작 라인 어디에도 없는 것. 헤더와 라인 거래처 불일치.",
    "enabled": false,
    "category": "debt",
    "check_id": "header_line_cp_mismatch",
    "severity": "medium",
    "count_sql": "SELECT count(*)::bigint FROM journal_entries je\n   JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1\n   WHERE je.is_deleted=FALSE AND je.is_draft=FALSE AND je.counterparty_id IS NOT NULL\n     AND NOT EXISTS (SELECT 1 FROM journal_lines jl WHERE jl.journal_id=je.journal_id\n       AND (jl.is_deleted=FALSE OR jl.is_deleted IS NULL) AND jl.counterparty_id=je.counterparty_id)",
    "sort_order": 35,
    "is_baseline": false,
    "korean_label": "헤더-라인 거래처 불일치"
  },
  {
    "note": "한 거래(저널)의 차변 합 ≠ 대변 합. 복식부기 기본이 깨진 것 — 가장 심각.",
    "enabled": false,
    "category": "journal",
    "check_id": "imbalanced_journals",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_imbalanced_journals va JOIN journal_entries je ON je.journal_id=va.journal_id JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1",
    "sort_order": 20,
    "is_baseline": false,
    "korean_label": "차변·대변 불일치"
  },
  {
    "note": "A사가 B사에 받을 돈 ≠ B사가 A사에 줄 돈. 회사 간 채권채무가 서로 안 맞음(양사 대사 실패).",
    "enabled": false,
    "category": "debt",
    "check_id": "internal_debt_imbalance",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM (\n   WITH internal_debts AS (\n     SELECT c.company_id, cp.linked_company_id, d.direction, SUM(d.remaining_amount) AS total\n     FROM debts_receivable d\n     JOIN companies c ON c.company_id=d.company_id AND c.is_test=$1\n     JOIN counterparties cp ON cp.counterparty_id=d.counterparty_id AND cp.is_internal=true\n     JOIN companies lc ON lc.company_id=cp.linked_company_id AND lc.is_test=$1\n     WHERE COALESCE(d.is_active,true)=true AND cp.linked_company_id IS DISTINCT FROM c.company_id\n     GROUP BY c.company_id, cp.linked_company_id, d.direction\n   )\n   SELECT 1 FROM internal_debts d1\n   JOIN internal_debts d2 ON d1.company_id=d2.linked_company_id AND d1.linked_company_id=d2.company_id\n   WHERE d1.direction='receivable' AND d2.direction='payable'\n     AND d1.company_id < d2.company_id AND ABS(d1.total-d2.total) > 0.01\n ) t",
    "sort_order": 83,
    "is_baseline": false,
    "korean_label": "내부거래 채권채무 불일치"
  },
  {
    "note": "내부거래(회사 간)인데 상대 회사 쪽에 짝이 되는 미러 저널이 없는 것. 한쪽만 기록됨.",
    "enabled": false,
    "category": "debt",
    "check_id": "internal_mirror_missing",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM journal_entries je\n   JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1\n   JOIN counterparties cp ON cp.counterparty_id=je.counterparty_id\n   WHERE je.is_deleted=FALSE AND je.is_draft=FALSE AND je.is_auto_created=FALSE\n     AND cp.is_internal=TRUE AND cp.linked_company_id IS NOT NULL\n     AND cp.linked_company_id IS DISTINCT FROM je.company_id AND cp.is_deleted=FALSE\n     AND NOT EXISTS (SELECT 1 FROM journal_entries m WHERE m.company_id=cp.linked_company_id\n       AND (m.entry_date_utc AT TIME ZONE 'UTC')::date=(je.entry_date_utc AT TIME ZONE 'UTC')::date\n       AND m.base_amount=je.base_amount AND m.is_auto_created=TRUE AND m.is_deleted=FALSE)",
    "sort_order": 82,
    "is_baseline": false,
    "korean_label": "내부거래 미러 없음"
  },
  {
    "note": "현금 저널 1건에 현금흐름(stock_flow) 기록이 비정상적으로 여러 개 달린 것. 같은 금고에서 나갔다 들어온 정상 왕복(합=0)은 검수기가 제외(R8). 여기 뜨면 진짜 중복 생성 의심.",
    "enabled": false,
    "category": "cash",
    "check_id": "jasf_integrity",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM check_jasf_integrity() WHERE issue_type LIKE '%ERROR%'",
    "sort_order": 72,
    "is_baseline": false,
    "korean_label": "저널↔현금흐름 중복"
  },
  {
    "note": "한 회사에 owner 권한자가 2명 이상(오너는 1명이어야).",
    "enabled": false,
    "category": "owner",
    "check_id": "multiple_owner_role_holders",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_multiple_owner_holders va JOIN companies c ON c.company_id=va.company_id AND c.is_test=$1",
    "sort_order": 43,
    "is_baseline": false,
    "korean_label": "오너 권한 다중 보유"
  },
  {
    "note": "기초 저널의 라인 구성(모양)이 규격과 다른 것.",
    "enabled": false,
    "category": "opening",
    "check_id": "opening_shape_bad",
    "severity": "medium",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_opening_shape_bad va JOIN companies c ON c.company_id=va.company_id AND c.is_test=$1",
    "sort_order": 45,
    "is_baseline": false,
    "korean_label": "기초 저널 모양 이상"
  },
  {
    "note": "기초 저널인데 템플릿 참조가 비어있는 것.",
    "enabled": false,
    "category": "opening",
    "check_id": "opening_template_null",
    "severity": "low",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_opening_template_null va JOIN companies c ON c.company_id=va.company_id AND c.is_test=$1",
    "sort_order": 46,
    "is_baseline": false,
    "korean_label": "기초 템플릿 누락"
  },
  {
    "note": "채무 레코드는 있는데 연결된 저널이 없는 고아 채무.",
    "enabled": false,
    "category": "debt",
    "check_id": "orphan_debts",
    "severity": "medium",
    "count_sql": "SELECT count(*)::bigint FROM v_orphan_debts va JOIN debts_receivable d ON d.debt_id=va.debt_id JOIN companies c ON c.company_id=d.company_id AND c.is_test=$1",
    "sort_order": 30,
    "is_baseline": false,
    "korean_label": "고아 채무"
  },
  {
    "note": "오너가 아닌 사람이 owner 권한을 들고 있는 것.",
    "enabled": false,
    "category": "owner",
    "check_id": "owner_role_by_non_owner",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_owner_role_by_non_owner va JOIN companies c ON c.company_id=va.company_id AND c.is_test=$1",
    "sort_order": 42,
    "is_baseline": false,
    "korean_label": "비오너가 오너 권한 보유"
  },
  {
    "note": "회사 오너로 지정됐는데 실제 owner 권한(role)이 없는 것.",
    "enabled": false,
    "category": "owner",
    "check_id": "owner_without_owner_role",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_owner_without_role va JOIN companies c ON c.company_id=va.company_id AND c.is_test=$1",
    "sort_order": 41,
    "is_baseline": false,
    "korean_label": "오너인데 권한 없음"
  },
  {
    "note": "실물 현금(현금/금고)의 잔액이 음수인 것. 실제로 있을 수 없음 — 기록 오류나 흐름 누락 신호.",
    "enabled": false,
    "category": "cash",
    "check_id": "physical_cash_negative",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM (\n   SELECT sf.cash_location_id, SUM(sf.flow_amount) AS bal\n   FROM journal_amount_stock_flow sf\n   JOIN cash_locations cl ON cl.cash_location_id=sf.cash_location_id AND COALESCE(cl.is_deleted,false)=false\n   JOIN companies c ON c.company_id=cl.company_id AND c.is_test=$1\n   WHERE cl.location_type IN ('cash','vault') GROUP BY sf.cash_location_id\n ) t WHERE ROUND(bal,2) < 0",
    "sort_order": 53,
    "is_baseline": false,
    "korean_label": "현금 잔액 음수"
  },
  {
    "note": "기초(opening) 이관 시점보다 이전 날짜의 거래.",
    "enabled": false,
    "category": "opening",
    "check_id": "pre_opening_txn",
    "severity": "medium",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_pre_opening_txn va JOIN companies c ON c.company_id=va.company_id AND c.is_test=$1",
    "sort_order": 44,
    "is_baseline": false,
    "korean_label": "기초 이전 거래"
  },
  {
    "note": null,
    "enabled": false,
    "category": "product",
    "check_id": "product:negative_stock",
    "severity": "high",
    "count_sql": "WITH engaged AS (SELECT cs.company_id FROM public.inventory_cost_settings cs WHERE cs.cost_method IN ('fifo','avg') AND EXISTS(SELECT 1 FROM public.inventory_posting_profiles pp WHERE pp.company_id=cs.company_id AND pp.scope_type='company_default' AND pp.is_active)) SELECT count(*)::bigint FROM public.inventory_current_stock st JOIN engaged g ON g.company_id=st.company_id JOIN public.companies c ON c.company_id=st.company_id AND c.is_test=$1 WHERE st.quantity_on_hand < 0",
    "sort_order": 93,
    "is_baseline": false,
    "korean_label": "[기어] 음수 재고"
  },
  {
    "note": null,
    "enabled": false,
    "category": "product",
    "check_id": "product:zero_cost_stock",
    "severity": "medium",
    "count_sql": "WITH engaged AS (SELECT cs.company_id FROM public.inventory_cost_settings cs WHERE cs.cost_method IN ('fifo','avg') AND EXISTS(SELECT 1 FROM public.inventory_posting_profiles pp WHERE pp.company_id=cs.company_id AND pp.scope_type='company_default' AND pp.is_active)) SELECT count(*)::bigint FROM public.inventory_current_stock st JOIN public.inventory_products p ON p.product_id=st.product_id JOIN engaged g ON g.company_id=st.company_id JOIN public.companies c ON c.company_id=st.company_id AND c.is_test=$1 WHERE st.quantity_on_hand>0 AND COALESCE(p.cost_price,0)=0 AND p.is_deleted=false",
    "sort_order": 95,
    "is_baseline": false,
    "korean_label": "[기어] 원가 0인데 재고 있음"
  },
  {
    "note": null,
    "enabled": false,
    "category": "product",
    "check_id": "product:zombie_layer",
    "severity": "medium",
    "count_sql": "SELECT count(*)::bigint FROM public.inventory_cost_layers cl JOIN public.inventory_products p ON p.product_id=cl.product_id JOIN public.companies c ON c.company_id=cl.company_id AND c.is_test=$1 WHERE cl.quantity_remaining>0 AND p.is_deleted=true",
    "sort_order": 94,
    "is_baseline": false,
    "korean_label": "[기어] 삭제 상품에 살아있는 원가층(좀비)"
  },
  {
    "note": "현금 계정 라인인데 어느 금고인지(cash_location) 안 붙은 것. 현금이 어디서 움직였는지 추적 불가.",
    "enabled": false,
    "category": "journal",
    "check_id": "required:cash_location_id",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_audit va JOIN journal_entries je ON je.journal_id=va.journal_id JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1 WHERE va.issue='missing:cash_location_id'",
    "sort_order": 10,
    "is_baseline": false,
    "korean_label": "현금 위치 누락"
  },
  {
    "note": "거래처가 꼭 있어야 하는 계정(외상 등)인데 거래처가 안 붙은 것.",
    "enabled": false,
    "category": "journal",
    "check_id": "required:counterparty_id",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_audit va JOIN journal_entries je ON je.journal_id=va.journal_id JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1 WHERE va.issue='missing:counterparty_id'",
    "sort_order": 11,
    "is_baseline": false,
    "korean_label": "거래처 누락"
  },
  {
    "note": "채무 계정 라인인데 어느 채무 건인지 연결 안 된 것.",
    "enabled": false,
    "category": "journal",
    "check_id": "required:debt_id",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_audit va JOIN journal_entries je ON je.journal_id=va.journal_id JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1 WHERE va.issue='missing:debt_id'",
    "sort_order": 12,
    "is_baseline": false,
    "korean_label": "채무 정보 누락"
  },
  {
    "note": "고정자산 계정 라인인데 어느 자산인지 연결 안 된 것.",
    "enabled": false,
    "category": "journal",
    "check_id": "required:fixed_asset_id",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_integrity_audit va JOIN journal_entries je ON je.journal_id=va.journal_id JOIN companies c ON c.company_id=je.company_id AND c.is_test=$1 WHERE va.issue='missing:fixed_asset_id'",
    "sort_order": 13,
    "is_baseline": false,
    "korean_label": "자산 정보 누락"
  },
  {
    "note": "현금흐름 레코드의 참조(저널/금고 등)가 깨진 것.",
    "enabled": false,
    "category": "cash",
    "check_id": "stock_flow_bad_reference",
    "severity": "high",
    "count_sql": "SELECT count(*)::bigint FROM v_stock_flow_bad_reference va JOIN cash_locations cl ON cl.cash_location_id=va.cash_location_id JOIN companies c ON c.company_id=cl.company_id AND c.is_test=$1",
    "sort_order": 51,
    "is_baseline": false,
    "korean_label": "재고 흐름 참조 오류"
  },
  {
    "note": "현금흐름 기록의 계산이 깨진 것: 각 행의 (이후잔액−이전잔액≠증감액) 또는 금고별 증감합≠마지막잔액. auto_heal이 5분마다 수복하므로 보통 0.",
    "enabled": false,
    "category": "cash",
    "check_id": "stock_flow_chain_broken",
    "severity": "high",
    "count_sql": "SELECT (\n   (SELECT count(*) FROM journal_amount_stock_flow sf\n    JOIN cash_locations cl ON cl.cash_location_id=sf.cash_location_id AND COALESCE(cl.is_deleted,false)=false\n    JOIN companies c ON c.company_id=cl.company_id AND c.is_test=$1\n    WHERE ROUND(sf.balance_after-sf.balance_before-sf.flow_amount,2)<>0)\n   +\n   (SELECT count(*) FROM (\n     SELECT sf.cash_location_id, SUM(sf.flow_amount) AS sum_flow,\n       (array_agg(sf.balance_after ORDER BY sf.system_time_utc DESC, sf.insert_seq DESC))[1] AS last_bal\n     FROM journal_amount_stock_flow sf\n     JOIN cash_locations cl ON cl.cash_location_id=sf.cash_location_id AND COALESCE(cl.is_deleted,false)=false\n     JOIN companies c ON c.company_id=cl.company_id AND c.is_test=$1\n     GROUP BY sf.cash_location_id) t WHERE ROUND(sum_flow-last_bal,2)<>0)\n )::bigint",
    "sort_order": 52,
    "is_baseline": false,
    "korean_label": "현금흐름 체인 깨짐"
  }
]$erp_ref_seed_20260724$::jsonb
  ) AS x(
    check_id text,
    category text,
    korean_label text,
    severity text,
    count_sql text,
    enabled boolean,
    is_baseline boolean,
    sort_order integer,
    note text
  )
)
INSERT INTO public.integrity_check_registry (
  check_id,
  category,
  korean_label,
  severity,
  count_sql,
  enabled,
  is_baseline,
  sort_order,
  note
)
SELECT
  check_id,
  category,
  korean_label,
  severity,
  count_sql,
  false,
  is_baseline,
  sort_order,
  note
FROM seed
ON CONFLICT (check_id) DO UPDATE
SET
  category = EXCLUDED.category,
  korean_label = EXCLUDED.korean_label,
  severity = EXCLUDED.severity,
  count_sql = EXCLUDED.count_sql,
  enabled = false,
  is_baseline = EXCLUDED.is_baseline,
  sort_order = EXCLUDED.sort_order,
  note = EXCLUDED.note;

DO $verify$
DECLARE
  v_detail_count bigint;
  v_event_count bigint;
  v_registry_count bigint;
  v_enabled_count bigint;
  v_detail_hash text;
  v_event_hash text;
  v_registry_definition_hash text;
BEGIN
  SELECT
    count(*),
    md5(string_agg(
      md5((to_jsonb(t) - ARRAY['created_at', 'erp_event_kind'])::text),
      E'\n' ORDER BY kind
    ))
  INTO v_detail_count, v_detail_hash
  FROM public.journal_detail_types t;

  SELECT
    count(*),
    md5(string_agg(
      md5((to_jsonb(t) - 'created_at')::text),
      E'\n' ORDER BY erp_event_kind
    ))
  INTO v_event_count, v_event_hash
  FROM public.erp_event_catalog t;

  SELECT
    count(*),
    count(*) FILTER (WHERE enabled),
    md5(string_agg(
      md5((to_jsonb(t) - ARRAY['created_at', 'enabled'])::text),
      E'\n' ORDER BY check_id
    ))
  INTO v_registry_count, v_enabled_count, v_registry_definition_hash
  FROM public.integrity_check_registry t;

  IF v_detail_count <> 60
     OR v_detail_hash <> '5e5ae9af480f1c065305b17dcbc351a6' THEN
    RAISE EXCEPTION
      'ERP_DETAIL_SEED_DRIFT: count %, hash %',
      v_detail_count, v_detail_hash;
  END IF;

  IF v_event_count <> 29
     OR v_event_hash <> '23838b5bca442a2b3bc25f1ead06c961' THEN
    RAISE EXCEPTION
      'ERP_EVENT_SEED_DRIFT: count %, hash %',
      v_event_count, v_event_hash;
  END IF;

  IF v_registry_count <> 41
     OR v_enabled_count <> 0
     OR v_registry_definition_hash <> '2f0b008e0d7b40900a5a0e67d5cab9b9' THEN
    RAISE EXCEPTION
      'ERP_REGISTRY_SEED_DRIFT: count %, enabled %, definition hash %',
      v_registry_count, v_enabled_count, v_registry_definition_hash;
  END IF;
END;
$verify$;

COMMIT;

