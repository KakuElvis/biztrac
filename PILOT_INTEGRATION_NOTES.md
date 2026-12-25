# BizPurse Pilot Integration — Stage 2

This patch builds on `202612230001_business_pilot_access.sql`. It does not modify paid subscription records and does not deploy anything to a remote Supabase project.

## Included changes

- Loads each business's `business_pilot_access` record from Supabase for normal owner/admin/member sessions.
- Includes pilot access in the staff-login RPC response so staff sessions can resolve the same business entitlement.
- Treats an active, unexpired pilot record as a separate route to Pro-level feature access. The business remains on its actual paid plan (normally `free`).
- Stops `toBusiness()` from restoring `plan_tier` or `plan_expires_at` from local storage.
- Adds a Super Admin-only **Pilot Controls** tab to open/close pilot registration and change the duration (1–365 days). The existing RPCs perform authorization and audit logging.
- Keeps billing UI disabled (`BILLING_ENABLED = false`), removes the Instant Demo Pro action, and prevents local/offline activation of paid plans.
- Adds a follow-up database migration for product and staff limits, invoice persistence, profit analytics, staff-session pilot data, and pausing the old direct customer upgrade RPC.

## Database enforcement in `202612240001_pilot_entitlement_enforcement.sql`

The shared `has_active_business_entitlement()` predicate accepts either:

1. A valid paid Pro/Enterprise subscription; or
2. A pilot row with `status = 'active'` and `expires_at > clock_timestamp()`.

It does not write to `businesses.plan_tier` or `businesses.plan_expires_at`.

The migration enforces the 50-product Free limit on inserts, the owner-only Free staff allowance, and pilot/paid access for invoice saves and the profit RPC. It also includes pilot data in staff login responses. The old `upgrade_business_plan` RPC is revoked from ordinary authenticated users while billing is paused; Super Admin plan overrides remain separate.

CSV export is still a client-side feature gate because the same underlying data is available to the business for normal operations. This patch does not claim that CSV export is a database security boundary. Tax-report and WhatsApp feature identifiers exist in the app, but no dedicated server-side entitlement RPC for those features was found in this project snapshot.

## Apply and validate locally

The first pilot migration (`202612230001_business_pilot_access.sql`) has already been applied in the user's local Supabase database. After copying this patch into the project root, run:

```powershell
npx supabase migration up --local
npx supabase migration list
npx supabase db lint --local
npm run lint
npm test
npm run build
```

Do not run `supabase db push` against the linked remote project as part of local validation. Do not run `supabase db reset` unless intentionally resetting local data.

The previous local lint run reported an existing error in `record_sale_internal_cost_protected` referring to `sale_items.tax_treatment`, plus existing unused-variable/parameter warnings. Compare any new lint output against that baseline.

## Billing remains paused

`BILLING_ENABLED` is intentionally `false`. Do not change it to `true` until the verified payment flow is integrated and the customer-facing upgrade RPC is replaced with a trusted payment-confirmation path. Paystack work on its separate billing branch is not included in this patch.

## Individual business pilot termination (2026-12-24)

The Tenant Directory displays active pilot entitlements and gives Super Admins an **End Pilot** action for individual businesses. The action requires a reason, calls the `admin_revoke_business_pilot` database RPC, and writes `PILOT_ACCESS_REVOKED` to the admin audit log.

It updates only `business_pilot_access`. Paid subscription fields, suspension fields and business data remain unchanged.

## 7-day staff grace period (202612240003)

- Pro feature entitlement ends immediately when pilot access expires or is revoked.
- Existing non-owner staff accounts receive a seven-day grace period, measured from `expires_at` for natural expiry or `revoked_at` for manual termination.
- During grace, existing staff can continue signing in and using existing staff sessions.
- After grace, scheduled database cleanup deactivates non-owner staff accounts and removes their active sessions. Login and session-verification functions also enforce the deadline.
- Migration 202612240004 schedules cleanup every 15 minutes. Background deactivation may therefore occur up to approximately 15 minutes after the grace deadline.
- The offline staff-login fallback checks the most recently cached pilot state. A manual revocation made while a device is offline cannot be known until it reconnects; the server enforces the current state on the next online check.
- Paid Pro/Enterprise access bypasses the grace restriction.
- Preserved staff accounts can be reactivated through the existing manager workflow after an upgrade.
- No paid subscription fields are changed.
- Frontend owners and managers receive grace-period or grace-ended notices.

## Super Admin authorization hardening (202612240005)

- `admin_get_business_pilot_access` and `admin_revoke_business_pilot` require the exact `super_admin` role.
- Billing Admin, Support Admin and ordinary authenticated users are denied.
- Existing audit logging, function signatures and paid subscription data remain unchanged.
- Local authorization tests passed for Super Admin, Billing Admin, Support Admin and ordinary users.

## Final local validation (2026-12-25)

- ESLint: passed.
- Automated tests: 113 passed across 13 test files.
- Production build: passed.
- PWA generation: passed (66 precache entries).
- Staff grace-period and scheduled cleanup: verified locally.
- Pilot authorization restrictions: verified locally.
- Database lint: outstanding pre-existing issue involving `sale_items.tax_treatment` in `record_sale_internal_cost_protected`; requires separate investigation.
- All six pilot migrations have been applied and tested locally.
- No pilot migrations have been applied to the hosted remote project.

## Billing remains paused

`BILLING_ENABLED` remains `false`. Paystack integration is preserved on its separate billing branch and is not part of this pilot implementation.