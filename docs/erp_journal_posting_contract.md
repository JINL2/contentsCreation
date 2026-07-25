# Storebase ERP Journal Posting Contract

> Project: `atkekzwgukdvucqntryo`  
> Live schema inspected: 2026-07-23  
> Status: target contract and migration TODO; no production mutation performed

## 1. Decision summary

The target is not one giant stored procedure. It is:

1. one public journal-posting boundary:
   `public.insert_journal_with_everything_utc`;
2. one private aggregate persister:
   `private._journal_write_core`;
3. small private policy and validation helpers with one responsibility each;
4. `erp_event_catalog` as the only
   `erp_event_kind -> journal_detail_type` mapping;
5. `journal_detail_types` as classification metadata;
6. `journal_entries.journal_detail_type` as the immutable classification
   snapshot recorded at posting time;
7. explicit period/lifecycle state instead of `journal_type`;
8. `integrity_check_registry` as detective monitoring, not the posting engine.

`journal_entries.journal_type` must remain during compatibility migration and be
removed only after every database and external dependency is proven migrated.

## 2. Why this structure is necessary

### Problem

Journal creation currently has several competing paths:

- the canonical public writer;
- `insert_journal_system`;
- direct calls to `private._journal_write_core`;
- direct `INSERT` into `journal_entries` and `journal_lines`;
- post-insert header/line updates that attach classification or lifecycle data.

Classification is also split:

- `erp_event_catalog` maps ERP events to details;
- `journal_detail_types.erp_event_kind` duplicates two mappings;
- a line-level trigger recalculates and overwrites the header detail after every
  line insert;
- `journal_type` is used for opening, closing, adjustment, sales, purchases,
  generic labels, and validation exemptions.

### Why it is a problem

- **DRY violation:** the same business fact has more than one mapping or writer.
- **SSOT violation:** a reader cannot know which column/table is authoritative.
- **SRP violation:** the core both validates, persists, creates subsidiary
  records, and performs cross-company side effects.
- **Atomicity risk:** post-insert updates leave a window where the aggregate is
  incomplete and allow future callers to forget a required update.
- **Security risk:** the private core currently has `EXECUTE` granted to
  `PUBLIC`; the public writer also has a `PUBLIC` grant.
- **Accounting risk:** direct writers can omit period, currency, store,
  classification, source, idempotency, or lifecycle checks.
- **Extensibility risk:** every new module must understand internal journal table
  details instead of submitting one domain command.

### Solution

Treat a journal as one aggregate:

```text
PostingCommand
  -> authenticate and authorize
  -> validate command and source identity
  -> resolve classification once
  -> validate period and lifecycle policy
  -> normalize and validate all lines
  -> persist header + lines + required subsidiary links atomically
  -> return a stable PostingResult
```

Specialized business workflows remain orchestrators. For example, payroll may
create an employee salary record and submit several posting commands, but it
must not know how to insert journal headers or lines.

### Verification

- Catalog scan finds exactly one approved low-level journal persister.
- Runtime telemetry finds all journal creation through the canonical boundary.
- Every successful result is balanced, classified, dimensionally valid, and
  traceable to its source.
- Every failure rolls back the full aggregate and its subsidiary effects.
- Replaying the same source/request does not create a second posting.

### TODO

- [ ] Approve this responsibility model.
- [ ] Freeze the current RPC signature as compatibility contract v1.
- [ ] Implement the JSON command contract internally before exposing it
  externally.
- [ ] Migrate callers one business workflow at a time.
- [ ] Revoke bypass permissions only after zero-use proof.

## 3. Domain model

### 3.1 Aggregate root

`JournalEntry` is the aggregate root. A `JournalLine` cannot be created,
modified, or deleted as an independent business operation.

Aggregate invariants:

- at least two economically meaningful lines unless an explicitly documented
  special policy proves otherwise;
- total debit equals total credit using the company currency precision;
- debit and credit are non-negative;
- a line cannot have both a positive debit and a positive credit;
- account, store, cash location, counterparty, asset, prepaid, inventory, and
  salary dimensions belong to the allowed company/store scope;
- the posting date belongs to one unambiguous fiscal period;
- a closed period cannot be changed through insert, update, soft delete, or
  reversal unless an explicit controlled reopening policy permits it;
