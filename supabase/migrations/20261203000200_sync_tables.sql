-- Lekon sync, phase 3: the server tables (docs/design/sync.md §2, §7, §9), their RLS, grants and write guard.
--
-- A stored row is either whole (every group's clock and columns, the store's rules holding) or a bare tombstone (only its
-- `deleted` clock, every data column null), the two shapes the wire allows. Timestamps are double precision epoch seconds,
-- unrounded, so a value travels unchanged (§3, phase 2 item 7).

-- Server settings the app may read: the beta flag and the size stops (§7, §9). One row.
create table public.app_config (
  id                 integer primary key default 1 check (id = 1),
  beta_open          boolean not null default true,
  beta_ends_at       timestamptz,
  signup_stop_bytes  bigint not null default 400 * 1024 * 1024,
  push_block_bytes   bigint not null default 450 * 1024 * 1024
);
insert into public.app_config default values;

create table public.entitlements (
  user_id      uuid primary key references auth.users on delete cascade,
  plan         text not null check (plan in ('beta', 'pro', 'none')),
  source       text not null check (source in ('beta', 'app_store', 'merchant', 'grant')),
  active_until timestamptz,          -- null = open-ended (the beta)
  updated_at   timestamptz not null default now()
);

-- One row per account: the gap-free change sequence and the highest sequence the tombstone purge removed. Clients subscribe to
-- their own row through Realtime as a "you have changes" poke. Written only by sync_push and the purge job.
create table public.sync_heads (
  user_id    uuid primary key references auth.users on delete cascade,
  last_seq   bigint not null default 0,
  purged_seq bigint not null default 0,
  updated_at timestamptz not null default now()
);

-- The rate counters (§7), one row per account and kind: `push`, `pull`, and `refused` (calls refused before they could take
-- the push or pull row: busy or too large). Kept out of sync_heads so a pull, which counts, does not poke the account's devices
-- into pulling again. Rows are made on first use.
create table private.sync_counters (
  user_id      uuid not null references auth.users on delete cascade,
  kind         text not null check (kind in ('push', 'pull', 'refused')),
  minute_start timestamptz not null default date_trunc('minute', now()),
  calls        integer not null default 0,
  day_start    date not null default (now() at time zone 'utc')::date,
  day_changes  integer not null default 0,
  primary key (user_id, kind)
);

create table public.projects (
  user_id    uuid not null default auth.uid() references auth.users on delete cascade,
  id         uuid not null,
  title      text check (char_length(title) <= 1000),
  archived   boolean,
  clocks     jsonb not null,
  deleted    boolean generated always as (private.sync_is_tombstoned(clocks)) stored,
  server_seq bigint not null,
  server_at  timestamptz not null default now(),
  primary key (user_id, id),
  constraint projects_shape check ((title is null and archived is null) or (title is not null and archived is not null))
);

create table public.contexts (
  user_id    uuid not null default auth.uid() references auth.users on delete cascade,
  id         uuid not null,
  label      text check (char_length(label) <= 100),
  archived   boolean,
  clocks     jsonb not null,
  deleted    boolean generated always as (private.sync_is_tombstoned(clocks)) stored,
  server_seq bigint not null,
  server_at  timestamptz not null default now(),
  primary key (user_id, id),
  constraint contexts_shape check ((label is null and archived is null) or (label is not null and archived is not null))
);

create table public.tasks (
  user_id          uuid not null default auth.uid() references auth.users on delete cascade,
  id               uuid not null,
  title            text check (char_length(title) <= 1000),
  notes            text check (char_length(notes) <= 20000),
  status           text,
  project_id       uuid,
  due_day          text check (char_length(due_day) <= 100),
  due_at           double precision,
  due_timezone     text check (char_length(due_timezone) <= 100),
  waiting_on       text check (char_length(waiting_on) <= 500),
  waiting_since    double precision,
  estimate_minutes bigint,
  source           text check (char_length(source) <= 100),
  created_at       double precision,
  updated_at       double precision,
  completed_at     double precision,
  dropped_at       double precision,
  merged_into      uuid,
  clocks           jsonb not null,
  deleted          boolean generated always as (private.sync_is_tombstoned(clocks)) stored,
  server_seq       bigint not null,
  server_at        timestamptz not null default now(),
  primary key (user_id, id),
  -- The store's CHECKs (LekonStore), for a whole row; a bare tombstone has no columns at all.
  constraint tasks_shape check (
    (title is null and notes is null and status is null and project_id is null and due_day is null and due_at is null
     and due_timezone is null and waiting_on is null and waiting_since is null and estimate_minutes is null and source is null
     and created_at is null and updated_at is null and completed_at is null and dropped_at is null and merged_into is null)
    or (title is not null
        and status in ('inbox', 'next_action', 'waiting_for', 'scheduled', 'someday', 'done', 'dropped')
        and source is not null and created_at is not null and updated_at is not null
        and (status <> 'waiting_for' or waiting_on is not null)
        and (status <> 'scheduled' or due_day is not null or due_at is not null)
        and not (due_day is not null and due_at is not null)
        and (estimate_minutes is null or estimate_minutes > 0)))
);

