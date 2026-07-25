# Storebase ERP Journal SSOT Migration Runbook

> Project: `atkekzwgukdvucqntryo`  
> Baseline inspected: 2026-07-23  
> Status: planning and read-only audit; no production mutation performed

## 1. Objective

Migrate the accounting subsystem so that:

1. `journal_entries` and `journal_lines` are the accounting fact SSOT.
2. `erp_event_catalog` is the ERP event-to-accounting-classification SSOT.
3. `journal_detail_types` is the classification metadata SSOT.
4. Every new journal is created through `insert_journal_with_everything_utc`.
5. Immediate invariants are enforced transactionally; `integrity_check_registry`
   performs detective controls and reconciliation.
6. The accidental `journal_entries.journal_type` column and the duplicate
   `journal_detail_types.erp_event_kind` mapping are removed only after every
   writer, reader, trigger, view, cron job, and external client has migrated.

This is an expand-migrate-contract change. Dropping or renaming the column first
is prohibited.

## 2. Target responsibility model

| Component | Single responsibility |
|---|---|
| `insert_journal_with_everything_utc` | Public posting command boundary |
| `private._journal_write_core` | The only low-level header/line persister |
| Private validation helpers | Company access, period, dimensions, balance, idempotency |
| `erp_event_catalog` | `erp_event_kind -> journal_detail_type` mapping |
| `journal_detail_types` | Labels, family, category, required inputs, active state |
| `journal_entries.journal_detail_type` | Immutable posting-time classification snapshot |
| `fiscal_periods`/period control | Explicit open/closing/closed period state |
| DB constraints and constraint triggers | Prevent invalid committed state |
| `integrity_check_registry` | Detect drift, legacy writes, reconciliation failures |

DRY does not mean one large function. The required structure is one public
command boundary and one persister, composed from small SRP helpers.

### Domain objects

`JournalEntry` is the aggregate root. `JournalLine` cannot be created or changed
as an independent business operation.

A future `PostingCommand` value object should represent:

- command/request ID for idempotency;
- actor and company;
- entry timestamp and company/store scope;
- `erp_event_kind` and source reference;
- header description and optional counterparty/invoice;
- complete journal lines and their accounting dimensions;
- lifecycle references such as the journal being reversed.

The current 15-argument RPC remains during compatibility migration. Changing its
wire contract is a separate release and must not be combined with removing
`journal_type`.

## 3. Production baseline and evidence

### 3.1 Data

At inspection time:

- active journals: 41,822 at the initial snapshot; this count increased during
  the live read-only audit, so release evidence must record its own timestamp;
- active rows with `journal_type`: 131;
- active rows without `journal_type`: 41,691;
- values: `general=74`, `adjustment=50`, `closing=5`, `purchase=1`, `sale=1`;
- active rows without `journal_detail_type`: 0;
- active rows with `erp_event_kind`: 78;
- all 78 active event-bearing rows currently belong to test companies;
- `erp_event_catalog`: 29 events;
- active non-null events missing from the event catalog: 0;
- inactive event mappings used by active journals: 0;
- stored detail differing from `erp_event_catalog`: 3, all in test companies;
- `journal_detail_types`: 60 rows;
- duplicate `journal_detail_types.erp_event_kind` mappings: 2.

The three current event/detail mismatches are all test-company journals:

| Journal | Event | Stored detail | Catalog detail |
|---|---|---|---|
| `89dbb5da-853d-4fe9-be6d-8af0e2e9a087` | `gear_calibration` | `other` | `gearCalibration` |
| `94259831-42d3-4371-b6e7-279d174b5a2f` | `receive` | `other` | `receiveInventory` |
| `c9e16376-0655-47a7-9ff2-fb170d3557bd` | `prepay` | `other` | `prepayVendor` |

These rows must be investigated before backfill. They must not be silently
updated until their original posting context and downstream reports are checked.

The initial all-row shadow also found three real-company, event-null rows where
the stored manual classification differs from line-shape inference:

