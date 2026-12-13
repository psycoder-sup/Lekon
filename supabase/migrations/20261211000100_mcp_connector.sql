-- The connector runtime gets a dedicated login and no Supabase API key with elevated privileges.
create role lekon_connector nologin;
create role lekon_connector_writer nologin;
grant authenticated to lekon_connector_writer;
grant lekon_connector_writer to postgres;

create schema lekon_connector;
revoke all on schema lekon_connector from public, anon, authenticated, service_role;
grant usage on schema lekon_connector to lekon_connector;
grant usage, create on schema lekon_connector to lekon_connector_writer;

create table lekon_connector.oauth_state (
  kind text not null,
  lookup_key text not null,
  payload jsonb not null,
  expires_at timestamptz not null,
  primary key (kind, lookup_key)
);
create index on lekon_connector.oauth_state (expires_at);
create index on lekon_connector.oauth_state ((payload->>'grantId'));
create index on lekon_connector.oauth_state ((payload->>'uid')) where kind = 'Session';
revoke all on lekon_connector.oauth_state from public, anon, authenticated, service_role;
grant select, insert, update, delete on lekon_connector.oauth_state to lekon_connector;

select cron.schedule('lekon-purge-oauth-state', '41 * * * *',
  'delete from lekon_connector.oauth_state where expires_at <= now()');

create function lekon_connector.account_active(account uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from auth.users
    where id = account and deleted_at is null and not is_anonymous
      and (banned_until is null or banned_until <= now())
  )
$$;
revoke all on function lekon_connector.account_active(uuid) from public, anon, authenticated, service_role;
grant execute on function lekon_connector.account_active(uuid) to lekon_connector, lekon_connector_writer;

-- Both data functions run as a non-bypass role subject to the same native RLS.
-- The broker calls one function per transaction. Claims are transaction-local.
create function lekon_connector.tasks(account uuid, after_id uuid, exact_id uuid, take integer)
returns table (id uuid, title text, status text)
language plpgsql security definer set search_path = '' as $$
begin
  if not lekon_connector.account_active(account) then return; end if;
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', account)::text, true);
  return query select t.id, t.title, t.status
    from public.tasks t
    where t.user_id = account and not t.deleted
      and (after_id is null or t.id > after_id)
      and (exact_id is null or t.id = exact_id)
    order by t.id
    limit least(greatest(take, 1), 101);
end
$$;

create function lekon_connector.capture(account uuid, reference uuid, title text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  ref text := reference::text;
  millis bigint := ('x' || left(replace(ref, '-', ''), 12))::bit(48)::bigint;
  now_ms bigint := floor(extract(epoch from clock_timestamp()) * 1000);
  stamp numeric := millis / 1000.0;
  clock text := lpad(millis::text, 13, '0') || '-0000-b8011252-4f40-4961-8bc5-4f30db2d2510';
  digest bytea := sha256(convert_to('lekon-http-capture:' || account::text || ':' || ref, 'UTF8'));
  task_id uuid;
begin
  if not lekon_connector.account_active(account) then
    return '{"error":{"code":"not_signed_in"}}';
  end if;
  if ref is null or ref !~ '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
    or millis < now_ms - 86400000 or millis > now_ms + 60000 then
    return '{"error":{"code":"invalid_input"}}';
  end if;
  -- The same deterministic UUIDv8 namespace as the local MCP tool.
  digest := set_byte(digest, 6, (get_byte(digest, 6) & 15) | 128);
  digest := set_byte(digest, 8, (get_byte(digest, 8) & 63) | 128);
  task_id := encode(substring(digest from 1 for 16), 'hex')::uuid;
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', account)::text, true);
  return public.sync_push(json_build_array(json_build_object(
    'table', 'tasks', 'id', task_id,
    'fields', json_build_object(
      'title', title, 'notes', null, 'status', 'inbox', 'project_id', null, 'estimate_minutes', null,
      'waiting_on', null, 'waiting_since', null, 'due_day', null, 'due_at', null, 'due_timezone', null,
      'completed_at', null, 'dropped_at', null, 'merged_into', null, 'created_at', stamp,
      'updated_at', stamp, 'source', 'mcp:http'
    ),
    'clocks', json_build_object('title', clock, 'notes', clock, 'state', clock,
      'project', clock, 'estimate', clock, 'meta', clock)
  )));
end
$$;

alter function lekon_connector.tasks(uuid, uuid, uuid, integer) owner to lekon_connector_writer;
alter function lekon_connector.capture(uuid, uuid, text) owner to lekon_connector_writer;
revoke create on schema lekon_connector from lekon_connector_writer;
revoke all on function lekon_connector.tasks(uuid, uuid, uuid, integer),
  lekon_connector.capture(uuid, uuid, text) from public, anon, authenticated, service_role;
grant execute on function lekon_connector.tasks(uuid, uuid, uuid, integer),
  lekon_connector.capture(uuid, uuid, text) to lekon_connector;
