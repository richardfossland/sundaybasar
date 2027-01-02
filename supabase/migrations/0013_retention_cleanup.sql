-- 0013 — retention: delete a session 30 days after its last activity.
-- Idempotent (create or replace + reschedule). The owner runs this by hand in
-- the Supabase SQL editor after 0012.
--
-- Applies to EVERY basar and auction, signed-in owner (host_user_id) or not.
--
-- Last activity = the newest timestamp on the session or any of its rows,
-- including sessions.last_activity_at (added here), which triggers stamp on
-- edits that otherwise leave no trace. No backfill: edits made before this
-- migration was applied are not known. The auction deadline counts too: a stille auction with a future deadline is never
-- deleted, and the 30 days run from the close of bidding at the earliest.
--
-- Only the session row is deleted. Every other table in `basar` hangs off it
-- with ON DELETE CASCADE, directly or through players / auction_items
-- (0001, 0007-0009).
--
-- NOT covered: prize / item images in the Storage bucket `basar-prizes`
-- (`<sessionId>/...`). SQL must not touch storage; the files stay behind.
--
-- Re-running 0001 grants EXECUTE on all basar functions to anon/authenticated
-- again, so this file must be re-run after re-running 0001.

alter table basar.sessions add column if not exists last_activity_at timestamptz;

-- Any UPDATE of the session row (settings, phase, round, draw state) is activity.
create or replace function basar.stamp_session_activity()
returns trigger
language plpgsql
set search_path = basar, pg_temp
as $$
begin
  new.last_activity_at = now();
  return new;
end;
$$;

drop trigger if exists sessions_stamp_activity on basar.sessions;
create trigger sessions_stamp_activity
  before update on basar.sessions
  for each row execute function basar.stamp_session_activity();

-- Edits to prizes and auction items count for their session. The parent is only
-- written when its stamp is over an hour old: every session UPDATE is broadcast
-- over realtime to all phones and locks the row, and bids update auction_items.
create or replace function basar.stamp_parent_session_activity()
returns trigger
language plpgsql
security definer
set search_path = basar, pg_temp
as $$
declare
  sid uuid;
begin
  if tg_op = 'DELETE' then
    sid := old.session_id;
  else
    sid := new.session_id;
  end if;
  update basar.sessions
     set last_activity_at = now()
   where id = sid
     and (last_activity_at is null or last_activity_at < now() - interval '1 hour');
  return null;
end;
$$;

drop trigger if exists prizes_stamp_session on basar.prizes;
create trigger prizes_stamp_session
  after insert or update or delete on basar.prizes
  for each row execute function basar.stamp_parent_session_activity();

drop trigger if exists auction_items_stamp_session on basar.auction_items;
create trigger auction_items_stamp_session
  after insert or update or delete on basar.auction_items
  for each row execute function basar.stamp_parent_session_activity();

create or replace function basar.cleanup_old_sessions()
returns integer
language plpgsql
security definer
set search_path = basar, pg_temp
as $$
declare
  removed integer;
begin
  delete from basar.sessions s
   where s.created_at < now() - interval '30 days'
     -- greatest() ignores the NULLs from empty child tables.
     and greatest(
           s.created_at,
           s.last_activity_at,
           (select max(e.created_at) from basar.events e where e.session_id = s.id),
           (select max(p.created_at) from basar.players p where p.session_id = s.id),
           (select max(a.created_at) from basar.allocations a where a.session_id = s.id),
           (select max(l.created_at) from basar.lots l where l.session_id = s.id),
           (select max(pr.created_at) from basar.prizes pr where pr.session_id = s.id),
           (select max(greatest(d.created_at, d.revealed_at))
              from basar.draws d where d.session_id = s.id),
           (select max(greatest(i.created_at, i.dutch_started_at, i.deadline))
              from basar.auction_items i where i.session_id = s.id),
           (select max(b.created_at)
              from basar.auction_bids b
              join basar.auction_items i on i.id = b.item_id
             where i.session_id = s.id),
           (select max(greatest(st.created_at, st.paid_at))
              from basar.auction_settlements st
              join basar.auction_items i on i.id = st.item_id
             where i.session_id = s.id),
           (select max(m.updated_at)
              from basar.auction_proxy_maxes m
              join basar.auction_items i on i.id = m.item_id
             where i.session_id = s.id)
         ) < now() - interval '30 days';
  get diagnostics removed = row_count;
  return removed;
end;
$$;

-- 0001 grants EXECUTE on new basar functions to anon/authenticated by default,
-- and Postgres grants it to PUBLIC. Only pg_cron (as the owner) calls this.
revoke execute on function basar.cleanup_old_sessions() from public, anon, authenticated;
revoke execute on function basar.stamp_session_activity() from public, anon, authenticated;
revoke execute on function basar.stamp_parent_session_activity() from public, anon, authenticated;

-- Daily at 04:45 UTC. Job names are shared across the whole database.
-- Skipped on a plain Postgres without pg_cron (tests, CI).
do $$
begin
  if not exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    raise notice 'pg_cron is not available: cleanup-basar-old-sessions was NOT scheduled';
    return;
  end if;
  create extension if not exists pg_cron;
  if exists (select 1 from cron.job where jobname = 'cleanup-basar-old-sessions') then
    perform cron.unschedule('cleanup-basar-old-sessions');
  end if;
  perform cron.schedule(
    'cleanup-basar-old-sessions',
    '45 4 * * *',
    'select basar.cleanup_old_sessions()'
  );
end $$;