| Journal | Stored detail | Normalized inferred detail |
|---|---|---|
| `04517b95-f83b-4370-806d-291d007135d0` | `debtOffset` | `other` |
| `8fbe0006-5fd9-41ab-9e1b-dd91becdcf49` | `lend` | `prepaidRent` |
| `a7fe9b62-75f0-421a-845e-b706e0d476c9` | `lend` | `prepaidRent` |

These are not safe backfill candidates. An event-null stored detail can be an
explicit business classification that cannot be reconstructed from account
shape alone. Existing rows must preserve that snapshot while shadow diagnostics
show the inferred alternative separately.

At the later observation point all active journals had `origin = 'manual'`.
Consequently `origin` cannot currently prove whether a classification came from
a user, system event, or inference and must not be used as an authorization or
resolution-provenance SSOT.

### 3.2 `journal_type` function dependencies

Twenty-five ordinary functions contain `journal_type`:

**Private accounting controls**

- `private._opening_write_journal`
- `private.company_last_close_date`
- `private.guard_closed_period`
- `private.journal_cancel_block_reason`

**Posting and lifecycle**

- `public.cancel_journal_with_everything_utc`
- `public.cash_location_delete_v2`
- `public.guard_opening_journal`
- `public.process_all_depreciation`
- `public.run_owner_withdrawal_closing`
- `public.store_commit_opening_ledger`
- `public.trg_require_lines_for_normal_journals`
- `public.validate_je_store_id_required`
- `public.validate_store_id_required`

**Read/API surface**

- `public.cash_ending_get_location_stock_flow`
- `public.get_debt_transactions_v3`
- `public.get_journal_details_by_local_date`
- `public.get_location_stock_flow`
- `public.get_location_stock_flow_utc`
- `public.get_location_stock_flow_v2`
- `public.get_location_stock_flow_v2_utc`
- `public.get_transaction_by_journal_id`
- `public.get_transaction_filter_options`
- `public.get_transaction_history`
- `public.get_transaction_history_utc_v2`
- `public.rpc_txn_history_summary`

The legacy parameter `p_journal_type` is part of both transaction-history RPC
contracts. It cannot be silently reinterpreted.

### 3.3 Column-bound database objects

PostgreSQL catalog dependencies on the physical column are:

**Triggers**

- `journal_entries.trg_guard_opening_journal`
- `journal_entries.trg_validate_normal_journal_has_lines`

**Views**

- `v_integrity_closed_period_violation`
- `v_integrity_opening_shape_bad`
- `v_integrity_opening_template_null`
- `v_integrity_pre_opening_txn`
- `v_journal_entries_with_attachments`

The distinction matters:

- column-bound objects will block `DROP COLUMN` immediately;
- PL/pgSQL/SQL function bodies and external clients may fail only when executed.

Both classes require separate release gates.

### 3.4 Writer topology

The functions currently performing direct `journal_entries` and/or
`journal_lines` inserts are:

- `private._journal_write_core`
- `public.cancel_journal_with_everything_utc`
- `public.cash_location_delete_v2`
- `public.create_corresponding_journal`
- `public.create_mirror_journal_for_counterparty_utc`
- `public.process_all_depreciation`
- `public.run_owner_withdrawal_closing`

External callers of `_journal_write_core`, excluding the core definition itself:

- `private._opening_write_journal`
- `public.insert_journal_system`
- `public.insert_journal_with_everything_utc`
- `public.insert_salary_with_journals`
- `public.pay_employee_salary_all`

Fifteen business functions already call the canonical writer:

- `create_deferred_expense`
- `create_past_expense`
- `create_transaction_from_template`
- `fn_confirm_journal_draft`
- `fn_cost_layer_decrease`
- `fn_cost_layer_increase`
- `fn_inventory_post_journal`
- `inventory_create_invoice_v8`
- `inventory_import_excel_with_journal_v1`
- `inventory_import_pos_with_journal_v1`
- `inventory_refund_invoice_v7`
- `inventory_rollback_session_v3`
- `inventory_submit_session_v7`
- `record_inventory_impairment_v3`
- `record_unearned_revenue`