- an ERP event is active and maps to one active detail;
- system postings have a unique source identity;
- reversal links are one-to-one and immutable.

### 3.2 Classification objects

| Object | Responsibility |
|---|---|
| `ErpEventKind` | Business event identity such as `depreciation` |
| `erp_event_catalog` | Active event and its target detail |
| `JournalDetailType` | Accounting/UI classification metadata |
| `journal_entries.journal_detail_type` | Posting-time classification snapshot |
| `journal_entries.erp_event_kind` | Optional originating ERP event |
| `source_ref_type + source_ref_id` | Originating business object identity |

The snapshot column is not a DRY violation. Catalog metadata can evolve, while a
posted journal must retain the classification used when it was recorded. The
duplicate mapping in `journal_detail_types.erp_event_kind` is the DRY violation.

For new postings, classification resolution has this precedence:

1. an active ERP event mapping, with no manual override;
2. an active, policy-allowed explicit manual detail when there is no event;
3. whole-command line-shape inference when neither of the above is present;
4. `other` only as a normalized fallback for an unresolved manual shape;
5. rejection for every unresolved system event.

Existing event-null rows retain their stored detail as a legacy posting
snapshot. A shadow resolver may expose a different line-shape inference for
diagnosis, but it must not overwrite the historical classification.

The live audit found all active rows reporting `origin = 'manual'`. Therefore
`origin` is not a reliable authorization signal or classification-provenance
source in the current data.

### 3.3 Lifecycle objects

Classification and lifecycle must be independent:

| Concern | Target representation |
|---|---|
| Opening identity | opening `erp_event_kind` and opening detail family |
| Closing identity | `closing` event / `closingEntry` detail |
| Fiscal period state | explicit open/closing/closed state owned by period control |
| Manual adjustment | adjustment detail metadata/policy |
| Reversal | `cancels_journal_id` and `cancellation_journal_id` |
| Soft deletion | tightly controlled lifecycle operation, not classification |

The live `fiscal_periods` table currently has dates but no `status` column.
Period closure is therefore not yet represented by that table itself. The
migration must first identify the present close-state SSOT and then either
formalize it or add a dedicated period-control object. Do not add a second
status source blindly.

## 4. Target `PostingCommand`

The current positional RPC stays available as a v1 adapter. Internally it should
construct this command:

```json
{
  "command_id": "uuid",
  "company_id": "uuid",
  "store_id": "uuid",
  "actor": {
    "mode": "user",
    "user_id": "uuid"
  },
  "posting_at_utc": "2026-07-23T00:00:00Z",
  "description": "string",
  "classification": {
    "erp_event_kind": "expense_accrual",
    "manual_detail_type": null
  },
  "source": {
    "type": "past_expense",
    "id": "uuid",
    "request_id": "uuid"
  },
  "header_dimensions": {
    "counterparty_id": null,
    "invoice_id": null
  },
  "lifecycle": {
    "operation": "post",
    "reverses_journal_id": null,
    "reason": null
  },
  "lines": [
    {
      "account_id": "uuid",
      "debit": "100.00",
      "credit": "0",
      "description": "string",
      "dimensions": {
        "store_id": "uuid",
        "counterparty_id": null,
        "cash_location_id": null,
        "fixed_asset_id": null,
        "prepaid_id": null,
        "inventory_impairment_id": null,
        "employee_record_salary_id": null
      },
      "extensions": {}
    }
  ],
  "options": {
    "expected_currency_id": "uuid",
    "allow_manual_detail": false
  }
}
```

### 4.1 Contract rules

- UUIDs are passed as UUID values in the internal contract, not `text` values
  with `''` and `'null'` sentinels.
- Monetary values are numeric strings at an external JSON boundary and
  `numeric` internally; never binary floating point.
- `actor.user_id` is derived from the trusted session for user mode. A
  client-supplied `created_by` is attribution data, not authorization proof.
- System mode is allowed only for an explicitly trusted database/service
  identity and an allowed workflow.
- `command_id` protects request retries. Source identity protects business-event
  duplication. They solve different problems and both are required.
- System events require `erp_event_kind`, source type, and source ID.
- Manual posts may omit an ERP event but must resolve to an allowed manual
  detail from the complete line shape.
