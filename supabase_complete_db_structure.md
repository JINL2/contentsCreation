# Complete Supabase Database Structure for Lux Project
**Project ID:** atkekzwgukdvucqntryo  
**Owner Email:** williamwls130@gmail.com  
**Total Tables:** 46 tables

## Database Overview
This is a comprehensive business management system with multi-company support, financial accounting, workforce management, inventory control, and cash management capabilities.

## Complete Table List

### 1. User & Authentication Systemf

#### users
Core user table for authentication and profiles.
- **user_id** (uuid, PK)
- **first_name** (varchar)
- **last_name** (varchar)
- **email** (varchar, unique)
- **password_hash** (text)
- **profile_image** (text)
- **is_deleted** (bool, default: false)
- **deleted_at** (timestamp)
- **created_at** (timestamp, default: now)
- **updated_at** (timestamp, default: now)

#### user_preferences
User's feature usage tracking for personalization.
- **id** (uuid, PK)
- **user_id** (uuid, FK → users)
- **feature_id** (uuid, FK → features)
- **feature_name** (varchar)
- **category_id** (uuid, FK → categories)
- **clicked_at** (timestamp with timezone)
- **created_at** (timestamp with timezone)

### 2. Company & Store Structure

#### company_types
Different types of company classifications.
- **company_type_id** (uuid, PK)
- **type_name** (varchar)
- **created_at** (timestamp)
- **updated_at** (timestamp)

#### companies
Main company entities.
- **company_id** (uuid, PK)
- **company_name** (varchar)
- **company_code** (varchar)
- **company_type_id** (uuid, FK → company_types)
- **owner_id** (uuid, FK → users)
- **base_currency_id** (uuid, FK → currency_types)
- **is_deleted** (bool)
- **deleted_at** (timestamp)
- **created_at** (timestamp)
- **updated_at** (timestamp)

#### stores
Physical store locations.
- **store_id** (uuid, PK)
- **store_name** (varchar)
- **store_code** (varchar)
- **store_address** (text)
- **store_phone** (varchar)
- **company_id** (uuid, FK → companies)
- **huddle_time** (int) - minutes for team meetings
- **payment_time** (int) - payment processing time
- **allowed_distance** (int) - meters for check-in
- **store_location** (geography) - GPS coordinates
- **store_qrcode** (text)
- **is_deleted** (bool)
- **deleted_at** (timestamp)
- **created_at** (timestamp)
- **updated_at** (timestamp)

#### user_companies
Many-to-many relationship between users and companies.
- **user_company_id** (uuid, PK)
- **user_id** (uuid, FK → users)
- **company_id** (uuid, FK → companies)
- **is_deleted** (bool)
- **deleted_at** (timestamp)
- **created_at** (timestamp)
- **updated_at** (timestamp)

#### user_stores
Many-to-many relationship between users and stores.
- **user_store_id** (uuid, PK)
- **user_id** (uuid, FK → users)
- **store_id** (uuid, FK → stores)
- **is_deleted** (bool)
- **deleted_at** (timestamp)
- **created_at** (timestamp)
- **updated_at** (timestamp)

### 3. Roles & Permissions System

#### roles
Role definitions with hierarchical support.
- **role_id** (uuid, PK)
- **role_name** (varchar)
- **role_type** (varchar)
- **company_id** (uuid, FK → companies)
- **parent_role_id** (uuid, FK → roles) - for hierarchy
- **is_deletable** (bool)
- **description** (text)
- **tags** (jsonb)
- **created_at** (timestamp)
- **updated_at** (timestamp)

#### user_roles
User-role assignments.
- **user_role_id** (uuid, PK)
- **user_id** (uuid, FK → users)
- **role_id** (uuid, FK → roles)
- **is_deleted** (bool)
- **deleted_at** (timestamp)
- **created_at** (timestamp)
- **updated_at** (timestamp)

#### categories
Feature grouping for permissions.
- **category_id** (uuid, PK)
- **name** (varchar)
- **icon** (varchar)
- **created_at** (timestamp)

