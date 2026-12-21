-- Icthus · Shared church accounts (phase 1)
-- Apply in Supabase SQL Editor. This migration does not alter browser-local data.
-- Bible text/version files remain device-local; this schema syncs church-owned content.

create table if not exists public.churches (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(trim(name)) between 2 and 120),
  created_by uuid not null references auth.users(id) on delete restrict,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.church_memberships (
  church_id uuid not null references public.churches(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null default 'collaborator' check (role in ('admin','operator','collaborator')),
  joined_at timestamptz not null default now(),
  primary key (church_id, user_id)
);
create index if not exists church_memberships_user_idx on public.church_memberships(user_id);

-- The creator automatically becomes the first administrator.
create or replace function public.icthus_add_church_owner()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  insert into public.church_memberships(church_id,user_id,role)
  values (new.id,new.created_by,'admin')
  on conflict do nothing;
  return new;
end;
$$;
drop trigger if exists icthus_church_owner on public.churches;
create trigger icthus_church_owner after insert on public.churches
for each row execute function public.icthus_add_church_owner();

-- SECURITY DEFINER avoids recursive RLS evaluation on church_memberships.
create or replace function public.icthus_is_member(target_church uuid)
returns boolean language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.church_memberships m
    where m.church_id = target_church and m.user_id = (select auth.uid())
  );
$$;

create or replace function public.icthus_has_role(target_church uuid, allowed_roles text[])
returns boolean language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.church_memberships m
    where m.church_id = target_church
      and m.user_id = (select auth.uid())
      and m.role = any(allowed_roles)
  );
$$;