`create_corresponding_journal` appears legacy but must not be removed until
external usage evidence proves it is unused.

### 3.5 Active cron chains

| Job | Schedule | Current chain | Migration impact |
|---|---|---|---|
| `year-end-closing` | `0 0 1 1 *` | `run_year_end_closing_cron -> run_owner_withdrawal_closing -> direct INSERT` | Must migrate before writer lock-down |
| `monthly-depreciation-v2` | `0 0 1 * *` | `post_due_depreciation -> insert_journal_system -> _journal_write_core` | Must move to canonical writer |
| `monthly-prepaid-amortization` | `10 0 1 * *` | `post_due_prepaid_amortization -> insert_journal_system -> _journal_write_core` | Must move to canonical writer |
| `monthly-deferred-amortization` | `20 0 1 * *` | `post_due_deferred_amortization -> insert_journal_system -> _journal_write_core` | Must move to canonical writer |
| `integrity-journal-daily` | `0 21 * * *` | `fn_integrity_journal_check_run -> fn_integrity_run` | Add migration gates before cutover |
| `erp-recon-daily` | `10 21 * * *` | `fn_erp_recon_check_run` | Regression gate |

Cron idempotency must use database keys, not descriptions. Description and date
matching are not a sufficient concurrency control.

### 3.6 Live usage and permissions

Statistics since server start `2026-03-04T14:16:45Z` prove the legacy path is
live:

- `validate_je_store_id_required`: 99,495 calls;
- `validate_store_id_required`: 7,226;
- `trg_require_lines_for_normal_journals`: 3,349;
- `get_location_stock_flow_v2_utc`: 2,658;
- `guard_opening_journal`: 1,513;
- `rpc_txn_history_summary`: 764;
- `get_transaction_history_utc_v2`: 353;
- `guard_closed_period`: 245;
- `_opening_write_journal`: 32;
- `_journal_write_core`: 65;
- `insert_journal_with_everything_utc`: 60.

Zero calls in this counter are not proof that a routine is unused.

Permissions:

- `anon` and `authenticated` have no `USAGE` on `private`;
- `service_role` has `USAGE` on `private`;
- `_journal_write_core` has effective `EXECUTE` for `PUBLIC`, `anon`,
  `authenticated`, and `service_role`;
- `insert_journal_system` is executable by `service_role`;
- the canonical writer is executable by `PUBLIC`, `anon`, `authenticated`, and
  `service_role`.

The missing `private` schema usage currently limits normal clients, but it is not
a sufficient single-writer boundary.

### 3.7 Release 0 detector baseline

The draft migration checks were executed read-only with `p_test_mode=false`:

| Detector | Real-company baseline |
|---|---:|
| Non-null event missing from catalog | 0 |
| Inactive event used | 0 |
| Event/detail mismatch | 0 |
| Missing/inactive detail metadata | 0 |
| Duplicate detail-table event mappings | 2 |
| Active legacy `journal_type` rows | 116 |
| Direct writers outside the approved core | 6 |
| Core bypass callers outside the canonical writer | 4 |
| `journal_type` function dependencies | 25 |
| `journal_type` column-bound dependencies | 7 |
| Unsafe core EXECUTE roles | 4 |
| Operational role/table DML combinations | 2 |

Test-company mode contains 15 additional legacy `journal_type` rows and the
three event/detail mismatches listed above. Test data is not excluded from the
final schema-removal gate because its functions and constraints share the same
production schema.

## 4. Non-negotiable accounting invariants

The following must be enforced before commit, not only detected later:

1. At least two active lines.
2. Each line has exactly one positive side: debit XOR credit.
3. Sum of debits equals sum of credits at currency precision.
4. Header company owns every account, store, counterparty, cash location, debt,
   asset, invoice, and related source object.
5. Required and forbidden accounting dimensions follow account metadata.
6. Entry timestamp resolves to a valid fiscal period.
7. Closed-period posting, update, cancellation, and soft deletion obey the
   explicit period policy.
8. A source event/request cannot create duplicate journals under retries or
   concurrency.
