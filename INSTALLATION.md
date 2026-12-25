# BizPurse pilot staff grace-period scheduler

This patch adds a database-owned scheduled cleanup. It runs every 15 minutes and calls the existing per-business deactivation function for businesses whose seven-day pilot staff grace period has expired and that do not have an active paid entitlement.

## Install locally

1. Copy `supabase/migrations/202612240004_schedule_pilot_staff_grace_cleanup.sql` into `D:\projects\biztrac\supabase\migrations\`.
2. Run `npx supabase migration up` from the project root.
3. Verify the job:

```powershell
docker exec -i supabase_db_biztrac psql -U postgres -d postgres -c "SELECT jobid, jobname, schedule, command, active FROM cron.job WHERE jobname = 'bizpurse-pilot-staff-grace-cleanup';"
```

4. Verify the wrapper exists:

```powershell
docker exec -i supabase_db_biztrac psql -U postgres -d postgres -c "SELECT to_regprocedure('public.process_expired_pilot_staff_grace()') AS cleanup_function;"
```

Do not manually invoke the cleanup function against production. Do not push this migration to the remote project until the hosted project's pg_cron availability, extension setup, and scheduled-job permissions have been checked.

## Behaviour

- Existing staff login and session-verification functions enforce the grace-period deadline when staff use the app.
- The scheduled job persists deactivation even if staff do not log in.
- The job runs every 15 minutes, so background deactivation can occur up to approximately 15 minutes after the seven-day deadline.
- Businesses with an active paid entitlement are skipped.
- Owner accounts are preserved by the existing per-business deactivation function.
- Staff records are retained; only non-owner active accounts are deactivated and their staff sessions removed.
- Paid subscription fields are not modified.