- The complete line set is supplied before any persistent header/line insert.
- Lifecycle links are part of the command, not post-insert patches.

## 5. Classification policy

### Problem

`trg_journal_lines_fill_detail_type` fires `AFTER INSERT` for each line and
updates the journal header each time. Its resolver may use duplicated metadata
and normalizes unknown values to `other`.

### Why it is a problem

- A header is repeatedly mutated while its aggregate is still being built.
- Classification can depend on line insertion order.
- An unknown system event can be hidden as `other`.
- Specialized writers can overwrite classification after insertion.
- A failed or partial migration can silently change reporting categories.

### Solution

Resolve exactly once before persistence, using this precedence:

1. active `erp_event_catalog` mapping when `erp_event_kind` is present;
2. explicitly supplied active manual detail when the posting policy allows it;
3. deterministic whole-journal inference for manual posts only;
4. reject unresolved system events;
5. use `other` only for an explicitly approved manual fallback, never as an
   implicit repair for a known system event.

The resolver returns:

```json
{
  "journal_detail_type": "accrueExpense",
  "resolution": "erp_event_catalog",
  "catalog_version": null
}
```

The existing line trigger first becomes compare-only telemetry, then is removed.
It must not remain as a second writer of classification.

### Verification

- All 29 live catalog events resolve to their catalog detail.
- The two non-null `journal_detail_types.erp_event_kind` rows are not consulted.
- The three existing test-company mismatches are explicitly reviewed.
- Randomizing line order produces the same manual classification.
- Unknown or inactive system events fail with a stable error code.
- No header classification changes after persistence.

### TODO

- [ ] Implement `private.resolve_journal_detail_type(command, normalized_lines)`.
- [ ] Add resolver golden tests for all active events and all detail families.
- [ ] Add compare-only logging against the current resolver.
- [ ] Investigate the three test-company mismatch rows.
- [ ] Remove the line trigger after the comparison gate passes.
- [ ] Remove `journal_detail_types.erp_event_kind` only in the final contract
  release.

## 6. Writer architecture and SRP boundaries

The public boundary orchestrates these private components:

| Helper | One responsibility |
|---|---|
| `authorize_posting_actor` | Resolve trusted actor and allowed mode |
| `verify_company_access` | Company membership/role check |
| `claim_posting_idempotency` | Command/source concurrency gate |
| `resolve_posting_period` | Resolve one period and enforce period state |
| `resolve_journal_detail_type` | Resolve classification once |
| `normalize_posting_lines` | Convert wire values to typed normalized lines |
| `validate_posting_dimensions` | Company/store/dimension ownership |
| `validate_posting_balance` | Debit/credit and currency precision |
| `_journal_write_core` | Persist the approved aggregate |
| workflow orchestrator | Create/update non-journal business objects |

`_journal_write_core` should accept a validated internal command or normalized
record. It should not expose a public wire contract.

Side effects such as debts, fixed assets, prepaid schedules, and mirrors must
either:

- be created inside the same transaction from normalized line extensions; or
- be owned by a workflow orchestrator that submits a posting command and links
  the resulting journal atomically.

They must not require arbitrary callers to update journal facts afterward.

## 7. Authentication and authorization contract

### User mode

- `auth.uid()` must be present.
- Session user, requested company, and allowed business feature must agree.
- `p_created_by` cannot impersonate another user.
- The user can call only the public compatibility RPC or its future command
  endpoint.

### System mode

- Only an allowlisted trusted execution identity can select system mode.
- The business workflow is allowlisted.
- A stable system actor may be stored for attribution, but it is not the proof
  of authority.
- Event and source identity are mandatory.

### Target grants

- no `PUBLIC EXECUTE` on the public posting RPC;
- no `PUBLIC EXECUTE` on private helpers;
- no operational-role execution of `_journal_write_core`;
- no direct journal table DML for operational roles, including
  `service_role`, after caller migration;
- minimum explicit RPC grants per trusted role.

Revocation is a late migration step. Applying it before caller migration would
break cron and application flows.

## 8. Stable result and error contract

### Success

