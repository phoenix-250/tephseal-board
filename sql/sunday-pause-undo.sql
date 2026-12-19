-- Undo sql/sunday-pause.sql: used-car late emails count every hour again, and the ticker numbers go away.
-- Safe to run more than once.
begin;

do $patch$
declare
  src text; n int; i int;
  pairs text[][] := array[
    array[$q$and ts_biz_ms((u.data->>'createdAt')::bigint, now_ms) > used_max
      and ts_biz_ms((u.data->>'createdAt')::bigint, now_ms) < used_max + win_ms$q$,
          $q$and (u.data->>'createdAt')::bigint + used_max < now_ms
      and (u.data->>'createdAt')::bigint + used_max > now_ms - win_ms$q$],
    array[$q$ts_dur(ts_biz_ms((u.data->>'createdAt')::bigint, now_ms) / 60000.0)$q$,
          $q$ts_dur((now_ms - (u.data->>'createdAt')::bigint) / 60000.0)$q$]
  ];
begin
  src := pg_get_functiondef('public.ts_run_late_alerts()'::regprocedure);
  if position('ts_biz_ms(' in src) = 0 then
    raise notice 'Late emails already count every hour. Nothing changed there.';
  else
    for i in 1 .. array_length(pairs, 1) loop
      n := (length(src) - length(replace(src, pairs[i][1], ''))) / length(pairs[i][1]);
      if n <> 1 then raise exception 'Line % found % times (expected 1). Nothing was changed.', i, n; end if;
      src := replace(src, pairs[i][1], pairs[i][2]);
    end loop;
    execute src;
    raise notice 'Done: late emails are back to counting every hour.';
  end if;
end
$patch$;

drop function if exists public.ts_tv_stats();
drop function if exists public.ts_biz_ms(bigint, bigint);
drop function if exists public.ts_closed_ms(bigint, bigint);
drop function if exists public.ts_num(text);

commit;
