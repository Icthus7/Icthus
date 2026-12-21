-- Icthus · Esquema inicial de cuentas y biblioteca compartida
-- Ejecutar una sola vez en Supabase > SQL Editor.
-- No contiene claves ni contraseñas.

begin;

create extension if not exists pgcrypto;

create table if not exists public.profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.churches (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(trim(name)) between 2 and 120),
  created_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.church_memberships (
  id uuid primary key default gen_random_uuid(),
  church_id uuid not null references public.churches(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null default 'collaborator'
    check (role in ('admin','operator','collaborator')),
  status text not null default 'active'
    check (status in ('active','revoked')),
  joined_at timestamptz not null default now(),
  unique (church_id, user_id)
);

create index if not exists church_memberships_user_idx
  on public.church_memberships(user_id, status);
create index if not exists church_memberships_church_idx
  on public.church_memberships(church_id, status);

-- Funciones auxiliares SECURITY DEFINER para evitar recursión de RLS.
create or replace function public.is_church_member(p_church_id uuid)
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.church_memberships m
    where m.church_id = p_church_id
      and m.user_id = auth.uid()
      and m.status = 'active'
  );
$$;

create or replace function public.has_church_role(p_church_id uuid, p_roles text[])
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.church_memberships m
    where m.church_id = p_church_id
      and m.user_id = auth.uid()
      and m.status = 'active'
      and m.role = any(p_roles)
  );
$$;

revoke all on function public.is_church_member(uuid) from public;
revoke all on function public.has_church_role(uuid, text[]) from public;
grant execute on function public.is_church_member(uuid) to authenticated;
grant execute on function public.has_church_role(uuid, text[]) to authenticated;

create table if not exists public.church_songs (
  id uuid primary key default gen_random_uuid(),
  church_id uuid not null references public.churches(id) on delete cascade,
  title text not null check (char_length(trim(title)) between 1 and 160),
  song_data jsonb not null check (jsonb_typeof(song_data) = 'object'),
  version integer not null default 1 check (version > 0),
  created_by uuid not null default auth.uid() references auth.users(id),
  updated_by uuid not null default auth.uid() references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);
create index if not exists church_songs_sync_idx
  on public.church_songs(church_id, updated_at);
create index if not exists church_songs_active_idx
  on public.church_songs(church_id) where deleted_at is null;

create table if not exists public.church_service_plans (
  id uuid primary key default gen_random_uuid(),
  church_id uuid not null references public.churches(id) on delete cascade,
  title text not null check (char_length(trim(title)) between 1 and 160),
  plan_data jsonb not null check (jsonb_typeof(plan_data) = 'object'),
  version integer not null default 1 check (version > 0),
  created_by uuid not null default auth.uid() references auth.users(id),
  updated_by uuid not null default auth.uid() references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);
create index if not exists church_service_plans_sync_idx
  on public.church_service_plans(church_id, updated_at);
create index if not exists church_service_plans_active_idx
  on public.church_service_plans(church_id) where deleted_at is null;

create table if not exists public.church_settings (
  church_id uuid primary key references public.churches(id) on delete cascade,
  settings jsonb not null default '{}'::jsonb check (jsonb_typeof(settings) = 'object'),
  updated_by uuid references auth.users(id),
  updated_at timestamptz not null default now()
);