9. The event exists and is active; its detail type exists and is active.
10. A committed journal aggregate cannot be partially written.
11. Posted journal facts are corrected through reversal, not destructive edits.
12. Cancellation and mirror relationships are bidirectionally consistent.

`integrity_check_registry` verifies that these controls remain effective and
detects cross-domain drift. It is not a replacement for transactional controls.

## 5. Release sequence

Each release is independently deployable and reversible until the final column
drop.

### Release 0 — Freeze the baseline and add observability

**Problem**

There is no complete migration-specific detector for classification drift,
writer bypasses, or permissions.

**Change**

- Save the read-only preflight output with a timestamp.
- Add disabled-first integrity checks for:
  - non-null event missing/inactive in `erp_event_catalog`;
  - stored detail differing from event catalog;
  - active journal with inactive/missing detail metadata;
  - new non-null `journal_type`;
  - direct journal writers outside the approved persister;
  - callers bypassing the canonical writer;
  - unsafe core/table privileges.
- Record GL fingerprints by company, period, account, store, and currency.
- Record current RPC usage from application logs and Edge Functions.

Live runner constraints confirmed on 2026-07-23:

- registry `severity` accepts only `high`, `medium`, or `low`;
- `fn_integrity_run(p_test_mode)` executes only `enabled=true` rows and binds
  `p_test_mode` as `$1`;
- a `count_sql` error is converted to `broken_count=-1`;
- the daily runner calls `fn_integrity_run(false)`, so cron monitors real
  companies;
- `is_baseline=true` does **not** suppress daily violation logging.

Consequently, the first activation wave contains only production-mode checks
whose approved baseline is zero. Checks with known non-zero baselines remain
disabled and are measured through the read-only preflight until they reach zero
or a separately reviewed baseline-aware trend runner exists.

**Gate**

- All checks execute without `CHECK_ERROR`.
- Baselines and expected exceptions are documented.
- The transactional dry run ends in `ROLLBACK` and leaves all 12 checks disabled.
- The first activation wave returns exactly four production rows, all zero.
- No application code change yet.

**Rollback**

Disable the new checks. No accounting behavior changes.

### Release 1 — Establish the classification SSOT

**Problem**

`fn_infer_journal_detail_type` uses the duplicate
`journal_detail_types.erp_event_kind` mapping and a line-by-line trigger.

**Change**

- Add owner-only SRP lookup, fail-closed resolver, precedence helper, and
  read-only shadow resolver under new `private.*_v2` names.
- Resolution priority:
  1. explicit active `erp_event_kind` mapping;
  2. explicit validated manual detail, if manual posting policy allows it;
  3. whole-journal line-shape inference for manual journals only;
  4. reject unresolved system events instead of silently using `other`.
- Keep `journal_type` untouched.
- Keep `fn_infer_journal_detail_type`, the current line trigger, and the
  canonical writer byte-identical during this additive release.
- Run `erp_journal_release1_verification_readonly.sql` before any production
  path is switched.
- Place the current line trigger in compare-only mode only in a later,
  separately reversible writer-integration release.

**Gate**

- Resolver tests cover all 29 catalog events.
- Three test event mismatches are explained and resolved by an approved data
  correction plan.
- Three real-company manual/inference differences are preserved as historical
  snapshots unless business evidence explicitly approves a correction.
- No new event/detail mismatch over an observation window.

**Rollback**

Drop only the four additive private `_v2` functions in reverse dependency
order. The old resolver and trigger never stopped serving production, so no
column restoration or API rollback is required.

### Release 2 — Make the canonical writer complete

**Problem**

The canonical writer cannot be the only boundary until it supports user,
system-cron, opening, closing, salary, cancellation, and mirror contexts safely.

The current core and mirror period selector is a P0 prerequisite: it matches
only the posting date and does not scope the period through
`fiscal_years.company_id`. The 2026-07-23 read-only baseline found 39,039 active
non-draft journals assigned to another company's period, 2,762 null periods,
and 25 date-out-of-range assignments. The current selector simulation selected
the wrong company for all 1,159 distinct active company/date pairs.

