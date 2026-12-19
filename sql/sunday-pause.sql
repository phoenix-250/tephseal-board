-- ============================================================================
-- Closed hours + Shop TV ticker numbers
--   * Used cars: Saturday 8 pm to Monday 8 am (Mountain) no longer counts toward the 48-hour late email.
--     Deliveries are not affected (they always use real time).
--     Changes only the 2 used-car timing lines inside the late-email function that's running now;
--     the emails themselves (who, how often, what they look like) stay exactly the same.
--   * ts_tv_stats(): averages for the shop TV ticker (your store vs every store), numbers only.
-- Safe to run more than once. Undo: sql/sunday-pause-undo.sql
-- ============================================================================

begin;

-- Text -> number, or null if it isn't one (never errors on odd data)
create or replace function public.ts_num(t text)
returns bigint language sql immutable set search_path = public as $$
  select case when t ~ '^\d+(\.\d+)?$' then round(t::numeric)::bigint end;
$$;

-- Closed time (ms) between a and b: every Saturday 8 pm -> Monday 8 am, Mountain time
create or replace function public.ts_closed_ms(a bigint, b bigint)
returns bigint language sql stable set search_path = public as $$
  select case when a is null or b is null or b <= a then 0 else coalesce((
    select sum(greatest(0, least(b, w.e) - greatest(a, w.s)))
    from (
      select (extract(epoch from ((g::date + time '20:00') at time zone 'America/Denver')) * 1000)::bigint as s,
             (extract(epoch from (((g::date + 2) + time '08:00') at time zone 'America/Denver')) * 1000)::bigint as e
      from generate_series((to_timestamp(greatest(a, b - 400::bigint * 86400000) / 1000.0) at time zone 'America/Denver')::date - 2,   -- a window that started on the Saturday 2+ days back has ended by then
                           (to_timestamp(b / 1000.0) at time zone 'America/Denver')::date, interval '1 day') g
      where extract(dow from g) = 6
    ) w), 0)::bigint end;
$$;

-- Open time (ms) from a to b
create or replace function public.ts_biz_ms(a bigint, b bigint)
returns bigint language sql stable set search_path = public as $$
  select case when a is null or b is null or b <= a then 0 else b - a - ts_closed_ms(a, b) end;
$$;

-- ---------- used-car late emails: count open time only ----------
do $patch$
declare
  src text; n int; i int;
  pairs text[][] := array[
    array[$q$and (u.data->>'createdAt')::bigint + used_max < now_ms
      and (u.data->>'createdAt')::bigint + used_max > now_ms - win_ms$q$,
          $q$and ts_biz_ms((u.data->>'createdAt')::bigint, now_ms) > used_max
      and ts_biz_ms((u.data->>'createdAt')::bigint, now_ms) < used_max + win_ms$q$],
    array[$q$ts_dur((now_ms - (u.data->>'createdAt')::bigint) / 60000.0)$q$,
          $q$ts_dur(ts_biz_ms((u.data->>'createdAt')::bigint, now_ms) / 60000.0)$q$]
  ];
begin
  src := pg_get_functiondef('public.ts_run_late_alerts()'::regprocedure);
  if position('ts_biz_ms(' in src) > 0 then
    raise notice 'Used-car late emails already skip closed hours. Nothing changed there.';
  else
    for i in 1 .. array_length(pairs, 1) loop
      n := (length(src) - length(replace(src, pairs[i][1], ''))) / length(pairs[i][1]);
      if n <> 1 then
        raise exception 'Late-email timing line % found % times (expected 1). Nothing was changed.', i, n;
      end if;
      src := replace(src, pairs[i][1], pairs[i][2]);
    end loop;
    execute src;
    raise notice 'Done: used-car late emails skip Saturday 8 pm to Monday 8 am.';
  end if;
end
$patch$;

-- ---------- Shop TV ticker: averages per store and for every store together (last 30 days) ----------
-- Time to delivery starts at whichever is later: when the car was added, or 1 hour before its Ready by.
-- Used cars: added -> Detail & photos done, minus No-keys pauses and closed hours (reclean and retired loaners left out).
create or replace function public.ts_tv_stats()
returns jsonb language sql stable security definer set search_path = public as $$
  with n as (select (extract(epoch from now()) * 1000)::bigint as now_ms),
  dj as (
    select j.data->>'store' as st, ts_num(j.data->>'createdAt') as c, ts_num(j.data->>'dueAt') as d,
           ts_num(j.data->>'readyAt') as r, coalesce(ts_num(j.data->>'pausedMs'), 0) as p
    from jobs j
  ),
  dl as (
    select st, greatest(0, r - s0 - case when s0 = c then p else 0 end) as t
    from (select dj.*, greatest(c, d - 3600000) as s0 from dj, n
          where c is not null and d is not null and r is not null and r > c and r >= n.now_ms - 30::bigint * 86400000) x
  ),
  uj as (
    select u.store as st, ts_num(u.data->>'createdAt') as c,
           coalesce(ts_num(u.data->>'clockStop'), ts_num(u.data->>'doneAt')) as e,
           ts_num(u.data->>'doneAt') as dn, coalesce(ts_num(u.data->>'pausedMs'), 0) as p
    from used_units u
    where u.data->>'stage' = 'done' and coalesce(u.data->>'reclean', '') <> 'true' and coalesce(u.data->>'loaner', '') <> 'true'
  ),
  ul as (
    select st, greatest(0, ts_biz_ms(c, e) - p) as t from uj, n
    where c is not null and e is not null and dn >= n.now_ms - 30::bigint * 86400000
  ),
  per as (
    select coalesce(a.st, b.st) as st, a.av as del, coalesce(a.k, 0) as dn, b.av as used, coalesce(b.k, 0) as un
    from (select st, round(avg(t)) as av, count(*) as k from dl group by st) a
    full join (select st, round(avg(t)) as av, count(*) as k from ul group by st) b on a.st = b.st
  )
  select jsonb_build_object(
    'stores', coalesce((select jsonb_object_agg(st, jsonb_build_object('del', del, 'dn', dn, 'used', used, 'un', un)) from per where st is not null), '{}'::jsonb),
    'region', jsonb_build_object('del', (select round(avg(t)) from dl), 'dn', (select count(*) from dl),
                                 'used', (select round(avg(t)) from ul), 'un', (select count(*) from ul)),
    'at', (select now_ms from n));
$$;

revoke all on function public.ts_num(text), public.ts_closed_ms(bigint, bigint), public.ts_biz_ms(bigint, bigint) from public, anon, authenticated;
revoke all on function public.ts_tv_stats() from public;
grant execute on function public.ts_tv_stats() to anon, authenticated;

commit;

-- Quick check: both should say true.
select 'Used-car late emails skip closed hours' as check, position('ts_biz_ms(' in pg_get_functiondef('public.ts_run_late_alerts()'::regprocedure)) > 0 as ok
union all
select 'Ticker numbers ready', to_regprocedure('public.ts_tv_stats()') is not null;
