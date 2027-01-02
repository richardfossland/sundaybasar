-- 0013 — retention cleanup. Runs in its own psql session after the other suites.
\set ON_ERROR_STOP on
set search_path = basar, public;

create or replace function pg_temp.assert_true(cond bool, label text) returns void language plpgsql as $$
begin
  if not coalesce(cond, false) then raise exception 'FAIL [%]: expected true', label; end if;
  raise notice 'PASS [%]', label;
end $$;

create temp table cases (sid uuid, label text, keep bool);

-- A session with at least one row in EVERY basar table, all stamped `age` ago.
create or replace function pg_temp.seed(p_label text, p_keep bool, p_age interval)
returns uuid language plpgsql as $$
declare t timestamptz := now() - p_age;
  sid uuid; pid uuid; aid uuid; lid uuid; prid uuid; iid uuid;
begin
  insert into basar.sessions (code, host_id, tildeling, trekning, created_at)
    values ('R:' || p_label, 'h', 'gratis', 'klassisk', t) returning id into sid;
  insert into basar.host_secrets (session_id) values (sid);
  insert into basar.players (session_id, name, created_at)
    values (sid, 'Ola', t) returning id into pid;
  insert into basar.player_secrets (player_id) values (pid);
  insert into basar.lot_counters (session_id, round, last_number) values (sid, 1, 1);
  insert into basar.allocations (session_id, player_id, round, count, from_number, to_number, kind, created_at)
    values (sid, pid, 1, 1, 1, 1, 'kjop', t) returning id into aid;
  insert into basar.lots (session_id, round, number, player_id, allocation_id, created_at)
    values (sid, 1, 1, pid, aid, t) returning id into lid;
  insert into basar.prizes (session_id, name, position, created_at)
    values (sid, 'Kake', 1, t) returning id into prid;
  insert into basar.draws (session_id, prize_id, round, lot_id, lot_number, player_id, player_name, created_at, revealed_at)
    values (sid, prid, 1, lid, 1, pid, 'Ola', t, t);
  insert into basar.events (session_id, type, created_at) values (sid, 'x', t);
  insert into basar.auction_items (session_id, position, title, category, format, deadline,
      dutch_started_at, current_leader_player_id, winner_player_id, created_at)
    values (sid, 1, 'Genser', 'gjenstand', 'stille', t, t, pid, pid, t) returning id into iid;
  insert into basar.auction_bids (item_id, player_id, amount, kind, created_at)
    values (iid, pid, 100, 'manual', t);
  insert into basar.auction_proxy_maxes (item_id, player_id, max_amount, updated_at)
    values (iid, pid, 200, t);
  insert into basar.auction_settlements (item_id, player_id, amount, paid, paid_at, created_at)
    values (iid, pid, 100, true, t, t);
  insert into cases values (sid, p_label, p_keep);
  return sid;
end $$;

-- Fixtures are backdated rows: keep the activity triggers from stamping them.
set session_replication_role = replica;

do $$
declare sid uuid; src record;
  recent constant text := 'now() - interval ''1 day''';