```json
{
  "ok": true,
  "journal_id": "uuid",
  "command_id": "uuid",
  "idempotency": "created",
  "journal_detail_type": "accrueExpense",
  "erp_event_kind": "expense_accrual",
  "source_ref_type": "past_expense",
  "source_ref_id": "uuid"
}
```

A retry may return the same journal with `"idempotency": "existing"`.

### Failure

Use stable machine codes and separate human messages:

| Code | Meaning |
|---|---|
| `AUTH_REQUIRED` | No trusted actor |
| `COMPANY_ACCESS_DENIED` | Actor cannot act for company |
| `POSTING_MODE_DENIED` | Caller cannot use requested mode |
| `STORE_REQUIRED` | Required store missing |
| `STORE_SCOPE_INVALID` | Store does not belong to company |
| `SOURCE_ID_REQUIRED` | System event lacks source identity |
| `ERP_EVENT_UNKNOWN` | Event missing or inactive |
| `DETAIL_TYPE_INVALID` | Manual detail missing/inactive/disallowed |
| `PERIOD_NOT_FOUND` | Posting date has no unambiguous period |
| `PERIOD_CLOSED` | Operation violates closed-period policy |
| `LINES_REQUIRED` | No valid lines |
| `ACCOUNT_INVALID` | Account missing/inactive/out of scope |
| `DIMENSION_REQUIRED` | Account requires a missing dimension |
| `DIMENSION_SCOPE_INVALID` | Dimension ownership mismatch |
| `DEBIT_CREDIT_INVALID` | Negative or dual-sided line |
| `JOURNAL_UNBALANCED` | Rounded totals differ |
| `DUPLICATE_SOURCE` | Source already posted incompatibly |
| `IDEMPOTENCY_CONFLICT` | Request ID reused with different payload |
| `REVERSAL_NOT_ALLOWED` | Target lifecycle prevents reversal |
| `REVERSAL_ALREADY_EXISTS` | Target already has a reversal |

Do not make applications parse Korean or English exception text to determine
behavior.

## 9. Current workflow compatibility matrix

| Workflow | Current behavior | Gap before canonical migration |
|---|---|---|
| General app posting | Calls canonical RPC/core | Preserve positional v1 adapter |
| Deferred/past expense | Calls canonical RPC with event/source | Mostly representable; standardize result/errors |
| Inventory posting | Calls canonical RPC for engaged mode | Remove remaining system/direct fallback and post-line link updates |
| Salary | Calls core directly several times | Add event/source/group metadata and submit commands |
| Opening | Calls core then updates `journal_type`, detail, and flow | Command must carry opening event/detail and permitted display metadata |
| Prepaid amortization | Calls `insert_journal_system`, then stamps lines | Pass prepaid dimension in command |
| Depreciation | Direct header/line insert | Pass asset dimension and depreciation event/source |
| Owner withdrawal closing | Direct insert, null store, description idempotency | Add company-scope closing policy and source-based idempotency |
| Cash-location delete writeoff | Direct insert with `adjustment` | Add writeoff event/detail and perform delete orchestration atomically |
| Counterparty mirror | Direct insert | Model mirror/source/link metadata in command |
| Cancellation | Direct reversal header/line copy and link updates | Add reversal operation while retaining cancellation orchestration |

### Critical compatibility notes

- The current core requires `store_id`, but closing currently posts at company
  scope with `store_id = NULL`. The command needs an explicit scope policy; do
  not weaken store validation for every posting.
- Salary produces multiple linked journals. One command creates one journal;
  payroll remains an orchestrator that submits a command group under one source.
- Prepaid and impairment workflows currently stamp line foreign keys after
  posting. These dimensions must move into the line command.
- Opening currently updates classification after posting. It must submit an
  opening event at insert time.
- Closing currently detects duplicates using a description marker. Replace it
  with a unique source identity.
- Cash deletion combines writeoff posting, location deletion, and template
  deactivation. Keep that business transaction, but delegate aggregate creation
  to the canonical writer.

## 10. Period and lifecycle control

### Problem

`journal_type` currently helps identify opening/closing and influences guards,
while the inspected `fiscal_periods` record has no lifecycle status.

