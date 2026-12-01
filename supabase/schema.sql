-- Kerminal cloud schema — Supabase / PostgreSQL.
--
-- Run this in the Supabase SQL Editor (or via the CLI) on a fresh project.
-- It is safe to re-run: objects use IF NOT EXISTS and policies are dropped
-- before being recreated.
--
-- SECURITY MODEL (zero-knowledge, end-to-end encrypted):
--   * Every sensitive value stored here is CIPHERTEXT produced on the client.
--     The server never sees plaintext host data, secrets, or private keys.
--   * Each account has an X25519 key pair. The PUBLIC key lives in `profiles`
--     (readable by other users, so they can be shared with). The PRIVATE key is
--     wrapped with the user's passphrase (PBKDF2 + AES-256-GCM) and stored in
--     `account_keys`, which only its owner can read.
--   * Each host has a random symmetric content key. Host data is encrypted with
--     it (`hosts.ciphertext`). That content key is sealed (crypto_box_seal) to
--     each authorized user's public key, one row per user in `host_keys`.
--     Possessing a `host_keys` row == being able to decrypt the host.
--   * Row-Level Security enforces WHO can see/mutate each row. Encryption
--     enforces WHAT they can read. Both layers are required.

-- =============================================================================
-- profiles — public identity + public key (readable by any authenticated user
-- so colleagues can be found by email and shared with).
-- =============================================================================
create table if not exists public.profiles (
  id           uuid primary key references auth.users (id) on delete cascade,
  email        text not null unique,
  display_name text,
  public_key   text not null,            -- base64 X25519 public key
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

-- =============================================================================
-- account_keys — the passphrase-wrapped private key. Owner-only. Split from
-- profiles so RLS can hide it (RLS is row-, not column-level).
-- =============================================================================
create table if not exists public.account_keys (
  id                  uuid primary key references auth.users (id) on delete cascade,
  wrapped_private_key text not null,      -- JSON envelope: PBKDF2 + AES-256-GCM
  updated_at          timestamptz not null default now()
);

-- =============================================================================
-- hosts — canonical encrypted host record. Only the owner mutates this row;
-- shared collaborators propose changes via host_versions instead.
-- =============================================================================
create table if not exists public.hosts (
  id         uuid primary key default gen_random_uuid(),
  -- Defaults to the caller's uid so the client never has to send it (and can't
  -- get it wrong); the RLS check below still enforces owner_id = auth.uid().
  owner_id   uuid not null default auth.uid() references auth.users (id) on delete cascade,
  ciphertext text not null,              -- AES-256-GCM envelope of host JSON
  version    integer not null default 1, -- app-managed, monotonic per host
  deleted    boolean not null default false,
  updated_by uuid references auth.users (id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists hosts_owner_idx on public.hosts (owner_id);

-- =============================================================================
-- host_keys — sealed content key per authorized user (owner + each sharee).
-- can_edit lets a sharee propose edits; the owner always can.
-- =============================================================================
create table if not exists public.host_keys (
  host_id            uuid not null references public.hosts (id) on delete cascade,
  recipient_id       uuid not null references auth.users (id) on delete cascade,
  sealed_content_key text not null,      -- crypto_box_seal(content_key, pubkey)
  can_edit           boolean not null default true,
  -- 'accepted' : the recipient has the host in their list (always so for the
  --              owner's own key). 'pending' : an invitation the recipient must
  --              accept before the host appears in their list. Default
  --              'accepted' so pre-invitation shares keep working after upgrade.
  status             text not null default 'accepted'
                       check (status in ('pending','accepted')),
  created_at         timestamptz not null default now(),
  primary key (host_id, recipient_id)
);
create index if not exists host_keys_recipient_idx on public.host_keys (recipient_id);
-- Upgrade path for projects created before the invitation feature.
alter table public.host_keys
  add column if not exists status text not null default 'accepted';

-- =============================================================================
-- host_versions — append-only change log for history/rollback AND for
-- collaborator edit proposals.
--   status 'applied'  : a committed version of the canonical host
--   status 'proposed' : a sharee's edit awaiting the owner's sync decision
--   status 'rejected' : owner declined the proposal
-- =============================================================================
create table if not exists public.host_versions (
  id         uuid primary key default gen_random_uuid(),
  host_id    uuid not null references public.hosts (id) on delete cascade,
  version    integer not null,           -- app-managed sequence per host
  editor_id  uuid not null references auth.users (id),
  op         text not null check (op in ('create','update','delete','rollback')),
  ciphertext text,                        -- snapshot (null only for a pure delete)
  status     text not null default 'applied'
               check (status in ('applied','proposed','rejected')),
  created_at timestamptz not null default now()
);
create index if not exists host_versions_host_idx
  on public.host_versions (host_id, version);
create index if not exists host_versions_pending_idx
  on public.host_versions (host_id) where status = 'proposed';

-- keep updated_at fresh -------------------------------------------------------
create or replace function public.touch_updated_at() returns trigger as $$
begin
  new.updated_at = now();
  return new;
end;
$$ language plpgsql;

drop trigger if exists profiles_touch on public.profiles;
create trigger profiles_touch before update on public.profiles
  for each row execute function public.touch_updated_at();

drop trigger if exists hosts_touch on public.hosts;
create trigger hosts_touch before update on public.hosts
  for each row execute function public.touch_updated_at();

-- Force a host's owner to the caller on insert/update. The client omits
-- owner_id; a column default of auth.uid() proved unreliable across Supabase's
-- PostgREST instances, whereas this BEFORE trigger sets it deterministically —
-- so the strict `owner_id = auth.uid()` RLS check below always passes and the
-- owner can't be spoofed. Skipped when there is no JWT (service-role writes).
create or replace function public.hosts_force_owner() returns trigger as $$
begin
  if auth.uid() is not null then
    new.owner_id := auth.uid();
  end if;
  return new;
end;
$$ language plpgsql;

drop trigger if exists hosts_force_owner on public.hosts;
create trigger hosts_force_owner before insert or update on public.hosts
  for each row execute function public.hosts_force_owner();

-- helper: is the current user allowed to see this host? ------------------------
create or replace function public.can_access_host(h uuid) returns boolean as $$
  select exists (
    select 1 from public.hosts x
    where x.id = h and x.owner_id = auth.uid()
  ) or exists (
    select 1 from public.host_keys k
    where k.host_id = h and k.recipient_id = auth.uid()
  );
$$ language sql security definer stable;

create or replace function public.is_host_owner(h uuid) returns boolean as $$
  select exists (
    select 1 from public.hosts x where x.id = h and x.owner_id = auth.uid()
  );
$$ language sql security definer stable;

create or replace function public.can_edit_host(h uuid) returns boolean as $$
  select public.is_host_owner(h) or exists (
    select 1 from public.host_keys k
    where k.host_id = h and k.recipient_id = auth.uid() and k.can_edit
  );
$$ language sql security definer stable;

-- =============================================================================
-- Base privileges for the API roles.
--
-- RLS (below) is what actually restricts access, but Postgres still checks
-- table-level GRANTs first. Without these, even a signed-in (authenticated)
-- request fails with "permission denied for table" (SQLSTATE 42501). Supabase
-- normally grants these automatically; we grant them explicitly so the schema
-- is self-contained. `anon` is intentionally left with no table access — every
-- policy below requires the `authenticated` role.
-- =============================================================================
grant usage on schema public to authenticated;
grant select, insert, update, delete
  on all tables in schema public to authenticated;

-- =============================================================================
-- Row-Level Security
-- =============================================================================
alter table public.profiles      enable row level security;
alter table public.account_keys  enable row level security;
alter table public.hosts         enable row level security;
alter table public.host_keys     enable row level security;
alter table public.host_versions enable row level security;

-- profiles: anyone signed in can look others up (share by email); write self only
drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles
  for select to authenticated using (true);
drop policy if exists profiles_upsert on public.profiles;
create policy profiles_upsert on public.profiles
  for insert to authenticated with check (id = auth.uid());
drop policy if exists profiles_update on public.profiles;
create policy profiles_update on public.profiles
  for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

-- account_keys: strictly owner-only
drop policy if exists account_keys_all on public.account_keys;
create policy account_keys_all on public.account_keys
  for all to authenticated using (id = auth.uid()) with check (id = auth.uid());

-- hosts: readable by owner or any sharee; mutable by owner only
drop policy if exists hosts_select on public.hosts;
create policy hosts_select on public.hosts
  for select to authenticated using (public.can_access_host(id));
drop policy if exists hosts_insert on public.hosts;
create policy hosts_insert on public.hosts
  for insert to authenticated with check (owner_id = auth.uid());
drop policy if exists hosts_update on public.hosts;
create policy hosts_update on public.hosts
  for update to authenticated using (owner_id = auth.uid()) with check (owner_id = auth.uid());
drop policy if exists hosts_delete on public.hosts;
create policy hosts_delete on public.hosts
  for delete to authenticated using (owner_id = auth.uid());

-- host_keys: readable by the recipient or the host owner; created/removed by the
-- owner (who invites). The RECIPIENT may additionally act on their own row to
-- accept an invitation (update status) or decline it (delete) — but only their
-- own row, so they can never grant themselves access to a host they weren't
-- invited to.
drop policy if exists host_keys_select on public.host_keys;
create policy host_keys_select on public.host_keys
  for select to authenticated
  using (recipient_id = auth.uid() or public.is_host_owner(host_id));
drop policy if exists host_keys_write on public.host_keys;
create policy host_keys_write on public.host_keys
  for all to authenticated
  using (public.is_host_owner(host_id))
  with check (public.is_host_owner(host_id));
-- recipient accepts an invitation (flip status on their own row)
drop policy if exists host_keys_recipient_accept on public.host_keys;
create policy host_keys_recipient_accept on public.host_keys
  for update to authenticated
  using (recipient_id = auth.uid())
  with check (recipient_id = auth.uid());
-- recipient declines an invitation (remove their own row)
drop policy if exists host_keys_recipient_decline on public.host_keys;
create policy host_keys_recipient_decline on public.host_keys
  for delete to authenticated
  using (recipient_id = auth.uid());

-- host_versions:
--   SELECT  — anyone who can access the host
--   INSERT  — owner may write any status; a sharee may write only 'proposed'
--   UPDATE  — owner only (accept/reject a proposal)
drop policy if exists host_versions_select on public.host_versions;
create policy host_versions_select on public.host_versions
  for select to authenticated using (public.can_access_host(host_id));
drop policy if exists host_versions_insert on public.host_versions;
create policy host_versions_insert on public.host_versions
  for insert to authenticated with check (
    editor_id = auth.uid() and (
      public.is_host_owner(host_id)
      or (public.can_edit_host(host_id) and status = 'proposed')
    )
  );
drop policy if exists host_versions_update on public.host_versions;
create policy host_versions_update on public.host_versions
  for update to authenticated
  using (public.is_host_owner(host_id))
  with check (public.is_host_owner(host_id));

-- =============================================================================
-- Realtime — let clients subscribe to changes (edit notifications, sync).
-- Idempotent: only add a table to the publication if it isn't already there.
-- =============================================================================
do $$
declare t text;
begin
  foreach t in array array['hosts','host_keys','host_versions'] loop
    if not exists (
      select 1 from pg_publication_tables
      where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t
    ) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- =============================================================================
-- feedback — in-app inquiries (see supabase/functions/send-feedback).
--
-- Written exclusively by the send-feedback Edge Function using the service-role
-- key, which bypasses RLS. RLS therefore stays enabled with NO policies: no
-- client can read or write this table directly, so one user can never see
-- another's message. Read them in the dashboard, or via the service role.
-- =============================================================================
create table if not exists public.feedback (
  id          uuid primary key default gen_random_uuid(),
  message     text not null,
  contact     text,                     -- optional reply address the user typed
  platform    text,                     -- e.g. "android", "windows"
  app_version text,
  created_at  timestamptz not null default now()
);
alter table public.feedback enable row level security;

-- The service role bypasses RLS but still needs a table-level GRANT. Creating
-- this table by hand in the SQL editor does not always pick up the schema's
-- default privileges, and the Edge Function then fails with
-- `42501 permission denied for table feedback` — which looks like an RLS problem
-- but is not. anon/authenticated are deliberately left with no privileges, so
-- no client can read or write other people's messages.
grant insert, select on public.feedback to service_role;

-- =============================================================================
-- Email normalization (2026-08 fix).
--
-- Sharing looks a colleague up by exact email match, so a profile saved as
-- `Foo@Example.com` was unreachable for anyone typing `foo@example.com` — the
-- inviter only saw "no such account". The app now lowercases on both write and
-- lookup; this fixes rows written before that.
--
-- The unique index enforces it going forward: two profiles that differ only in
-- case would reintroduce the ambiguity.
-- =============================================================================
do $$
begin
  -- Only safe to fold case when it does not collide with an existing row.
  update public.profiles p
     set email = lower(p.email)
   where p.email <> lower(p.email)
     and not exists (
       select 1 from public.profiles q
        where q.id <> p.id and q.email = lower(p.email)
     );
end $$;

create unique index if not exists profiles_email_lower_idx
  on public.profiles (lower(email));

-- =============================================================================
-- host_versions: one row per (host, version).
--
-- The version number is assigned by the app as MAX(version)+1, so two devices
-- saving at once could both pick the same number. `rollbackTo` then queries a
-- single row for (host_id, version) and fails permanently once duplicates
-- exist. Existing duplicates are renumbered — moved to free numbers rather than
-- deleted, so no history is lost — and the index prevents new ones.
-- =============================================================================
do $$
declare
  r record;
  next_version integer;
begin
  for r in
    select id, host_id, version
      from (
        select id, host_id, version,
               row_number() over (
                 partition by host_id, version order by created_at, id
               ) as rn
          from public.host_versions
      ) ranked
     where rn > 1
     order by host_id, version, id
  loop
    select coalesce(max(version), 0) + 1 into next_version
      from public.host_versions where host_id = r.host_id;
    update public.host_versions set version = next_version where id = r.id;
  end loop;
end $$;

create unique index if not exists host_versions_host_version_key
  on public.host_versions (host_id, version);

-- =============================================================================
-- Sharing hardening (2026-11).
--
-- 1. host_keys: the recipient policy allowed UPDATE of every column, checking
--    only `recipient_id = auth.uid()`. A sharee could therefore repoint their
--    row at another host of the same owner (`set host_id = <revoked host>`) and
--    regain access after being unshared, or grant themselves `can_edit`.
--    A trigger now pins the row's identity, limits a recipient to accepting
--    (pending -> accepted), and stops an owner from accepting on a
--    recipient's behalf (planting hosts straight into someone's list).
-- 2. profiles.email was whatever the client sent, so anyone could claim a
--    colleague's address before that colleague signed up and receive the
--    secrets shared to it. It is now always the authenticated account's email.
-- 3. profiles were readable by every signed-in user, i.e. the whole user list.
--    Reads are limited to yourself and people you share a host with; finding
--    someone new goes through find_profile_by_email (exact match only).
-- 4. rotate_host_key: unsharing removes the recipient's key AND re-encrypts the
--    host under a fresh content key in one transaction, so a removed sharee
--    who kept the old key cannot read later edits.
-- =============================================================================

-- 1. host_keys ----------------------------------------------------------------
create or replace function public.host_keys_guard() returns trigger as $$
begin
  -- Service-role / dashboard writes carry no JWT.
  if auth.uid() is null then
    return new;
  end if;

  if tg_op = 'INSERT' then
    -- Only the recipient can accept an invitation; the owner's own key row is
    -- the one row that starts out accepted.
    if new.recipient_id <> auth.uid() then
      new.status := 'pending';
    end if;
    return new;
  end if;

  if new.host_id <> old.host_id or new.recipient_id <> old.recipient_id then
    raise exception 'host_keys: host_id and recipient_id cannot be changed'
      using errcode = '42501';
  end if;

  if public.is_host_owner(old.host_id) then
    -- The owner may re-seal keys and change can_edit, but not accept for
    -- someone else.
    if new.recipient_id <> auth.uid()
       and new.status = 'accepted' and old.status <> 'accepted' then
      raise exception 'host_keys: only the recipient can accept an invitation'
        using errcode = '42501';
    end if;
    return new;
  end if;

  -- The recipient: accepting is the only change allowed.
  if new.sealed_content_key is distinct from old.sealed_content_key
     or new.can_edit is distinct from old.can_edit
     or new.created_at is distinct from old.created_at
     or (new.status is distinct from old.status
         and not (old.status = 'pending' and new.status = 'accepted')) then
    raise exception 'host_keys: a recipient can only accept an invitation'
      using errcode = '42501';
  end if;
  return new;
end;
$$ language plpgsql security definer set search_path = public;

drop trigger if exists host_keys_guard on public.host_keys;
create trigger host_keys_guard before insert or update on public.host_keys
  for each row execute function public.host_keys_guard();

-- 2. profiles.email -----------------------------------------------------------
create or replace function public.profiles_force_email() returns trigger as $$
declare
  account_email text;
begin
  if auth.uid() is null then
    return new;
  end if;
  select lower(u.email) into account_email from auth.users u where u.id = auth.uid();
  if account_email is null then
    raise exception 'profiles: the signed-in account has no email'
      using errcode = '42501';
  end if;
  new.email := account_email;
  return new;
end;
$$ language plpgsql security definer set search_path = public;

drop trigger if exists profiles_force_email on public.profiles;
create trigger profiles_force_email before insert or update on public.profiles
  for each row execute function public.profiles_force_email();

-- Repair rows written before the trigger. Two passes: a squatted address is
-- moved out of the way first, so the real owner's row can take it without
-- tripping the unique index.
do $$
begin
  update public.profiles p
     set email = 'mismatch+' || p.id::text || '@invalid'
    from auth.users u
   where u.id = p.id and u.email is not null and p.email <> lower(u.email);
  update public.profiles p
     set email = lower(u.email)
    from auth.users u
   where u.id = p.id and u.email is not null
     and p.email = 'mismatch+' || p.id::text || '@invalid';
end $$;

-- 3. profiles visibility ------------------------------------------------------
create or replace function public.shares_host_with(other uuid) returns boolean as $$
  select exists (
    select 1
      from public.host_keys mine
      join public.host_keys theirs on theirs.host_id = mine.host_id
     where mine.recipient_id = auth.uid() and theirs.recipient_id = other
  ) or exists (
    select 1
      from public.hosts h
      join public.host_keys k on k.host_id = h.id
     where (h.owner_id = auth.uid() and k.recipient_id = other)
        or (h.owner_id = other and k.recipient_id = auth.uid())
  );
$$ language sql security definer stable set search_path = public;

drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles
  for select to authenticated
  using (id = auth.uid() or public.shares_host_with(id));

create or replace function public.find_profile_by_email(p_email text)
returns table (id uuid, email text, public_key text) as $$
  select p.id, p.email, p.public_key
    from public.profiles p
   where auth.uid() is not null
     and p.email = lower(trim(p_email))
   limit 1;
$$ language sql security definer stable set search_path = public;

revoke all on function public.find_profile_by_email(text) from public, anon;
grant execute on function public.find_profile_by_email(text) to authenticated;

-- 4. key rotation on unshare --------------------------------------------------
-- Runs as the caller (RLS and the guards above still apply) and in a single
-- transaction: either the recipient is gone and everything is re-encrypted
-- under the new key, or nothing changed.
--   p_keys     : [{"recipient": uuid, "sealed": text}] for EVERY remaining row
--   p_versions : [{"id": uuid, "ciphertext": text}] history re-encrypted
create or replace function public.rotate_host_key(
  p_host uuid,
  p_remove uuid,
  p_ciphertext text,
  p_keys jsonb,
  p_versions jsonb
) returns void as $$
declare
  k jsonb;
  v jsonb;
begin
  if not public.is_host_owner(p_host) then
    raise exception 'rotate_host_key: not the owner of this host'
      using errcode = '42501';
  end if;

  if p_remove is not null then
    delete from public.host_keys
     where host_id = p_host and recipient_id = p_remove;
  end if;

  -- Every remaining key must be re-sealed, or someone would be left holding a
  -- key that no longer opens the host (or the client raced a new share).
  if exists (
    select 1 from public.host_keys hk
     where hk.host_id = p_host
       and hk.recipient_id not in (
         select (x->>'recipient')::uuid from jsonb_array_elements(p_keys) x
       )
  ) then
    raise exception 'rotate_host_key: sharing changed meanwhile, try again'
      using errcode = '40001';
  end if;

  update public.hosts set ciphertext = p_ciphertext where id = p_host;

  for k in select * from jsonb_array_elements(p_keys) loop
    update public.host_keys
       set sealed_content_key = k->>'sealed'
     where host_id = p_host and recipient_id = (k->>'recipient')::uuid;
  end loop;

  for v in select * from jsonb_array_elements(p_versions) loop
    update public.host_versions
       set ciphertext = v->>'ciphertext'
     where id = (v->>'id')::uuid and host_id = p_host;
  end loop;
end;
$$ language plpgsql security invoker set search_path = public;

revoke all on function public.rotate_host_key(uuid, uuid, text, jsonb, jsonb)
  from public, anon;
grant execute on function public.rotate_host_key(uuid, uuid, text, jsonb, jsonb)
  to authenticated;

-- =============================================================================
-- Account deletion (2026-12).
--
-- delete_my_account(): the signed-in user deletes their own account. Deleting
-- the auth.users row cascades to profiles, account_keys, the hosts they own
-- (and those hosts' keys and history) and their host_keys rows on others'
-- hosts. Two references do not cascade and are cleared first: the history
-- they wrote on other people's hosts, and hosts.updated_by.
-- =============================================================================
create or replace function public.delete_my_account() returns void as $$
declare
  me uuid := auth.uid();
begin
  if me is null then
    raise exception 'delete_my_account: not signed in' using errcode = '42501';
  end if;
  delete from public.host_versions where editor_id = me;
  update public.hosts set updated_by = null where updated_by = me;
  delete from auth.users where id = me;
end;
$$ language plpgsql security definer set search_path = public, auth;

revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;