begin
  perform pg_temp.seed('old', false, interval '90 days');
  perform pg_temp.seed('31-days', false, interval '31 days');
  perform pg_temp.seed('29-days', true, interval '29 days');
  perform pg_temp.seed('fresh', true, interval '0');

  sid := pg_temp.seed('old-owned', false, interval '90 days');
  update basar.sessions set host_user_id = gen_random_uuid(), kind = 'auksjon' where id = sid;

  -- old, no child rows at all
  insert into basar.sessions (code, host_id, tildeling, trekning, created_at)
    values ('R:empty', 'h', 'kjop', 'klassisk', now() - interval '90 days') returning id into sid;
  insert into cases values (sid, 'old-empty', false);

  sid := pg_temp.seed('future-deadline', true, interval '90 days');
  update basar.auction_items set deadline = now() + interval '60 days' where session_id = sid;

  -- each timestamp alone keeps an otherwise old session
  for src in select * from (values
      ('events', 'created_at'), ('players', 'created_at'), ('allocations', 'created_at'),
      ('lots', 'created_at'), ('prizes', 'created_at'), ('draws', 'created_at'),
      ('draws', 'revealed_at'), ('auction_items', 'created_at'),
      ('auction_items', 'dutch_started_at'), ('auction_items', 'deadline'),
      ('auction_bids', 'created_at'), ('auction_settlements', 'created_at'),
      ('auction_settlements', 'paid_at'), ('auction_proxy_maxes', 'updated_at')
    ) v(tbl, col)
  loop
    sid := pg_temp.seed('recent ' || src.tbl || '.' || src.col, true, interval '90 days');
    if src.tbl in ('auction_bids', 'auction_settlements', 'auction_proxy_maxes') then
      execute format('update basar.%I set %I = %s where item_id in
        (select id from basar.auction_items where session_id = $1)', src.tbl, src.col, recent) using sid;
    else
      execute format('update basar.%I set %I = %s where session_id = $1', src.tbl, src.col, recent) using sid;
    end if;
  end loop;

  sid := pg_temp.seed('old last_activity_at', false, interval '90 days');
  update basar.sessions set last_activity_at = now() - interval '40 days' where id = sid;
end $$;

set session_replication_role = origin;

-- Edits that leave no timestamp of their own, with the triggers on.
create or replace function pg_temp.seed_old(p_label text, p_keep bool)
returns uuid language plpgsql as $$
declare sid uuid;
begin
  set session_replication_role = replica;
  sid := pg_temp.seed(p_label, p_keep, interval '40 days');
  set session_replication_role = origin;
  return sid;
end $$;

do $$
declare sid uuid; stamp timestamptz;
begin
  sid := pg_temp.seed_old('root settings updated now', true);
  update basar.sessions set vipps_number = '12345' where id = sid;

  sid := pg_temp.seed_old('root phase updated now', true);
  update basar.sessions set phase = 'ended' where id = sid;

  sid := pg_temp.seed_old('prize edited now', true);
  update basar.prizes set name = 'Bolle' where session_id = sid;

  sid := pg_temp.seed_old('prize removed now', true);
  delete from basar.draws where session_id = sid;
  delete from basar.prizes where session_id = sid;
  -- R4 expects one row per table in every kept session
  set session_replication_role = replica;
  insert into basar.prizes (session_id, name, position, created_at)
    values (sid, 'Saft', 1, now() - interval '40 days');
  insert into basar.draws (session_id, prize_id, round, lot_number, player_name, created_at)
    select sid, id, 1, 1, 'Ola', now() - interval '40 days' from basar.prizes where session_id = sid;
  set session_replication_role = origin;

  sid := pg_temp.seed_old('auction item edited now', true);
  update basar.auction_items set title = 'Lue' where session_id = sid;

  -- a recent stamp is not rewritten (no extra realtime event per bid)
  set session_replication_role = replica;
  update basar.sessions set last_activity_at = now() - interval '10 minutes' where id = sid;
  set session_replication_role = origin;
  select last_activity_at into stamp from basar.sessions where id = sid;
  update basar.auction_items set title = 'Skjerf' where session_id = sid;
  perform pg_temp.assert_true(
    (select last_activity_at = stamp from basar.sessions where id = sid),
    'R0: a stamp under an hour old is left alone');
end $$;

do $$
declare expected int; removed int; c record; tbl text; n int; orphans int;
begin
  perform pg_temp.assert_true(
    not has_function_privilege('anon', 'basar.cleanup_old_sessions()', 'execute'),
    'R1: anon cannot execute cleanup_old_sessions');
  perform pg_temp.assert_true(
    not has_function_privilege('authenticated', 'basar.cleanup_old_sessions()', 'execute'),
    'R1: authenticated cannot execute cleanup_old_sessions');

  select count(*) into expected from cases where not keep;
  removed := basar.cleanup_old_sessions();
  perform pg_temp.assert_true(removed = expected,
    format('R2: returns the number of deleted sessions (%s, expected %s)', removed, expected));

  for c in select * from cases loop
    perform pg_temp.assert_true(
      exists (select 1 from basar.sessions where id = c.sid) = c.keep,
      format('R3: %s %s', c.label, case when c.keep then 'kept' else 'deleted' end));
  end loop;

  -- every seeded child row of a deleted session is gone, none of a kept one
  select count(*) into expected from cases where keep;
  foreach tbl in array array['host_secrets', 'players', 'lot_counters', 'allocations',
      'lots', 'prizes', 'draws', 'events', 'auction_items'] loop
    execute format('select count(*) from basar.%I x join cases c on c.sid = x.session_id', tbl) into n;
    execute format('select count(*) from basar.%I x where not exists
      (select 1 from basar.sessions s where s.id = x.session_id)', tbl) into orphans;
    perform pg_temp.assert_true(n = expected and orphans = 0, 'R4: ' || tbl || ' follows its session');
  end loop;
  foreach tbl in array array['auction_bids', 'auction_proxy_maxes', 'auction_settlements'] loop
    execute format('select count(*) from basar.%I x join basar.auction_items i on i.id = x.item_id
      join cases c on c.sid = i.session_id', tbl) into n;
    execute format('select count(*) from basar.%I x where not exists
      (select 1 from basar.auction_items i where i.id = x.item_id)', tbl) into orphans;
    perform pg_temp.assert_true(n = expected and orphans = 0, 'R4: ' || tbl || ' follows its item');
  end loop;
  select count(*) into orphans from basar.player_secrets x
    where not exists (select 1 from basar.players p where p.id = x.player_id);
  perform pg_temp.assert_true(orphans = 0, 'R4: player_secrets follows its player');

  perform pg_temp.assert_true(basar.cleanup_old_sessions() = 0, 'R5: second run deletes nothing');
end $$;

do $$ begin raise notice 'ALL RETENTION TESTS PASSED'; end $$;