-- Mantiene el perfil vinculado al usuario autenticado.
create or replace function public.handle_new_auth_user()
returns trigger
language plpgsql security definer
set search_path = public
as $$
begin
  insert into public.profiles(user_id, display_name)
  values (new.id, coalesce(new.raw_user_meta_data->>'name', ''))
  on conflict (user_id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created_icthus on auth.users;
create trigger on_auth_user_created_icthus
  after insert on auth.users
  for each row execute procedure public.handle_new_auth_user();

create or replace function public.set_updated_fields()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  new.updated_at = now();
  if auth.uid() is not null then
    new.updated_by = auth.uid();
  end if;
  new.version = old.version + 1;
  return new;
end;
$$;

drop trigger if exists church_songs_updated_fields on public.church_songs;
create trigger church_songs_updated_fields
  before update on public.church_songs
  for each row execute procedure public.set_updated_fields();

drop trigger if exists church_service_plans_updated_fields on public.church_service_plans;
create trigger church_service_plans_updated_fields
  before update on public.church_service_plans
  for each row execute procedure public.set_updated_fields();

create or replace function public.set_church_settings_updated()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  new.updated_at = now();
  if auth.uid() is not null then new.updated_by = auth.uid(); end if;
  return new;
end;
$$;

drop trigger if exists church_settings_updated_fields on public.church_settings;
create trigger church_settings_updated_fields
  before update on public.church_settings
  for each row execute procedure public.set_church_settings_updated();

-- Crea una iglesia y convierte al usuario actual en su primer administrador.
create or replace function public.create_church(p_name text)
returns uuid
language plpgsql security definer
set search_path = public
as $$
declare
  v_church_id uuid;
begin
  if auth.uid() is null then raise exception 'Debes iniciar sesión.'; end if;
  if char_length(trim(coalesce(p_name,''))) < 2 or char_length(trim(p_name)) > 120 then
    raise exception 'El nombre de la iglesia debe tener entre 2 y 120 caracteres.';
  end if;
  if exists (
    select 1 from public.church_memberships
    where user_id = auth.uid() and status = 'active'
  ) then
    raise exception 'Tu cuenta ya pertenece a una iglesia. Solicita una invitación para otra.';
  end if;

  insert into public.churches(name, created_by)
  values (trim(p_name), auth.uid())
  returning id into v_church_id;

  insert into public.church_memberships(church_id, user_id, role, status)
  values (v_church_id, auth.uid(), 'admin', 'active');

  insert into public.church_settings(church_id, settings, updated_by)
  values (v_church_id, '{}'::jsonb, auth.uid());

  return v_church_id;
end;
$$;

-- Vincula una cuenta ya registrada a la iglesia. Solo un administrador puede hacerlo.
-- La persona debe crear primero su propia cuenta en Icthus.
create or replace function public.add_church_member(
  p_church_id uuid,
  p_email text,
  p_role text default 'collaborator'
)
returns uuid
language plpgsql security definer
set search_path = public, auth
as $$
declare
  v_user_id uuid;
  v_membership_id uuid;
begin
  if auth.uid() is null then raise exception 'Debes iniciar sesión.'; end if;
  if not public.has_church_role(p_church_id, array['admin']) then
    raise exception 'Solo un administrador puede agregar miembros.';
  end if;
  if p_role not in ('admin','operator','collaborator') then
    raise exception 'Rol no válido.';
  end if;

  select id into v_user_id
  from auth.users
  where lower(email) = lower(trim(p_email))
  limit 1;

  if v_user_id is null then
    raise exception 'No encontramos una cuenta con ese correo. Pide a la persona que cree su cuenta primero.';
  end if;

  insert into public.church_memberships(church_id, user_id, role, status)
  values (p_church_id, v_user_id, p_role, 'active')
  on conflict (church_id, user_id)
  do update set role = excluded.role, status = 'active'
  returning id into v_membership_id;

  return v_membership_id;
end;
$$;

create or replace function public.revoke_church_member(p_church_id uuid, p_user_id uuid)
returns boolean
language plpgsql security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not public.has_church_role(p_church_id, array['admin']) then
    raise exception 'Solo un administrador puede revocar accesos.';
  end if;
  if p_user_id = auth.uid() then
    raise exception 'No puedes revocar tu propio acceso desde esta función.';
  end if;
  update public.church_memberships
    set status = 'revoked'
    where church_id = p_church_id and user_id = p_user_id and status = 'active';
  return found;
end;
$$;

revoke all on function public.create_church(text) from public;
revoke all on function public.add_church_member(uuid, text, text) from public;
revoke all on function public.revoke_church_member(uuid, uuid) from public;
grant execute on function public.create_church(text) to authenticated;
grant execute on function public.add_church_member(uuid, text, text) to authenticated;
grant execute on function public.revoke_church_member(uuid, uuid) to authenticated;


-- Los identificadores de iglesia y los datos de auditoría de creación no se pueden reasignar.
create or replace function public.protect_shared_record_identity()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.church_id <> old.church_id
     or new.created_by <> old.created_by
     or new.created_at <> old.created_at then
    raise exception 'No se puede cambiar la iglesia ni el autor original del registro.';
  end if;
  return new;
end;
$$;

drop trigger if exists church_songs_identity_guard on public.church_songs;
create trigger church_songs_identity_guard
  before update on public.church_songs
  for each row execute procedure public.protect_shared_record_identity();

drop trigger if exists church_service_plans_identity_guard on public.church_service_plans;
create trigger church_service_plans_identity_guard
  before update on public.church_service_plans
  for each row execute procedure public.protect_shared_record_identity();

-- Activar RLS en todas las tablas expuestas.
alter table public.profiles enable row level security;
alter table public.churches enable row level security;
alter table public.church_memberships enable row level security;
alter table public.church_songs enable row level security;
alter table public.church_service_plans enable row level security;
alter table public.church_settings enable row level security;

drop policy if exists "profile read self or church" on public.profiles;
create policy "profile read self or church" on public.profiles
for select to authenticated
using (
  user_id = auth.uid()
  or exists (
    select 1 from public.church_memberships mine
    join public.church_memberships theirs on theirs.church_id = mine.church_id
    where mine.user_id = auth.uid() and mine.status = 'active'
      and theirs.user_id = profiles.user_id and theirs.status = 'active'
  )
);
drop policy if exists "profile update self" on public.profiles;
create policy "profile update self" on public.profiles
for update to authenticated
using (user_id = auth.uid())
with check (user_id = auth.uid());

drop policy if exists "church read members" on public.churches;
create policy "church read members" on public.churches
for select to authenticated
using (public.is_church_member(id));
drop policy if exists "church update admins" on public.churches;
create policy "church update admins" on public.churches
for update to authenticated
using (public.has_church_role(id, array['admin']))
with check (public.has_church_role(id, array['admin']));

drop policy if exists "membership read church members" on public.church_memberships;
create policy "membership read church members" on public.church_memberships
for select to authenticated
using (user_id = auth.uid() or public.is_church_member(church_id));

drop policy if exists "songs read church members" on public.church_songs;
create policy "songs read church members" on public.church_songs
for select to authenticated
using (public.is_church_member(church_id));
drop policy if exists "songs insert church members" on public.church_songs;
create policy "songs insert church members" on public.church_songs
for insert to authenticated
with check (
  public.is_church_member(church_id)
  and created_by = auth.uid() and updated_by = auth.uid()
);
drop policy if exists "songs update operators" on public.church_songs;
create policy "songs update operators" on public.church_songs
for update to authenticated
using (public.has_church_role(church_id, array['admin','operator']))
with check (public.has_church_role(church_id, array['admin','operator']));
drop policy if exists "songs delete operators" on public.church_songs;
create policy "songs delete operators" on public.church_songs
for delete to authenticated
using (public.has_church_role(church_id, array['admin','operator']));

drop policy if exists "plans read church members" on public.church_service_plans;
create policy "plans read church members" on public.church_service_plans
for select to authenticated
using (public.is_church_member(church_id));
drop policy if exists "plans insert church members" on public.church_service_plans;
create policy "plans insert church members" on public.church_service_plans
for insert to authenticated
with check (
  public.is_church_member(church_id)
  and created_by = auth.uid() and updated_by = auth.uid()
);
drop policy if exists "plans update operators" on public.church_service_plans;
create policy "plans update operators" on public.church_service_plans
for update to authenticated
using (public.has_church_role(church_id, array['admin','operator']))
with check (public.has_church_role(church_id, array['admin','operator']));
drop policy if exists "plans delete operators" on public.church_service_plans;
create policy "plans delete operators" on public.church_service_plans
for delete to authenticated
using (public.has_church_role(church_id, array['admin','operator']));

drop policy if exists "settings read church members" on public.church_settings;
create policy "settings read church members" on public.church_settings
for select to authenticated
using (public.is_church_member(church_id));
drop policy if exists "settings update admins" on public.church_settings;
create policy "settings update admins" on public.church_settings
for update to authenticated
using (public.has_church_role(church_id, array['admin']))
with check (public.has_church_role(church_id, array['admin']));


-- Permisos SQL para las operaciones que las políticas RLS restringen por iglesia y rol.
grant select, update on public.profiles to authenticated;
grant select, update on public.churches to authenticated;
grant select on public.church_memberships to authenticated;
grant select, insert, update, delete on public.church_songs to authenticated;
grant select, insert, update, delete on public.church_service_plans to authenticated;
grant select, update on public.church_settings to authenticated;

commit;