#### features
System features that can be granted.
- **feature_id** (uuid, PK)
- **category_id** (uuid, FK → categories)
- **feature_name** (varchar)
- **icon** (varchar)
- **route** (varchar) - application route
- **created_at** (timestamp)

#### role_permissions
Feature access control per role.
- **role_permission_id** (uuid, PK)
- **role_id** (uuid, FK → roles)
- **feature_id** (uuid, FK → features)
- **can_access** (bool)
- **created_at** (timestamp)
- **updated_at** (timestamp)

### 4. Financial & Accounting System

#### currency_types
Available currencies in the system.
- **currency_id** (uuid, PK)
- **currency_code** (text, unique) - ISO codes
- **currency_name** (text)
- **symbol** (text)
- **created_at** (timestamp)

#### company_currency
Company-specific currency settings.
- **company_currency_id** (uuid, PK)
- **company_id** (uuid, FK → companies)
- **currency_id** (uuid, FK → currency_types)
- **created_at** (timestamp)

#### currency_denominations
Physical currency denominations for cash counting.
- **denomination_id** (uuid, PK)
- **currency_id** (uuid, FK → currency_types)
- **value** (numeric)
- **company_id** (uuid, FK → companies)
- **created_at** (timestamp)

#### accounts
Chart of accounts for bookkeeping.
- **account_id** (uuid, PK)
- **account_name** (text)
- **account_type** (text) - asset/liability/equity/income/expense
- **expense_nature** (text) - fixed/variable
- **category_tag** (text)
- **debt_tag** (text)
- **statement_category** (text)
- **statement_detail_category** (text)
- **description** (text)
- **created_at** (timestamp)
- **updated_at** (timestamp)

#### account_mappings
Inter-company account mapping for consolidated reporting.
- **mapping_id** (uuid, PK)
- **my_company_id** (uuid, FK → companies)
- **my_account_id** (uuid, FK → accounts)
- **counterparty_id** (uuid, FK → counterparties)
- **linked_account_id** (uuid, FK → accounts)
- **direction** (text)
- **created_by** (uuid, FK → users)
- **created_at** (timestamp with timezone)

#### fiscal_years
Company fiscal year definitions.
- **fiscal_year_id** (uuid, PK)
- **company_id** (uuid, FK → companies)
- **year** (int)
- **start_date** (date)
- **end_date** (date)
- **created_at** (timestamp)

#### fiscal_periods
Accounting periods within fiscal years.
- **period_id** (uuid, PK)
- **fiscal_year_id** (uuid, FK → fiscal_years)
- **name** (text)
- **start_date** (date)
- **end_date** (date)
- **created_at** (timestamp)

#### counterparties
Business partners, vendors, and customers.
- **counterparty_id** (uuid, PK)
- **company_id** (uuid, FK → companies)
- **name** (text)
- **type** (text)
- **email** (text)
- **phone** (text)
- **address** (text)
- **notes** (text)
- **is_internal** (bool)
- **linked_company_id** (uuid, FK → companies)
- **created_by** (uuid, FK → users)
- **is_deleted** (bool)
- **created_at** (timestamp)

#### journal_entries
General ledger header records.
- **journal_id** (uuid, PK)
- **company_id** (uuid, FK → companies)
- **store_id** (uuid, FK → stores)
- **period_id** (uuid, FK → fiscal_periods)
- **journal_number** (text)
- **journal_date** (date)
- **description** (text)
- **status** (text)
- **source_type** (text)
- **source_id** (text)
- **currency_id** (uuid, FK → currency_types)
- **exchange_rate** (numeric)
- **counterparty_id** (uuid, FK → counterparties)
- **is_approved** (bool)
- **approved_by** (uuid, FK → users)
- **approved_at** (timestamp)
- **created_by** (uuid, FK → users)
- **created_at** (timestamp)
- **updated_at** (timestamp)

#### journal_lines
General ledger detail lines.
- **line_id** (uuid, PK)
- **journal_id** (uuid, FK → journal_entries)
- **account_id** (uuid, FK → accounts)
- **description** (text)
- **debit** (numeric, default: 0)
- **credit** (numeric, default: 0)
- **store_id** (uuid, FK → stores)
- **counterparty_id** (uuid, FK → counterparties)
- **fixed_asset_id** (uuid, FK → fixed_assets)
- **debt_id** (uuid, FK → debts_receivable)
- **cash_location_id** (uuid, FK → cash_locations)
- **is_deleted** (bool)
- **created_at** (timestamp)