create table public.task_contexts (
  user_id    uuid not null default auth.uid() references auth.users on delete cascade,
  task_id    uuid not null,
  context_id uuid not null,
  present    boolean not null,
  clocks     jsonb not null,
  server_seq bigint not null,
  server_at  timestamptz not null default now(),
  primary key (user_id, task_id, context_id)
);

create table public.commitments (
  user_id      uuid not null default auth.uid() references auth.users on delete cascade,
  task_id      uuid not null,
  local_day    text not null check (local_day ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'),
  time_zone    text check (char_length(time_zone) <= 100),
  committed_at double precision,
  withdrawn_at double precision,
  completed_at double precision,
  clocks       jsonb not null,
  deleted      boolean generated always as (private.sync_is_tombstoned(clocks)) stored,
  server_seq   bigint not null,
  server_at    timestamptz not null default now(),
  primary key (user_id, task_id, local_day),
  constraint commitments_shape check (
    (time_zone is null and committed_at is null and withdrawn_at is null and completed_at is null)
    or (time_zone is not null and committed_at is not null))
);

-- Pulls read an account's rows after a cursor, in sequence order.
create index projects_seq on public.projects (user_id, server_seq);
create index contexts_seq on public.contexts (user_id, server_seq);
create index tasks_seq on public.tasks (user_id, server_seq);
create index task_contexts_seq on public.task_contexts (user_id, server_seq);
create index commitments_seq on public.commitments (user_id, server_seq);

-- The devices of an account, for the one-Mac Suggestions rule (§5). Not part of the sync protocol: the app reads and writes its
-- own rows directly (and may delete them). A lapsed account keeps pulling, so it may still register and update its devices; a
-- cap and field limits bound what an account can store here.
create table public.devices (
  user_id        uuid not null default auth.uid() references auth.users on delete cascade,
  id             uuid not null,
  name           text not null check (char_length(name) <= 100),
  suggestions_on boolean not null default false,
  last_seen_at   double precision,
  updated_at     timestamptz not null default now(),
  primary key (user_id, id)
);

-- ------------------------------------------------------------------ entitlement

-- True when the caller's plan is beta or pro and has not ended (§9). Reads only the caller's own row.
create or replace function private.sync_can_write() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.entitlements e
    where e.user_id = (select auth.uid())
      and e.plan in ('beta', 'pro')
      and (e.active_until is null or e.active_until > now()))
$$;

-- Every new account gets its entitlement (beta while the beta is open) and its sync head.
create or replace function private.on_auth_user_created() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.entitlements (user_id, plan, source)
  select new.id, case when c.beta_open then 'beta' else 'none' end, 'beta' from public.app_config c where c.id = 1
  on conflict (user_id) do nothing;
  insert into public.sync_heads (user_id) values (new.id) on conflict (user_id) do nothing;
  return new;
end
$$;
create trigger lekon_on_auth_user_created after insert on auth.users
  for each row execute function private.on_auth_user_created();

-- ------------------------------------------------------------------ write guard