The live canonical core and counterparty mirror also select a fiscal period by
date without joining `fiscal_years` or filtering its `company_id`. Read-only
measurement on 2026-07-23 found 39,039 active non-draft journals assigned to a
period owned by another company, 2,762 with no period, and 25 whose accounting
date is outside the assigned period. Replaying the current selector for 1,159
distinct active company/date pairs selected the wrong company's period in all
1,159 cases.

A company-scoped lookup does not yet resolve every date: only 7,117 of the
41,842 active non-draft journals have exactly one company-owned candidate;
34,725 have none and none are ambiguous. In 2026, only 132 of 33,967 real-company
journals have a company calendar match. Only four of nine real companies with
active journals have a period covering 2026-07-23.

### Why it is a problem

Classification cannot safely act as the period lock. A closing journal records
an accounting event; it does not by itself define whether all dates in a period
are mutable.

### Solution

First discover and name the current close-state SSOT. Then formalize one model:

```text
PeriodControl
  company_id
  period_id
  state: open | closing | closed | reopened
  closed_at
  closed_by
  close_run_id
  reopened_at
  reopened_by
  reason
```

The exact table may be an extension of an existing close-control table rather
than a new table. The important rule is one state owner.

Before lifecycle refactoring, add a company-scoped resolver that joins
`fiscal_periods -> fiscal_years`, filters the requested company, and requires
exactly one date match. Zero matches and multiple matches are posting errors;
the writer must never use `ORDER BY ... LIMIT 1` to hide either condition.
Preventing new assignments and repairing historical assignments are separate
releases because the latter can change period reports and requires accounting
approval.

The resolver cannot be switched into the writer until fiscal-calendar coverage
is provisioned. Company onboarding creates the approved current fiscal year and
periods atomically, and an annual rollover workflow creates the next fiscal
year before it is needed. The writer validates an existing calendar; it never
invents one or assumes January-to-December periods.

All mutations consult period control:

- post;
- update permitted metadata;
- cancel/reverse;
- soft delete;
- opening replacement;
- automated cron posting.

### Verification

- Boundary dates map to exactly one period.
- The period's fiscal-year company equals the journal company.
- Backdated insert/update/delete/reversal fails in a closed period.
- Reopening is authorized and audited.
- A closing run is idempotent under concurrent retries.
- Opening replacement cannot invalidate assets/debts that already have
  downstream activity.

### TODO

- [ ] Inventory every close-state table/function and choose the existing SSOT.
- [ ] Ship the company-scoped period guard as Release 2A before writer refactoring.
- [ ] Establish the company fiscal-calendar template SSOT.
- [ ] Provision approved 2026 coverage for the five real companies not covering
      the inspection date.
- [ ] Add onboarding and annual-rollover coverage controls.
- [ ] Produce a candidate-period and reporting-impact report for the 39,039
      historical cross-company assignments.
- [ ] Investigate 2,762 null periods and 25 out-of-range assignments.
- [ ] Add a period-state decision table and approval matrix.
- [ ] Replace `journal_type` checks in both dependent triggers and all functions.
- [ ] Replace description-based close idempotency with source keys.
- [ ] Test year boundary, timezone boundary, leap day, and reopened periods.

## 11. Verification strategy

### Static verification

- schema dependency scan for `journal_type`;
- function-source scan for direct `INSERT/UPDATE/DELETE`;
- grant scan for public/private writers and journal facts;
- trigger/view/index/constraint inventory;
- app, Edge Function, BI, and report repository search.

### Transactional tests

- valid user/system/manual/opening/closing/reversal postings;
- empty, one-sided, negative, dual-sided, and unbalanced lines;
- missing/inactive/cross-company accounts and dimensions;
- event/detail conflicts;
- missing/overlapping fiscal periods;
- closed-period mutations;
- duplicate request and duplicate source under concurrency;
- forced exception after each side effect to prove rollback;
- cancellation after settlement, depreciation, amortization, or impairment.

### Accounting regression

Compare before/after fingerprints by:

- company;
- fiscal period;
- account;
- store;
- currency;
- debit total;
- credit total;
- active/cancelled status.

Also compare subsidiary-ledger reconciliation:

- receivable/payable vs debt records;
- cash GL vs cash locations;
- fixed-asset cost/accumulated depreciation;
- prepaid balance vs remaining schedules;
- inventory GL vs cost ledger;
- payroll journals vs employee salary records.