#### journal_attachments
Supporting documents for journal entries.
- **attachment_id** (uuid, PK)
- **journal_id** (uuid, FK → journal_entries)
- **file_url** (text)
- **file_name** (text)
- **uploaded_by** (uuid, FK → users)
- **uploaded_at** (timestamp)

#### journal_templates
Reusable journal entry templates.
- **template_id** (uuid, PK)
- **user_id** (uuid, FK → users)
- **company_id** (uuid, FK → companies)
- **template_name** (varchar)
- **template_data** (jsonb)
- **created_at** (timestamp)
- **updated_at** (timestamp)

#### transaction_templates
Transaction templates for recurring operations.
- **template_id** (uuid, PK)
- **name** (text)
- **data** (jsonb)
- **company_id** (uuid, FK → companies)
- **store_id** (uuid, FK → stores)
- **created_at** (timestamp)

#### recurring_journals
Automated recurring journal entries.
- **recurring_id** (uuid, PK)
- **company_id** (uuid, FK → companies)
- **description** (text)
- **repeat_cycle** (text)
- **next_run_date** (date)
- **enabled** (bool, default: true)
- **created_at** (timestamp)

#### recurring_journal_lines
Lines for recurring journal entries.
- **line_id** (uuid, PK)
- **recurring_id** (uuid, FK → recurring_journals)
- **account_id** (uuid, FK → accounts)
- **description** (text)
- **debit** (numeric)
- **credit** (numeric)
- **fixed_asset_id** (uuid, FK → fixed_assets)

#### book_exchange_rates
Company-specific exchange rates.
- **rate_id** (uuid, PK)
- **company_id** (uuid, FK → companies)
- **from_currency_id** (uuid, FK → currency_types)
- **to_currency_id** (uuid, FK → currency_types)
- **rate** (numeric)
- **rate_date** (date)
- **created_by** (uuid, FK → users)
- **created_at** (timestamp)

### 5. Debt & Receivables Management

#### debts_receivable
Accounts receivable and payable tracking.
- **debt_id** (uuid, PK)
- **company_id** (uuid, FK → companies)
- **store_id** (uuid, FK → stores)
- **counterparty_id** (uuid, FK → counterparties)
- **direction** (text) - receivable/payable
- **category** (text)
- **account_id** (uuid, FK → accounts)
- **related_journal_id** (uuid, FK → journal_entries)
- **original_amount** (numeric)
- **remaining_amount** (numeric)
- **interest_rate** (numeric)
- **interest_account_id** (uuid, FK → accounts)
- **interest_due_day** (int)
- **issue_date** (date)
- **due_date** (date)
- **status** (text, default: 'unpaid')
- **description** (text)
- **is_active** (bool)
- **linked_company_id** (uuid, FK → companies)
- **linked_company_store_id** (uuid, FK → stores)
- **created_at** (timestamp)

#### debt_payments
Payment records for debts.
- **payment_id** (uuid, PK)
- **debt_id** (uuid, FK → debts_receivable)
- **journal_id** (uuid, FK → journal_entries)
- **payment_date** (date)
- **amount** (numeric)
- **description** (text)
- **created_at** (timestamp)

### 6. Asset Management

#### fixed_assets
Fixed asset registry.
- **asset_id** (uuid, PK)
- **company_id** (uuid, FK → companies)
- **store_id** (uuid, FK → stores)
- **account_id** (uuid, FK → accounts)
- **asset_name** (text)
- **acquisition_date** (date)
- **acquisition_cost** (numeric)
- **useful_life_years** (int)
- **salvage_value** (numeric)
- **depreciation_method_id** (uuid, FK → depreciation_methods)
- **is_active** (bool)
- **related_journal_line_id** (uuid, FK → journal_lines)
- **impaired_value** (numeric)
- **impaired_at** (date)
- **impairment_reason** (text)
- **created_at** (timestamp)