-- The API roles may write a synced table only from inside sync_push, which sets a transaction-local marker for the length of
-- its own body and clears it before it returns. Direct REST writes would skip the rate limits, the push block, the input
-- rules and the change sequence. sync_heads is written only by functions that run as their owner, so the API roles never
-- write it. Other roles (the purge job, account deletion's cascade, the service role) are not limited.
create or replace function private.sync_guard() returns trigger
language plpgsql set search_path = '' as $$
begin
  if current_user in ('anon', 'authenticated')
     and (tg_table_name = 'sync_heads' or tg_op = 'DELETE' or current_setting('lekon.sync_push', true) is distinct from 'on') then
    raise exception 'lekon:direct_write' using errcode = '42501',
      detail = 'Synced rows change only through sync_push.';
  end if;
  return coalesce(new, old);
end
$$;

do $$
declare t text;
begin
  foreach t in array array['projects', 'contexts', 'tasks', 'task_contexts', 'commitments', 'sync_heads'] loop
    execute format('create trigger lekon_sync_guard before insert or update or delete on public.%I
                    for each row execute function private.sync_guard()', t);
  end loop;
end
$$;

-- At most 20 devices per account. A device that registers again (an upsert of its own id) is never refused. A new device at
-- the cap takes the place of the one seen longest ago (never seen first), so a fresh device id per sign-in never locks an
-- account out of registering its next Mac. The device running Suggestions (suggestions_on) is never the one replaced.
create or replace function private.devices_cap() returns trigger
language plpgsql security definer set search_path = '' as $$
declare excess bigint;
begin
  perform pg_advisory_xact_lock(hashtextextended('devices:' || new.user_id::text, 0));
  if exists (select 1 from public.devices d where d.user_id = new.user_id and d.id = new.id) then return new; end if;
  excess := (select count(*) from public.devices c where c.user_id = new.user_id) - 19;
  if excess <= 0 then return new; end if;
  delete from public.devices d
  where d.user_id = new.user_id
    and d.id in (select o.id from public.devices o where o.user_id = new.user_id and not o.suggestions_on
                 order by o.last_seen_at asc nulls first, o.updated_at asc, o.id limit excess);
  if (select count(*) from public.devices c where c.user_id = new.user_id) >= 20 then
    raise exception 'lekon:too_many_devices' using errcode = 'P0001', detail = '{"limit": 20}';
  end if;
  return new;
end
$$;
create trigger lekon_devices_cap before insert on public.devices for each row execute function private.devices_cap();

-- ------------------------------------------------------------------ RLS and grants

do $$
declare t text;
begin
  foreach t in array array['projects', 'contexts', 'tasks', 'task_contexts', 'commitments'] loop
    execute format('alter table public.%I enable row level security', t);
    -- Own rows stay readable whatever the plan (§9, B2).
    execute format('create policy own_rows on public.%I for select to authenticated using (user_id = (select auth.uid()))', t);
    execute format('create policy own_insert on public.%I for insert to authenticated
                    with check (user_id = (select auth.uid()) and (select private.sync_can_write()))', t);
    execute format('create policy own_update on public.%I for update to authenticated
                    using (user_id = (select auth.uid()) and (select private.sync_can_write()))
                    with check (user_id = (select auth.uid()))', t);
    -- No delete policy: tombstones only; rows leave with the account (cascade) or the purge job.
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant select, insert, update on public.%I to authenticated', t);
  end loop;
end
$$;

alter table public.devices enable row level security;
create policy own_rows on public.devices for select to authenticated using (user_id = (select auth.uid()));
create policy own_insert on public.devices for insert to authenticated with check (user_id = (select auth.uid()));
create policy own_update on public.devices for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy own_delete on public.devices for delete to authenticated using (user_id = (select auth.uid()));
revoke all on public.devices from anon, authenticated;
grant select, delete, insert (id, name, suggestions_on, last_seen_at), update (name, suggestions_on, last_seen_at, updated_at)
  on public.devices to authenticated;

alter table public.sync_heads enable row level security;
create policy own_head on public.sync_heads for select to authenticated using (user_id = (select auth.uid()));
revoke all on public.sync_heads from anon, authenticated;
grant select on public.sync_heads to authenticated;

alter table public.entitlements enable row level security;
create policy own_entitlement on public.entitlements for select to authenticated using (user_id = (select auth.uid()));
revoke all on public.entitlements from anon, authenticated;
grant select on public.entitlements to authenticated;

alter table public.app_config enable row level security;
create policy readable on public.app_config for select to authenticated using (true);
revoke all on public.app_config from anon, authenticated;
grant select on public.app_config to authenticated;

alter table private.sync_counters enable row level security;
revoke all on private.sync_counters from public, anon, authenticated;

-- Realtime pokes: a device subscribes to its own sync_heads row; RLS keeps everyone else's away.
alter publication supabase_realtime add table public.sync_heads;

revoke all on all functions in schema private from public, anon, authenticated;
grant execute on function private.sync_can_write() to authenticated;