### Operational verification

- shadow-resolve old and new classification;
- record old/new policy decision differences;
- monitor all six relevant cron paths;
- inspect API gateway/Edge Function usage;
- require an observation window that covers monthly processes;
- explicitly dry-run annual closing if the window cannot include year end.

## 12. Release TODO and gates

### Release 0 — Observe

- [ ] Review the 12 disabled integrity check definitions.
- [ ] Insert them disabled.
- [ ] Confirm their baseline counts.
- [ ] Enable alerting one check at a time.
- [ ] Capture application and Edge Function caller telemetry.

Gate: no check execution errors and every non-zero baseline is explained.

### Release 1 — Classification expand

- [x] Draft the new owner-only catalog lookup and fail-closed resolver.
- [x] Draft the posting precedence and legacy-preserving shadow resolver.
- [x] Draft read-only verification and exact rollback.
- [ ] Review and transaction-test the additive draft in a non-production project.
- [ ] Install additive helpers without changing the production path.
- [ ] Run old/new resolver in shadow comparison.
- [ ] Investigate the three test mismatches.
- [ ] Preserve and review the three real-company manual/inference differences.
- [ ] Return or record the classification resolution source.
- [ ] Add writer-side pre-insert classification in a later sub-release.
- [ ] Stop the line trigger from mutating classification.

Gate: zero unexplained classification difference.

### Release 2 — Canonical writer expand

- [ ] Add typed internal `PostingCommand`.
- [ ] Add trusted actor modes.
- [ ] Add source/request idempotency.
- [ ] Add company-scope exception policy for approved closing workflows.
- [ ] Add all required line dimensions.
- [ ] Add stable result and error codes.

Gate: current canonical callers preserve accounting fingerprints.

### Release 3 — Caller migration

- [ ] Prepaid/deferred amortization.
- [ ] Depreciation.
- [ ] Inventory fallback paths.
- [ ] Salary flows.
- [ ] Opening flows.
- [ ] Owner withdrawal closing.
- [ ] Cash-location writeoff.
- [ ] Counterparty mirror.
- [ ] Cancellation reversal.
- [ ] Resolve `create_corresponding_journal` usage and migrate/remove.

Gate after each item: workflow, retry, rollback, source trace, and fingerprint
tests pass.

### Release 4 — Lifecycle and readers

- [ ] Establish explicit period-state SSOT.
- [ ] Replace opening/closing/adjustment `journal_type` policies.
- [ ] Migrate 25 functions, 5 views, and 2 triggers.
- [ ] Preserve compatibility adapters for old clients.
- [ ] Update app, Edge Functions, reports, and BI.

Gate: static database dependencies and external telemetry show zero legacy use.

### Release 5 — Security contract

- [ ] Revoke `PUBLIC` function execution.
- [ ] Revoke operational direct core execution.
- [ ] Revoke operational journal table DML.
- [ ] Remove `insert_journal_system` after caller count reaches zero.
- [ ] Add security drift monitoring.

Gate: approved workflows pass and all bypass attempts fail.

### Release 6 — Legacy removal

- [ ] Observe zero new `journal_type` writes for the agreed window.
- [ ] Snapshot schema, data counts, and accounting fingerprints.
- [ ] Drop `journal_entries.journal_type` in its own maintenance release.
- [ ] Drop `journal_detail_types.erp_event_kind` and its unique index.
- [ ] Rerun all static, transactional, accounting, and cron tests.
- [ ] Update old documentation.

Gate: all checks pass and rollback artifacts are ready.

## 13. Definition of done

The migration is complete only when:

- every journal aggregate is created through the canonical public boundary;
- only the private persister writes journal facts;
- every system posting has event and source identity;
- classification is resolved once from one mapping source;
- `journal_detail_type` is immutable after posting;
- fiscal-period state has one explicit owner;
- cancellation, opening, closing, salary, inventory, asset, prepaid, debt, and
  cash edge cases pass;
- application and database telemetry show zero legacy use;
- permissions prevent bypass;
- accounting and subsidiary fingerprints remain reconciled;
- `journal_type` and the duplicate event mapping are removed in a separate,
  verified contract release.