#### depreciation_methods
Available depreciation calculation methods.
- **method_id** (uuid, PK)
- **method_name** (text)
- **description** (text)
- **formula** (text)
- **is_active** (bool)
- **created_at** (timestamp)

#### asset_impairments
Asset impairment records.
- **impairment_id** (uuid, PK)
- **asset_id** (uuid, FK → fixed_assets)
- **impairment_date** (date)
- **impaired_value** (numeric)
- **reason** (text)
- **journal_id** (uuid, FK → journal_entries)
- **created_at** (timestamp)

#### depreciation_process_log
Automated depreciation processing logs.
- **log_id** (uuid, PK)
- **process_date** (date)
- **company_id** (uuid, FK → companies)
- **asset_count** (int)
- **total_amount** (numeric)
- **status** (varchar)
- **error_message** (text)
- **created_at** (timestamp)

### 7. Inventory Management

#### products
Product/inventory item master.
- **product_id** (uuid, PK)
- **name** (text)
- **sku** (text)
- **unit_price** (numeric)
- **current_stock** (int, default: 0)
- **created_at** (timestamp)

#### inventory_transactions
Inventory movement tracking.
- **inventory_tx_id** (uuid, PK)
- **product_id** (uuid, FK → products)
- **journal_line_id** (uuid, FK → journal_lines)
- **quantity** (int)
- **transaction_type** (text)
- **store_id** (uuid, FK → stores)
- **created_at** (timestamp)

### 8. Cash Management

#### cash_locations
Physical and virtual cash storage locations.
- **cash_location_id** (uuid, PK)
- **company_id** (uuid, FK → companies)
- **store_id** (uuid, FK → stores)
- **location_name** (text)
- **location_type** (text) - vault/cashier/bank
- **location_info** (text)
- **currency_code** (text)
- **bank_account** (text)
- **bank_name** (text)
- **icon** (text)
- **deleted_at** (timestamp)
- **created_at** (timestamp)

#### cash_control
Daily cash reconciliation records.
- **control_id** (uuid, PK)
- **company_id** (uuid, FK → companies)
- **store_id** (uuid, FK → stores)
- **location_id** (uuid, FK → cash_locations)
- **record_date** (date)
- **actual_amount** (numeric)
- **created_by** (uuid, FK → users)
- **created_at** (timestamp)

#### cashier_amount_lines
Detailed cash denomination counts.
- **line_id** (uuid, PK)
- **company_id** (uuid, FK → companies)
- **store_id** (uuid, FK → stores)
- **location_id** (uuid, FK → cash_locations)
- **currency_id** (uuid, FK → currency_types)
- **record_date** (date)
- **denomination_id** (uuid, FK → currency_denominations)
- **quantity** (int)
- **created_by** (uuid, FK → users)
- **created_at** (timestamp)

#### bank_amount
Bank balance tracking.
- **bank_amount_id** (uuid, PK)
- **company_id** (uuid, FK → companies)
- **store_id** (uuid, FK → stores)
- **location_id** (uuid, FK → cash_locations)
- **currency_id** (uuid, FK → currency_types)
- **record_date** (date)
- **total_amount** (numeric)
- **created_by** (uuid, FK → users)
- **created_at** (timestamp)

#### vault_amount_line
Vault transaction records.
- **vault_amount_id** (uuid, PK)
- **company_id** (uuid, FK → companies)
- **store_id** (uuid, FK → stores)
- **location_id** (uuid, FK → cash_locations)
- **currency_id** (uuid, FK → currency_types)
- **debit** (numeric)
- **credit** (numeric)
- **record_date** (date)
- **denomination_id** (uuid, FK → currency_denominations)
- **created_by** (uuid, FK → users)
- **created_at** (timestamp)

### 9. Workforce Management

#### user_salaries
Employee compensation settings.
- **salary_id** (uuid, PK)
- **user_id** (uuid, FK → users)
- **company_id** (uuid, FK → companies)
- **currency_id** (uuid, FK → currency_types)
- **salary_amount** (numeric)
- **salary_type** (text) - monthly/hourly
- **bonus_amount** (numeric)
- **account_id** (uuid, FK → accounts)
- **edited_by** (uuid, FK → users)
- **created_at** (timestamp)
- **updated_at** (timestamp)

