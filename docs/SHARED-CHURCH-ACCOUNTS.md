# Icthus shared church accounts — implementation plan

## Current status

This branch introduces the database foundation only. It does **not** change the live app, local browser storage, sign-in screen, or GitHub Pages deployment. Existing local data remains untouched.

## Architecture decisions

- One shared church workspace; each person signs in with their own Supabase Auth account.
- Roles: `admin`, `operator`, `collaborator`. Membership is church-scoped.
- IndexedDB remains the offline source of truth on each device. The existing localStorage data is migrated only after an explicit backup and user confirmation.
- Supabase Postgres stores shared songs, service plans, and church-level settings.
- Bible-version files and the currently active projection remain device-local. This avoids syncing copyrighted text unnecessarily and prevents one device's live projection from unexpectedly changing another's.
- A device keeps a local outbox while offline. On reconnect it pushes pending changes, pulls the church change feed, then marks acknowledged operations as synced.
- Song and plan records carry a revision. Updates must use optimistic concurrency (expected revision); a conflict is shown to the user and never silently overwrites another member's edit.
- Soft deletion is represented by `deleted_at`; the change feed carries tombstones so offline devices can remove stale copies.
- RLS isolates every row by `church_id`. The Supabase service-role key must never be placed in browser code.

## Data mapping from current Icthus

| Current browser key | Shared destination | Migration rule |
|---|---|---|
| `ap-songs-v1` | `icthus_songs.payload` | Preserve song JSON and IDs in a stable client-side mapping |
| `icthus-service-v1` | `icthus_service_plans.payload` | Preserve the current plan schema and item IDs |
| `icthus-service-library-v1` | `icthus_service_plans.payload` | Migrate each saved plan as its own shared plan |
| `ap-settings-v1` | `icthus_church_settings.payload` | Share only church-wide preferences; keep device appearance local |
| `icthus-history-v1`, `icthus-favorites-v1`, `icthus-drafts-v1` | Local only initially | Keep private to the device/user unless a later feature explicitly shares them |
| Imported Bible versions / active projection | Local only | Never overwrite or delete during account setup |

The existing app stores important data in localStorage. Before migration, create and validate an Icthus backup using the existing `backup.js` workflow. Migration must be idempotent and retain the original local records until the user verifies the shared copy.

## Supabase setup

1. Create a Supabase project.
2. Open **SQL Editor** and run `supabase/migrations/202612200001_shared_church_accounts.sql`.
3. Configure Auth providers and allowed redirect URLs for the deployed Icthus origin.
4. Add only the Supabase project URL and anon/publishable key to the client configuration. Never expose a service-role key.
5. Test with two separate users and two test churches before enabling real church data.

## Phases

1. Database + RLS foundation (this branch).
2. Auth UI, create/join church flow, and membership management via trusted server-side invitations.
3. IndexedDB local repository + durable outbox, with backup-first, idempotent migration.
4. Pull/push sync, revision conflicts, tombstones, and multi-device tests.
5. Gradual rollout behind an opt-in feature flag; preserve local-only mode.

## Security notes

- RLS policies are mandatory; never rely on UI role checks.
- Membership invitations and role changes should be performed through a trusted Edge Function/server action, not by exposing privileged keys in the browser.
- Validate payload shape and size in the client and server.
- Test cross-church reads/writes, unauthenticated access, role boundaries, offline retries, duplicate retries, and conflicting edits before release.