create table if not exists public.icthus_devices (
  id uuid primary key default gen_random_uuid(),
  church_id uuid not null references public.churches(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  device_key uuid not null,
  label text not null default 'Dispositivo' check (char_length(label) <= 100),
  last_seen_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  unique (church_id,user_id,device_key)
);
create index if not exists icthus_devices_church_idx on public.icthus_devices(church_id);

-- JSONB payloads preserve the current Icthus song/plan structures during migration.
-- revision supports optimistic concurrency; clients must not silently overwrite a newer revision.
create table if not exists public.icthus_songs (
  id uuid primary key default gen_random_uuid(),
  church_id uuid not null references public.churches(id) on delete cascade,
  title text not null check (char_length(trim(title)) between 1 and 160),
  payload jsonb not null check (jsonb_typeof(payload) = 'object'),
  revision integer not null default 1 check (revision > 0),
  created_by uuid not null default auth.uid() references auth.users(id),
  updated_by uuid not null default auth.uid() references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (church_id,id)
);
create index if not exists icthus_songs_sync_idx on public.icthus_songs(church_id,updated_at);
create index if not exists icthus_songs_active_idx on public.icthus_songs(church_id,deleted_at);

create table if not exists public.icthus_service_plans (
  id uuid primary key default gen_random_uuid(),
  church_id uuid not null references public.churches(id) on delete cascade,
  title text not null check (char_length(trim(title)) between 1 and 160),
  payload jsonb not null check (jsonb_typeof(payload) = 'object'),
  revision integer not null default 1 check (revision > 0),
  created_by uuid not null default auth.uid() references auth.users(id),
  updated_by uuid not null default auth.uid() references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (church_id,id)
);
create index if not exists icthus_plans_sync_idx on public.icthus_service_plans(church_id,updated_at);

create table if not exists public.icthus_church_settings (
  church_id uuid primary key references public.churches(id) on delete cascade,
  payload jsonb not null default '{}'::jsonb check (jsonb_typeof(payload) = 'object'),
  revision integer not null default 1 check (revision > 0),
  updated_by uuid not null default auth.uid() references auth.users(id),
  updated_at timestamptz not null default now()
);

-- Append-only change feed. Clients can pull changes after their last change_id.
create table if not exists public.icthus_sync_changes (
  change_id bigint generated always as identity primary key,
  church_id uuid not null references public.churches(id) on delete cascade,
  entity text not null check (entity in ('song','service_plan','church_settings')),
  entity_id uuid not null,
  operation text not null check (operation in ('upsert','delete')),
  revision integer not null,
  changed_by uuid default auth.uid() references auth.users(id),
  changed_at timestamptz not null default now()
);
create index if not exists icthus_sync_feed_idx on public.icthus_sync_changes(church_id,change_id);

create or replace function public.icthus_bump_revision()
returns trigger language plpgsql set search_path = ''
as $$
begin
  new.updated_at := now();
  new.updated_by := (select auth.uid());
  new.revision := old.revision + 1;
  return new;
end;
$$;

drop trigger if exists icthus_song_revision on public.icthus_songs;
create trigger icthus_song_revision before update on public.icthus_songs
for each row execute function public.icthus_bump_revision();
drop trigger if exists icthus_plan_revision on public.icthus_service_plans;
create trigger icthus_plan_revision before update on public.icthus_service_plans
for each row execute function public.icthus_bump_revision();

create or replace function public.icthus_log_change()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  row_id uuid;
  church uuid;
  rev integer;
  entity_name text;
  op text;
begin
  if tg_table_name = 'icthus_songs' then entity_name := 'song';
  elsif tg_table_name = 'icthus_service_plans' then entity_name := 'service_plan';
  else entity_name := 'church_settings';
  end if;
  if tg_op = 'DELETE' then
    row_id := old.id; church := old.church_id; rev := old.revision; op := 'delete';
  elsif tg_table_name = 'icthus_church_settings' then
    row_id := new.church_id; church := new.church_id; rev := new.revision; op := 'upsert';
  else
    row_id := new.id; church := new.church_id; rev := new.revision;
    op := case when new.deleted_at is null then 'upsert' else 'delete' end;
  end if;
  insert into public.icthus_sync_changes(church_id,entity,entity_id,operation,revision,changed_by)
  values (church,entity_name,row_id,op,rev,(select auth.uid()));
  return null; -- AFTER triggers ignore the returned row.
end;
$;

drop trigger if exists icthus_song_change on public.icthus_songs;
create trigger icthus_song_change after insert or update or delete on public.icthus_songs
for each row execute function public.icthus_log_change();
drop trigger if exists icthus_plan_change on public.icthus_service_plans;
create trigger icthus_plan_change after insert or update or delete on public.icthus_service_plans
for each row execute function public.icthus_log_change();
drop trigger if exists icthus_settings_change on public.icthus_church_settings;
create trigger icthus_settings_change after insert or update on public.icthus_church_settings
for each row execute function public.icthus_log_change();

alter table public.churches enable row level security;
alter table public.church_memberships enable row level security;
alter table public.icthus_devices enable row level security;
alter table public.icthus_songs enable row level security;
alter table public.icthus_service_plans enable row level security;
alter table public.icthus_church_settings enable row level security;
alter table public.icthus_sync_changes enable row level security;

-- Church creation is restricted to the authenticated creator.
drop policy if exists "churches_read_members" on public.churches;
create policy "churches_read_members" on public.churches for select to authenticated
using (public.icthus_is_member(id));
drop policy if exists "churches_create_self" on public.churches;
create policy "churches_create_self" on public.churches for insert to authenticated
with check (created_by = (select auth.uid()));
drop policy if exists "churches_admin_update" on public.churches;
create policy "churches_admin_update" on public.churches for update to authenticated
using (public.icthus_has_role(id,array['admin']))
with check (public.icthus_has_role(id,array['admin']));

drop policy if exists "members_read_church" on public.church_memberships;
create policy "members_read_church" on public.church_memberships for select to authenticated
using (public.icthus_is_member(church_id));
-- Membership invitations/role changes are deliberately server-managed in a later phase.
drop policy if exists "members_admin_manage" on public.church_memberships;
create policy "members_admin_manage" on public.church_memberships for all to authenticated
using (public.icthus_has_role(church_id,array['admin']))
with check (public.icthus_has_role(church_id,array['admin']));

drop policy if exists "devices_member_read" on public.icthus_devices;
create policy "devices_member_read" on public.icthus_devices for select to authenticated
using (public.icthus_is_member(church_id));
drop policy if exists "devices_owner_write" on public.icthus_devices;
create policy "devices_owner_write" on public.icthus_devices for all to authenticated
using (user_id = (select auth.uid()) and public.icthus_is_member(church_id))
with check (user_id = (select auth.uid()) and public.icthus_is_member(church_id));

drop policy if exists "songs_member_read" on public.icthus_songs;
create policy "songs_member_read" on public.icthus_songs for select to authenticated
using (public.icthus_is_member(church_id));
drop policy if exists "songs_editor_insert" on public.icthus_songs;
create policy "songs_editor_insert" on public.icthus_songs for insert to authenticated
with check (public.icthus_has_role(church_id,array['admin','operator','collaborator']) and created_by = (select auth.uid()) and updated_by = (select auth.uid()));
drop policy if exists "songs_editor_update" on public.icthus_songs;
create policy "songs_editor_update" on public.icthus_songs for update to authenticated
using (public.icthus_has_role(church_id,array['admin','operator','collaborator']))
with check (public.icthus_has_role(church_id,array['admin','operator','collaborator']));
drop policy if exists "songs_admin_delete" on public.icthus_songs;
create policy "songs_admin_delete" on public.icthus_songs for delete to authenticated
using (public.icthus_has_role(church_id,array['admin']));

drop policy if exists "plans_member_read" on public.icthus_service_plans;
create policy "plans_member_read" on public.icthus_service_plans for select to authenticated
using (public.icthus_is_member(church_id));
drop policy if exists "plans_editor_insert" on public.icthus_service_plans;
create policy "plans_editor_insert" on public.icthus_service_plans for insert to authenticated
with check (public.icthus_has_role(church_id,array['admin','operator','collaborator']) and created_by = (select auth.uid()) and updated_by = (select auth.uid()));
drop policy if exists "plans_editor_update" on public.icthus_service_plans;
create policy "plans_editor_update" on public.icthus_service_plans for update to authenticated
using (public.icthus_has_role(church_id,array['admin','operator','collaborator']))
with check (public.icthus_has_role(church_id,array['admin','operator','collaborator']));
drop policy if exists "plans_admin_delete" on public.icthus_service_plans;
create policy "plans_admin_delete" on public.icthus_service_plans for delete to authenticated
using (public.icthus_has_role(church_id,array['admin']));

drop policy if exists "settings_member_read" on public.icthus_church_settings;
create policy "settings_member_read" on public.icthus_church_settings for select to authenticated
using (public.icthus_is_member(church_id));
drop policy if exists "settings_admin_update" on public.icthus_church_settings;
create policy "settings_admin_update" on public.icthus_church_settings for all to authenticated
using (public.icthus_has_role(church_id,array['admin']))
with check (public.icthus_has_role(church_id,array['admin']));

drop policy if exists "sync_member_read" on public.icthus_sync_changes;
create policy "sync_member_read" on public.icthus_sync_changes for select to authenticated
using (public.icthus_is_member(church_id));

grant select, insert, update on public.churches to authenticated;
grant select, insert, update, delete on public.church_memberships to authenticated;
grant select, insert, update, delete on public.icthus_devices to authenticated;
grant select, insert, update, delete on public.icthus_songs to authenticated;
grant select, insert, update, delete on public.icthus_service_plans to authenticated;
grant select, insert, update, delete on public.icthus_church_settings to authenticated;
grant select on public.icthus_sync_changes to authenticated;
grant execute on function public.icthus_is_member(uuid) to authenticated;
grant execute on function public.icthus_has_role(uuid,text[]) to authenticated;

comment on table public.icthus_songs is 'Shared Icthus song records; payload preserves existing normalized song JSON.';
comment on table public.icthus_service_plans is 'Shared Icthus service plans; payload preserves existing service-list JSON.';
comment on table public.icthus_sync_changes is 'Append-only per-church change feed for offline-first clients.';