#### store_shifts
Shift schedule definitions.
- **shift_id** (uuid, PK)
- **store_id** (uuid, FK → stores)
- **shift_name** (text)
- **start_time** (time)
- **end_time** (time)
- **number_shift** (int) - required staff count
- **is_can_overtime** (bool)
- **is_active** (bool)
- **created_at** (timestamp)
- **updated_at** (timestamp)

#### shift_requests
Employee shift assignments and time tracking.
- **shift_request_id** (uuid, PK)
- **user_id** (uuid, FK → users)
- **shift_id** (uuid, FK → store_shifts)
- **store_id** (uuid, FK → stores)
- **request_date** (date)
- **is_approved** (bool)
- **approved_by** (uuid, FK → users)
- **start_time** (timestamp) - scheduled
- **end_time** (timestamp) - scheduled
- **actual_start_time** (timestamp)
- **actual_end_time** (timestamp)
- **confirm_start_time** (timestamp)
- **confirm_end_time** (timestamp)
- **is_late** (bool)
- **is_extratime** (bool)
- **overtime_amount** (numeric)
- **late_deducut_amount** (numeric)
- **bonus_amount** (numeric)
- **checkin_location** (geography)
- **checkin_distance_from_store** (float)
- **is_valid_checkin_location** (bool)
- **checkout_location** (geography)
- **checkout_distance_from_store** (float)
- **is_valid_checkout_location** (bool)
- **notice_tag** (jsonb)
- **is_reported** (bool)
- **report_time** (timestamp)
- **problem_type** (text)
- **is_problem** (bool)
- **is_problem_solved** (bool)
- **created_at** (timestamp)
- **updated_at** (timestamp)

#### shift_edit_logs
Audit trail for shift modifications.
- **log_id** (uuid, PK)
- **shift_request_id** (uuid, FK → shift_requests)
- **edited_by** (uuid, FK → users)
- **edit_type** (text)
- **old_value** (jsonb)
- **new_value** (jsonb)
- **reason** (text)
- **created_at** (timestamp)

### 10. System Tables

#### spatial_ref_sys
PostGIS spatial reference systems (system table).
- Contains coordinate system definitions for geographic data

## Key Features

### Data Integrity
- Soft delete pattern (is_deleted flags)
- Audit trails (created_by, updated_by, approved_by)
- Timestamp tracking on all tables
- UUID primary keys for distributed systems

### Multi-tenancy
- Company-level isolation
- Store-level segregation
- Role-based access control
- Inter-company transaction support

### Financial Controls
- Double-entry bookkeeping
- Multi-currency support
- Approval workflows
- Document attachments
- Recurring transactions

### Location Services
- GPS tracking for check-in/out
- Store location management
- Distance validation
- PostGIS geographic support

### Advanced Features
- JSONB for flexible data storage
- Template systems for efficiency
- Hierarchical role structure
- Automated depreciation
- Interest calculation
- Inventory tracking

## Database Extensions Used
- **PostGIS** (v3.3.7) - Geographic data
- **pgcrypto** (v1.3) - Encryption
- **uuid-ossp** (v1.1) - UUID generation
- **pgjwt** (v0.2.0) - JWT tokens
- **pg_stat_statements** (v1.10) - Query performance
- **pg_graphql** (v1.5.11) - GraphQL API
- **supabase_vault** (v0.2.8) - Secure storage
- **pg_cron** (v1.6) - Job scheduling

## Notes for AI Understanding

1. **Primary Keys**: All tables use UUID for distributed compatibility
2. **Foreign Keys**: Extensive referential integrity
3. **Soft Deletes**: Most tables support soft deletion
4. **Timestamps**: Consistent created_at/updated_at patterns
5. **Multi-company**: Design supports multiple companies per database
6. **Audit Trail**: Track who created/modified/approved records
7. **Geographic**: PostGIS enables location-based features
8. **Financial**: Complete double-entry accounting system
9. **Flexibility**: JSONB fields for extensible data
10. **Security**: Row-level security compatible design