The company-scoped target currently has incomplete calendar coverage: 7,117
journals have exactly one candidate and 34,725 have none. For 2026 real-company
journals, only 132 of 33,967 are covered, and only four of nine real companies
with active journals have a period covering 2026-07-23. Switching directly to
fail-closed resolution would therefore interrupt valid business traffic.

**Change**

- Split Release 2A from the remaining writer work:
  - define the company fiscal-calendar template SSOT;
  - provision current/next-year periods through onboarding and annual rollover;
  - add a company-scoped, exactly-one period resolver;
  - shadow it against existing calls;
  - fail closed on missing or overlapping periods;
  - do not repair historical rows in the same release.
- Preserve the existing public signature for app compatibility.
- Add private SRP helpers for:
  - actor/company authorization;
  - system-session authorization;
  - idempotency claim;
  - event/detail resolution;
  - period policy;
  - line normalization and dimension ownership;
  - balance and currency rounding;
  - post-write side effects.
- Determine the final detail once from the complete line set before header/line
  persistence.
- Ensure all helper work is in one transaction.
- Require a reserved system actor only when `session_user` is an explicitly
  trusted database maintenance role. Never trust a client-supplied
  `p_created_by` to select system mode.

**Gate**

- No new journal can reference a period owned by another company.
- Every allowed company/accounting-date input has exactly one prepared period.
- Golden-case tests and failure atomicity tests pass.
- Existing 15 canonical callers produce identical accounting fingerprints.
- Retry/concurrency tests return the same journal or a controlled duplicate
  result.

**Rollback**

Restore the prior canonical function definition only if the complete write
freeze/rollback decision is approved; returning to a known cross-company period
selector is not a normal rollback. Additive helpers can be dropped independently.
Historical period repair, when approved, has its own old/new mapping and rollback.

### Release 3 — Migrate writer bypasses

Migrate in this order:

1. `insert_journal_system` callers:
   - depreciation;
   - prepaid amortization;
   - deferred amortization.
2. Salary core callers:
   - `insert_salary_with_journals`;
   - `pay_employee_salary_all`.
3. Opening:
   - `store_commit_opening_ledger`;
   - `private._opening_write_journal`.
4. Direct automated writers:
   - owner withdrawal closing;
   - cash-location write-off;
   - legacy depreciation;
   - counterparty mirror.
5. Cancellation reversal creation.
6. `create_corresponding_journal`, after usage status is resolved.

Cancellation and closing remain separate orchestration commands, but the
reversal/closing journal aggregate must be created by the canonical writer.

**Gate after every migrated caller**

- Header, lines, dimensions, detail, source, and lifecycle links match expected
  output.
- GL fingerprint is unchanged.
- The relevant cron/business flow passes retry and failure tests.
- No direct writer call is observed for that path.

**Rollback**

Revert only that caller to its prior implementation. Do not combine all caller
migrations into one release.

### Release 4 — Separate opening, closing, and adjustment policies

**Problem**

`journal_type` mixes classification with validation exemptions and fiscal-period
state.

**Change**

- Opening identity comes from opening events/detail family.
- Closing journal identity comes from `closingEntry`; period state comes from an
  explicit fiscal-period record.
- Adjustment identity comes from detail metadata and does not bypass balance,
  line, ownership, or store-scope rules.
- Replace description-based close/idempotency logic with source keys.
- Enforce closed-period policy on INSERT, UPDATE, cancellation, and soft delete.

Do not remove `journal_type` in this release. During transition, compare old and
new policy decisions and log differences.

**Gate**

- Opening and year-end closing scenario suites pass.
- Backdated mutation and cross-close reversal edge cases pass.
- Old/new policy decisions have zero unexplained differences.

### Release 5 — Migrate readers and API contracts

**Change**

- Add new filters/fields using:
  - `journal_detail_type`;
  - detail family/category;
  - `erp_event_kind`.
- Preserve old RPC signatures as compatibility adapters.
- Migrate the five column-bound views and two column-bound triggers.
- Update every one of the 25 functions.
- Update application, Edge Function, BI, and report clients.
- Do not silently change the meaning of `p_journal_type`.

**Gate**

- Old and new application versions pass smoke tests.
- Database function usage and app telemetry show no legacy field/filter use for
  the agreed observation period.
- Static catalog scan shows no remaining function or object dependency.

**Rollback**

Restore adapters/read definitions. The legacy column still exists.

### Release 6 — Lock the writer boundary

**Change**

- Revoke direct execution of `_journal_write_core` from all non-owner roles,
  including `service_role`.
- Remove `insert_journal_system` after its callers reach zero.
- Revoke direct `INSERT/UPDATE/DELETE` on journal facts from operational service
  roles after all services migrate.
- Retain only the minimal public RPC grants required by the app.

**Gate**

- Direct core calls fail for app and service roles.
- Every approved app, cron, opening, salary, inventory, cancellation, and closing
  path succeeds through the canonical boundary.
- Security drift check reports zero violations.

### Release 7 — Observe and prove zero legacy use

Minimum gates:

- no new `journal_type` value;
- no non-null event missing/inactive in the catalog;
- no event/detail mismatch;
- no unapproved direct writer or core caller;
- no legacy RPC/filter use;
- all accounting integrity and ERP reconciliation checks pass;
- all relevant cron jobs have successful runs;
- company/period/account/store/currency GL fingerprints are unchanged.

Absence from `pg_stat_user_functions` alone is not evidence. Use application
telemetry, Edge Function source search, API gateway logs, and an observation
window spanning monthly and annual jobs or explicit dry-run coverage.

### Release 8 — Contract and remove legacy columns

Only after Release 7 is signed off:

1. take a fresh schema and accounting snapshot;
2. recreate/remove the five dependent views with their new contracts;
3. recreate/remove the two dependent triggers;
4. verify all 25 function definitions are clean;
5. verify external usage is zero;
6. drop `journal_entries.journal_type`;
7. remove `journal_detail_types.erp_event_kind` and
   `uq_jdt_erp_event_kind`;
8. rerun all preflight and accounting verification;
9. update the old journal guides.

The column drop is a separate maintenance release. Its rollback requires
re-adding and backfilling a column, so it must not be bundled with behavioral
changes.

## 6. Verification matrix

| Area | Required cases |
|---|---|
| Double entry | balanced, unbalanced, one-sided zero, negative value, rounding |
| Idempotency | sequential retry, concurrent retry, same source/different event |
| Ownership | cross-company account/store/cash/debt/asset/counterparty injection |
| Periods | open, closing, closed, backdate, reversal across close, soft delete |
| Classification | every catalog event, inactive/missing event/detail, manual fallback |
| Scope | store journal, company-wide closing, line/header store mismatch |
| Lifecycle | draft confirm, approval, cancellation, cancellation retry, mirror |
| Currency/time | base/foreign currency, precision, UTC boundary, company timezone, DST |
| Cron | rerun, overlapping execution, partial failure, month/year boundary |
| Reporting | GL, trial balance, BS, P&L, cash, debt, fixed asset, inventory recon |
| Compatibility | old app, new app, Edge Functions, service jobs |
| Security | anon, authenticated, service role, DB owner, direct core/table attempts |

## 7. Definition of done

- [ ] One public posting command boundary exists.
- [ ] One low-level header/line persister exists.
- [ ] Every writer and cron path uses the canonical boundary.
- [ ] The core is executable only by its owner/canonical boundary.
- [ ] Direct journal table DML is unavailable to operational roles.
- [ ] Event-to-detail mapping has one SSOT.
- [ ] Transactional invariants and detective controls are separated.
- [ ] Opening, closing, adjustment, and period state are separate concepts.
- [ ] All reader APIs and external clients use the new contract.
- [ ] Static dependencies and observed legacy use are zero.
- [ ] Accounting fingerprints and reconciliation checks pass.
- [ ] `journal_type` and the duplicate event mapping are removed.
- [ ] Current documentation matches the production contract.
