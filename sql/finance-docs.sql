-- ============================================================================
-- Teph Seal delivery board: FINANCE PAPERWORK (sign PDFs + invoice photos)
--
-- Run once in Supabase: SQL Editor > New query > paste all of this > Run.
-- (If it warns about destructive operations, click "Run this query".)
-- Safe to run again. To remove it all, run finance-docs-undo.sql.
-- Needs secure-codes.sql (and the corporate PIN SQL) to have been run first.
--
-- What it does:
--   * Finance uploads a PDF to a car; the shop signs it on a phone.
--   * Detailers can snap 1-2 photos of the printed invoice.
--   * New private "passes" so ONLY devices that entered the store code
--     (or the store's Finance code) can open a store's paperwork.
--   * Each store can have a Finance code (set in Setup).
--   * Paperwork and invoice photos are deleted after 90 days.
--   * PDFs upload in small pieces (each retried) and are fingerprint-checked
--     (SHA-256) so a stored PDF is exactly the file finance picked.
--   * Paperwork search (90 days, stores with finance paperwork ON): area
--     managers, corporate (only its shown stores), finance (own store only).
--   * "Vehicle not here": finance can send a PDF for a dealer trade or ordered
--     vehicle with no car on the board. Never touches cars, timers or stats.
--   * Turned on per store in Setup > Finance paperwork. Off = that store's
--     board works exactly like today.
--   * Does NOT change how cars, settings or any other switch work.
--     The only thing it ever writes on a car is a few small markers
--     (finPending, finInv, finAddon, finSeen) used to draw the badges.
-- ============================================================================
begin;

create extension if not exists pg_cron;

-- ---------- Finance codes (private, next to the store codes) ----------
alter table public.board_secrets add column if not exists fcodes jsonb not null default '{}'::jsonb;

-- ---------- device passes for store / finance devices ----------
create table if not exists public.fd_passes (
  token text primary key,
  store text not null,
  kind text not null check (kind in ('store', 'finance')),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null
);
alter table public.fd_passes enable row level security;
revoke all on public.fd_passes from anon, authenticated;

-- ---------- the paperwork ----------
create table if not exists public.finance_docs (
  id uuid primary key default gen_random_uuid(),
  job_id text not null,
  store text not null,
  name text not null default 'Paperwork',
  pdf text not null,                       -- data:application/pdf;base64,...
  uploaded_by text not null default '',
  created_at timestamptz not null default now(),
  status text not null default 'needs' check (status in ('needs', 'signed', 'override')),
  signer text,
  signer_role text,
  signer_device text,
  sig text,                                -- small PNG of the finger signature
  signed_at timestamptz,
  override_by text,
  override_reason text,
  stock text not null default '',          -- copied from the car at upload, so search still works
  vehicle text not null default '',        -- even after the car is cleared off the board
  customer text not null default '',
  salesperson text not null default '',
  bytes int not null default 0,
  sha256 text not null default '',
  constraint fd_pdf_ok check (length(pdf) <= 5600000 and pdf ~ '^data:application/pdf;base64,[A-Za-z0-9+/=]+$'),
  constraint fd_sig_ok check (sig is null or (length(sig) <= 300000 and sig ~ '^data:image/png;base64,[A-Za-z0-9+/=]+$'))
);
alter table public.finance_docs add column if not exists sig_place jsonb;   -- where the signer tapped (page + spot)
alter table public.finance_docs add column if not exists off_info jsonb;    -- "vehicle not here" paperwork: {"kind":"trade|ordered|","products":[...]}
create index if not exists finance_docs_off on public.finance_docs (store, created_at) where off_info is not null;
create index if not exists finance_docs_job on public.finance_docs (job_id);
create index if not exists finance_docs_store_at on public.finance_docs (store, created_at desc);
alter table public.finance_docs enable row level security;
revoke all on public.finance_docs from anon, authenticated;

create table if not exists public.invoice_photos (
  id uuid primary key default gen_random_uuid(),
  job_id text not null,
  store text not null,
  img text not null,                       -- small JPEG made on the phone
  invoice_no text not null default '',
  taken_by text not null default '',
  created_at timestamptz not null default now(),
  stock text not null default '',
  vehicle text not null default '',
  customer text not null default '',
  salesperson text not null default '',
  constraint inv_img_ok check (length(img) <= 900000 and img ~ '^data:image/jpeg;base64,[A-Za-z0-9+/=]+$')
);
create index if not exists invoice_photos_job on public.invoice_photos (job_id);
create index if not exists invoice_photos_store_at on public.invoice_photos (store, created_at desc);
alter table public.invoice_photos enable row level security;
revoke all on public.invoice_photos from anon, authenticated;

-- ---------- upload pieces (a PDF arrives in ~500 KB pieces, then is put together) ----------
create table if not exists public.fd_up_parts (
  upid uuid not null,
  seq int not null,
  job_id text not null,
  part text not null check (length(part) <= 800000),
  created_at timestamptz not null default now(),
  primary key (upid, seq)
);
alter table public.fd_up_parts enable row level security;
revoke all on public.fd_up_parts from anon, authenticated;

-- ---------- helpers (not callable from phones) ----------
create or replace function public.ts_fd_on(st text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from feature_flags where key = 'findocs:' || st and enabled);
$$;

-- Who is this pass, for this store? Returns 'area', 'corp', 'finance' or 'store'. Otherwise raises need_pass.
create or replace function public.ts_fd_role(tok text, st text)
returns text language plpgsql security definer set search_path = public as $$
declare k text; ok boolean;
begin
  if tok is null or tok = '' then raise exception 'need_pass'; end if;
  if exists (select 1 from board_sessions where token = tok and role = 'area' and expires_at > now()) then
    return 'area';
  end if;
  begin
    execute 'select public.ts_corp_ok($1)' into ok using tok;
  exception when others then ok := false;
  end;
  if coalesce(ok, false) then
    if st = '*' or exists (select 1 from feature_flags where key = 'corp:' || st and enabled) then return 'corp'; end if;
    raise exception 'need_pass';
  end if;
  select kind into k from fd_passes where token = tok and store = st and expires_at > now();
  if k is null or not ts_fd_on(st) then raise exception 'need_pass'; end if;
  return k;
end $$;

-- Recount a car's unsigned paperwork + invoice photos and put the counts on the car (for the badges).
create or replace function public.ts_fd_mark(job text)
returns void language plpgsql security definer set search_path = public as $$
declare n int; v int;
begin
  select count(*) into n from finance_docs where job_id = job and status = 'needs';
  select count(*) into v from invoice_photos where job_id = job;
  update jobs set data = data || jsonb_build_object('finPending', n, 'finInv', v, 'finSeen', (extract(epoch from now()) * 1000)::bigint,
                                     'updatedAt', (extract(epoch from now()) * 1000)::bigint)
  where id::text = job;
end $$;

-- Was this car delivered today (Utah time)?
create or replace function public.ts_fd_today(ms text)
returns boolean language sql stable set search_path = public as $$
  select coalesce(ms, '') ~ '^\d+$' and
    (to_timestamp(ms::bigint / 1000.0) at time zone 'America/Denver')::date = (now() at time zone 'America/Denver')::date;
$$;

-- Delivered in the last 48 hours? (finance can still add paperwork)
create or replace function public.ts_fd_recent(ms text)
returns boolean language sql stable set search_path = public as $$
  select coalesce(ms, '') ~ '^\d+$' and to_timestamp(ms::bigint / 1000.0) > now() - interval '48 hours';
$$;

-- The car's details, copied onto paperwork so search works for 90 days.
create or replace function public.ts_fd_snap(j jsonb)
returns jsonb language sql immutable set search_path = public as $$
  select jsonb_build_object('stock', left(coalesce(j->>'stock', ''), 40),
    'vehicle', left(trim(concat_ws(' ', j->>'year', j->>'make', j->>'model', j->>'color')), 120),
    'customer', left(coalesce(j->>'customer', ''), 120), 'salesperson', left(coalesce(j->>'salesperson', ''), 80));
$$;

-- ---------- sign in: get a pass ----------
-- kind 'store'   = the store code (sales / shop phones)
-- kind 'finance' = the store's Finance code
-- Returns {"store": id, "tok": pass} or null if the code is wrong.
create or replace function public.ts_fd_pass(code text, kind text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare sid text; tok text; sec board_secrets;
begin
  if ts_throttled() then raise exception 'too_many_tries'; end if;
  if kind not in ('store', 'finance') or coalesce(code, '') = '' then return null; end if;
  select * into sec from board_secrets where id = 'settings';
  if kind = 'store' then
    select e.key into sid from jsonb_each_text(coalesce(sec.codes, '{}'::jsonb)) e where e.value = code limit 1;
  else
    select e.key into sid from jsonb_each_text(coalesce(sec.fcodes, '{}'::jsonb)) e where e.value = code limit 1;
    -- a finance code that also matches a store code or the PIN never counts as finance
    if sid is not null and (code = coalesce(sec.master_pin, '')
        or exists (select 1 from jsonb_each_text(coalesce(sec.codes, '{}'::jsonb)) e where e.value = code)) then
      sid := null;
    end if;
  end if;
  if sid is null then insert into board_login_fails (who) values (ts_caller()); return null; end if;
  tok := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
  insert into fd_passes (token, store, kind, expires_at) values (tok, sid, kind, now() + interval '180 days');
  delete from fd_passes where expires_at < now();
  return jsonb_build_object('store', sid, 'tok', tok);
end $$;

-- Is this pass still good? (lets a phone notice it was signed out)
create or replace function public.ts_fd_pass_ok(tok text, st text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  perform ts_fd_role(tok, st); return true;
exception when others then return false;
end $$;

-- Does this store have a Finance code? (no code shown)
create or replace function public.ts_fd_has_fcode(st text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select fcodes ? st from board_secrets where id = 'settings'), false);
$$;

-- ---------- for every phone: how many unsigned PDFs a car has (no paperwork shown) ----------
-- This is the real check when someone taps Delivered.
create or replace function public.ts_fd_pending(job text)
returns int language sql stable security definer set search_path = public as $$
  select count(*)::int from finance_docs where job_id = job and status = 'needs';
$$;

-- Same, plus how many invoice photos the car has (the Delivered check uses this).
create or replace function public.ts_fd_check(job text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('pending', (select count(*) from finance_docs where job_id = job and status = 'needs'),
                            'inv', (select count(*) from invoice_photos where job_id = job));
$$;

-- ---------- the list (no files, so it's fast) ----------
create or replace function public.ts_fd_list(tok text, st text, since timestamptz)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r text;
begin
  r := ts_fd_role(tok, st);
  if st = '*' and r not in ('area', 'corp') then raise exception 'need_pass'; end if;
  return jsonb_build_object(
    'docs', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'job_id', job_id, 'store', store, 'name', name,
        'uploaded_by', uploaded_by, 'created_at', created_at, 'status', status, 'signer', signer, 'signer_role', signer_role,
        'signed_at', signed_at, 'override_by', override_by, 'override_reason', override_reason) order by created_at)
      from finance_docs d where created_at >= since
        and (d.store = st or (st = '*' and (r = 'area' or exists (select 1 from feature_flags f where f.key = 'corp:' || d.store and f.enabled))))), '[]'::jsonb),
    'inv', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'job_id', job_id, 'store', store, 'invoice_no', invoice_no,
        'taken_by', taken_by, 'created_at', created_at) order by created_at)
      from invoice_photos i where created_at >= since
        and (i.store = st or (st = '*' and (r = 'area' or exists (select 1 from feature_flags f where f.key = 'corp:' || i.store and f.enabled))))), '[]'::jsonb));
end $$;

-- One PDF (with its signature).
create or replace function public.ts_fd_get(tok text, did uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare d finance_docs;
begin
  select * into d from finance_docs where id = did;
  if d.id is null then return null; end if;
  perform ts_fd_role(tok, d.store);
  return jsonb_build_object('pdf', d.pdf, 'sig', d.sig, 'name', d.name, 'signer', d.signer, 'signed_at', d.signed_at, 'status', d.status, 'place', d.sig_place);
end $$;

-- One invoice photo.
create or replace function public.ts_inv_get(tok text, pid uuid)
returns text language plpgsql security definer set search_path = public as $$
declare i invoice_photos;
begin
  select * into i from invoice_photos where id = pid;
  if i.id is null then return null; end if;
  perform ts_fd_role(tok, i.store);
  return i.img;
end $$;

-- ---------- finance (or area manager): add a PDF to a car ----------
-- Step 1: send the PDF in pieces (any order, safe to resend a piece).
create or replace function public.ts_fd_up_part(tok text, upid uuid, job text, seq int, part text)
returns void language plpgsql security definer set search_path = public as $$
declare st text;
begin
  select data->>'store' into st from jobs where id::text = job;
  if st is null then raise exception 'no_car'; end if;
  if ts_fd_role(tok, st) not in ('finance', 'area') then raise exception 'need_pass'; end if;
  if seq < 0 or seq > 20 or part !~ '^[A-Za-z0-9+/=]*$' then raise exception 'bad_part'; end if;
  insert into fd_up_parts (upid, seq, job_id, part) values (upid, seq, job, part)
  on conflict on constraint fd_up_parts_pkey do update set part = excluded.part, created_at = now();
end $$;

-- Step 2: put it together, check the fingerprint, save. Safe to call twice (returns the same PDF).
-- Delivered in the last 48 hours -> the car goes back on the board as a Finance add-on.
-- Delivered longer ago -> refused (bring the paper to the shop).
create or replace function public.ts_fd_up_done(tok text, upid uuid, job text, nm text, who text, parts int, sha text)
returns uuid language plpgsql security definer set search_path = public as $$
declare j jsonb; st text; r text; b64 text; n int; raw bytea; sn jsonb;
begin
  select data into j from jobs where id::text = job;
  if j is null then raise exception 'no_car'; end if;
  st := j->>'store';
  r := ts_fd_role(tok, st);
  if r not in ('finance', 'area') then raise exception 'need_pass'; end if;
  if exists (select 1 from finance_docs where id = upid) then            -- already saved (a retry)
    delete from fd_up_parts where fd_up_parts.upid = ts_fd_up_done.upid;
    return upid;
  end if;
  select count(*), string_agg(part, '' order by seq) into n, b64 from fd_up_parts where fd_up_parts.upid = ts_fd_up_done.upid and job_id = job;
  if n <> parts or coalesce(b64, '') = '' then raise exception 'missing_part'; end if;
  begin raw := decode(b64, 'base64'); exception when others then raise exception 'bad_file'; end;
  if encode(substring(raw from 1 for 5), 'escape') <> '%PDF-' then raise exception 'not_pdf'; end if;
  if lower(coalesce(sha, '')) <> encode(sha256(raw), 'hex') then raise exception 'bad_file'; end if;
  if j->>'status' = 'delivered' and coalesce((j->>'finAddon')::boolean, false) = false then
    if not ts_fd_recent(j->>'deliveredAt') then raise exception 'too_old'; end if;
    update jobs set data = data || jsonb_build_object('finAddon', true) where id::text = job;
  end if;
  sn := ts_fd_snap(j);
  insert into finance_docs (id, job_id, store, name, pdf, uploaded_by, stock, vehicle, customer, salesperson, bytes, sha256)
  values (upid, job, st, left(coalesce(nullif(trim(nm), ''), 'Paperwork'), 80), 'data:application/pdf;base64,' || b64, left(coalesce(who, ''), 60),
    sn->>'stock', sn->>'vehicle', sn->>'customer', sn->>'salesperson', length(raw), encode(sha256(raw), 'hex'));
  delete from fd_up_parts where fd_up_parts.upid = ts_fd_up_done.upid;
  perform ts_fd_mark(job);
  return upid;
end $$;

-- ---------- "Vehicle not here": paperwork for dealer trades / ordered vehicles ----------
-- Not tied to a car on the board. Its job_id is 'off:<uuid>', which never matches a car,
-- so signing, viewing, deleting and the 90-day cleanup work the same and no car is ever changed.
create or replace function public.ts_fd_off_part(tok text, st text, grp uuid, upid uuid, seq int, part text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if ts_fd_role(tok, st) <> 'finance' then raise exception 'need_pass'; end if;
  if seq is null or seq < 0 or seq > 20 or part is null or part !~ '^[A-Za-z0-9+/=]*$' then raise exception 'bad_part'; end if;
  insert into fd_up_parts (upid, seq, job_id, part) values (upid, seq, 'off:' || grp::text, part)
  on conflict on constraint fd_up_parts_pkey do update set part = excluded.part, created_at = now()
    where fd_up_parts.job_id = excluded.job_id;
end $$;

-- Put it together, check the fingerprint, save. Safe to call twice.
create or replace function public.ts_fd_off_done(tok text, st text, grp uuid, upid uuid, nm text, who text, parts int, sha text, info jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare b64 text; n int; raw bytea; jid text; veh text; prods jsonb; kd text;
begin
  if ts_fd_role(tok, st) <> 'finance' then raise exception 'need_pass'; end if;
  jid := 'off:' || grp::text;
  if jid is null or upid is null then raise exception 'need_info'; end if;
  if exists (select 1 from finance_docs where id = upid and job_id = jid and store = st) then   -- already saved (a retry)
    delete from fd_up_parts where fd_up_parts.upid = ts_fd_off_done.upid;
    return upid;
  end if;
  if exists (select 1 from finance_docs where id = upid or (job_id = jid and store <> st)) then raise exception 'not_allowed'; end if;
  if coalesce(trim(info->>'year'), '') !~ '^\d{4}$' or coalesce(trim(info->>'make'), '') = '' or coalesce(trim(info->>'model'), '') = ''
     or jsonb_typeof(info->'products') is distinct from 'array' then raise exception 'need_info'; end if;
  select jsonb_agg(left(trim(p), 60)) into prods from (select p from jsonb_array_elements_text(info->'products') p where trim(p) <> '' limit 20) x;
  if prods is null then raise exception 'need_info'; end if;
  kd := case when info->>'kind' in ('trade', 'ordered') then info->>'kind' else '' end;
  veh := left(concat_ws(' ', trim(info->>'year'), trim(info->>'make'), trim(info->>'model')), 120);
  select count(*), string_agg(part, '' order by seq) into n, b64 from fd_up_parts where fd_up_parts.upid = ts_fd_off_done.upid and job_id = jid;
  if n is distinct from parts or coalesce(b64, '') = '' then raise exception 'missing_part'; end if;
  begin raw := decode(b64, 'base64'); exception when others then raise exception 'bad_file'; end;
  if encode(substring(raw from 1 for 5), 'escape') <> '%PDF-' then raise exception 'not_pdf'; end if;
  if lower(coalesce(sha, '')) <> encode(sha256(raw), 'hex') then raise exception 'bad_file'; end if;
  insert into finance_docs (id, job_id, store, name, pdf, uploaded_by, stock, vehicle, customer, salesperson, bytes, sha256, off_info)
  values (upid, jid, st, left(coalesce(nullif(trim(nm), ''), 'Paperwork'), 80), 'data:application/pdf;base64,' || b64, left(coalesce(who, ''), 60),
    left(coalesce(trim(info->>'stock'), ''), 40), veh, left(coalesce(trim(info->>'customer'), ''), 120), left(coalesce(trim(info->>'salesperson'), ''), 80),
    length(raw), encode(sha256(raw), 'hex'), jsonb_build_object('kind', kd, 'products', prods));
  delete from fd_up_parts where fd_up_parts.upid = ts_fd_off_done.upid;
  return upid;
end $$;

-- What's left on one of these: 'sign' (a PDF isn't signed), 'invoice' (signed, no invoice photo and not marked paper copy) or '' (done).
create or replace function public.ts_fd_off_left(job text)
returns text language sql stable security definer set search_path = public as $$
  select case
    when exists (select 1 from finance_docs where job_id = job and status = 'needs') then 'sign'
    when exists (select 1 from invoice_photos where job_id = job) then ''
    when exists (select 1 from finance_docs where job_id = job and coalesce((off_info->>'paper')::boolean, false)) then ''
    when exists (select 1 from finance_docs where job_id = job and off_info is not null) then 'invoice'
    else '' end;
$$;

-- "No photo, paper copy instead" (same choice a car on the board has). Anyone at the store, not corporate.
create or replace function public.ts_fd_off_paper(tok text, job text, who text)
returns void language plpgsql security definer set search_path = public as $$
declare st text;
begin
  select store into st from finance_docs where job_id = job and off_info is not null limit 1;
  if st is null then raise exception 'no_car'; end if;
  if ts_fd_role(tok, st) = 'corp' then raise exception 'not_allowed'; end if;
  update finance_docs set off_info = off_info || jsonb_build_object('paper', true, 'paper_by', left(coalesce(who, ''), 60), 'paper_at', now())
  where job_id = job and off_info is not null;
end $$;

-- The list: everything not finished yet, plus what was signed in the last 7 days. No files, so it's fast.
create or replace function public.ts_fd_off_list(tok text, st text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r text;
begin
  r := ts_fd_role(tok, st);
  if st = '*' and r not in ('area', 'corp') then raise exception 'need_pass'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'job_id', d.job_id, 'store', d.store, 'name', d.name, 'uploaded_by', d.uploaded_by,
      'created_at', d.created_at, 'status', d.status, 'signer', d.signer, 'signed_at', d.signed_at, 'stock', d.stock, 'vehicle', d.vehicle,
      'customer', d.customer, 'salesperson', d.salesperson, 'off', d.off_info, 'todo', t.todo,
      'inv', (select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'invoice_no', i.invoice_no, 'taken_by', i.taken_by, 'created_at', i.created_at) order by i.created_at), '[]'::jsonb)
        from invoice_photos i where i.job_id = d.job_id)) order by d.created_at desc)
    from finance_docs d cross join lateral (select ts_fd_off_left(d.job_id) as todo) t
    where d.off_info is not null and (t.todo <> '' or d.signed_at > now() - interval '7 days')
      and ts_fd_on(d.store)
      and (d.store = st or (st = '*' and (r = 'area' or exists (select 1 from feature_flags f where f.key = 'corp:' || d.store and f.enabled))))), '[]'::jsonb);
end $$;

-- For the shop TV (no pass needed): the unfinished ones as cards. Vehicle, stock, salesperson and products only,
-- the same things the board already shows for any car. No customer, no file names, no paperwork.
create or replace function public.ts_fd_off_cards(st text)
returns jsonb language sql stable security definer set search_path = public as $$
  select case when ts_fd_on(st) then coalesce((select jsonb_agg(row_to_json(x)::jsonb order by x.at) from (
      select job_id, max(store) as store, max(vehicle) as vehicle, max(stock) as stock, max(salesperson) as salesperson,
             jsonb_build_object('kind', (array_agg(off_info order by created_at))[1]->'kind', 'products', (array_agg(off_info order by created_at))[1]->'products') as off,
             (count(*) filter (where status = 'needs'))::int as n, min(created_at) as at, ts_fd_off_left(job_id) as todo
        from finance_docs where store = st and off_info is not null group by job_id) x where x.todo <> ''), '[]'::jsonb)
    else '[]'::jsonb end;
$$;

-- One car's paperwork list (for cars older than the 2-day list, e.g. opened from search).
create or replace function public.ts_fd_job(tok text, job text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare st text; r text;
begin
  select store into st from finance_docs where job_id = job limit 1;
  if st is null then select store into st from invoice_photos where job_id = job limit 1; end if;
  if st is null then select data->>'store' into st from jobs where id::text = job; end if;
  if st is null then return jsonb_build_object('docs', '[]'::jsonb, 'inv', '[]'::jsonb); end if;
  r := ts_fd_role(tok, st);
  return jsonb_build_object(
    'docs', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'job_id', job_id, 'store', store, 'name', name,
        'uploaded_by', uploaded_by, 'created_at', created_at, 'status', status, 'signer', signer, 'signer_role', signer_role,
        'signed_at', signed_at, 'override_by', override_by, 'override_reason', override_reason, 'bytes', bytes) order by created_at)
      from finance_docs where job_id = job), '[]'::jsonb),
    'inv', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'job_id', job_id, 'store', store, 'invoice_no', invoice_no,
        'taken_by', taken_by, 'created_at', created_at) order by created_at)
      from invoice_photos where job_id = job), '[]'::jsonb));
end $$;

-- ---------- Paperwork search (area managers + corporate; finance for their own store) ----------
-- q: words to find (stock #, customer, salesperson, vehicle, invoice #, signer, PDF name). st: a store id or '*'.
-- days: 1-90. status: '' | 'needs' | 'signed' | 'override' | 'paper' | 'noinv'. One row per car, newest first.
create or replace function public.ts_fd_search(tok text, q text, st text, days int, status text, lim int, off int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r text; since timestamptz; pat text; res jsonb; tot int; ps text;
begin
  -- Finance: only their own store (and only while it's ON). Area managers + corporate: their stores.
  select store into ps from fd_passes where token = tok and kind = 'finance' and expires_at > now();
  if ps is not null then
    if not ts_fd_on(ps) then raise exception 'need_pass'; end if;
    r := 'finance'; st := ps;
  else
    r := ts_fd_role(tok, '*');
    if r not in ('area', 'corp') then raise exception 'need_pass'; end if;
  end if;
  since := now() - make_interval(days => greatest(1, least(coalesce(days, 90), 90)));
  pat := '%' || replace(replace(replace(lower(trim(coalesce(q, ''))), '\', '\\'), '%', '\%'), '_', '\_') || '%';
  lim := greatest(1, least(coalesce(lim, 25), 100)); off := greatest(0, coalesce(off, 0));
  with stores_ok as (
    select substr(f.key, 9) as sid from feature_flags f
    where f.key like 'findocs:%' and f.enabled
      and (st = '*' or substr(f.key, 9) = st)
      and (r = 'area' or exists (select 1 from feature_flags c where c.key = 'corp:' || substr(f.key, 9) and c.enabled))
  ),
  items as (
    select d.job_id, d.store, d.created_at, d.stock, d.vehicle, d.customer, d.salesperson,
           lower(concat_ws(' ', d.stock, d.vehicle, d.customer, d.salesperson, d.name, d.signer, d.uploaded_by, d.override_by,
             d.off_info->>'products', case d.off_info->>'kind' when 'trade' then 'dealer trade' when 'ordered' then 'ordered vehicle' end)) as hay
      from finance_docs d where d.created_at >= since and d.store in (select sid from stores_ok)
    union all
    select i.job_id, i.store, i.created_at, i.stock, i.vehicle, i.customer, i.salesperson,
           lower(concat_ws(' ', i.stock, i.vehicle, i.customer, i.salesperson, i.invoice_no, i.taken_by)) as hay
      from invoice_photos i where i.created_at >= since and i.store in (select sid from stores_ok)
  ),
  cars as (
    select job_id, max(store) as store, max(created_at) as last_at, max(stock) as stock, max(vehicle) as vehicle,
           max(customer) as customer, max(salesperson) as salesperson, bool_or(hay like pat escape '\') as hit
      from items group by job_id
  ),
  picked as (
    select c.*, j.data as jd from cars c left join jobs j on j.id::text = c.job_id
    where c.hit
      and (coalesce(status, '') = ''
        or (status in ('needs', 'signed', 'override') and exists (select 1 from finance_docs d where d.job_id = c.job_id and d.status = ts_fd_search.status))
        or (status = 'paper' and (coalesce((j.data->>'invoicePaper')::boolean, false)
          or exists (select 1 from finance_docs d where d.job_id = c.job_id and coalesce((d.off_info->>'paper')::boolean, false))))
        or (status = 'offsite' and c.job_id like 'off:%')
        or (status = 'noinv' and not exists (select 1 from invoice_photos i where i.job_id = c.job_id)))
  )
  ,
  numbered as (select p.*, row_number() over (order by p.last_at desc, p.job_id) as rn, count(*) over () as cnt from picked p)
  -- only the cars on this page get their PDF / invoice lists built (keeps big searches fast)
  select coalesce(max(x.cnt), 0), coalesce(jsonb_agg(row_to_json(x)::jsonb order by x.rn), '[]'::jsonb) into tot, res
  from (
    select n.rn, n.cnt, n.job_id, n.store, n.last_at, n.stock, n.vehicle, n.customer, n.salesperson,
      n.jd->>'deliveredAt' as delivered_at, (coalesce((n.jd->>'invoicePaper')::boolean, false)
        or exists (select 1 from finance_docs d where d.job_id = n.job_id and coalesce((d.off_info->>'paper')::boolean, false))) as paper, (n.jd is null) as cleared,
      coalesce((select d.off_info from finance_docs d where d.job_id = n.job_id and d.off_info is not null limit 1),
        case when n.job_id like 'off:%' then '{}'::jsonb end) as off,
      (select coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'name', d.name, 'status', d.status, 'signer', d.signer, 'signed_at', d.signed_at,
          'override_by', d.override_by, 'override_reason', d.override_reason, 'uploaded_by', d.uploaded_by, 'created_at', d.created_at, 'bytes', d.bytes) order by d.created_at), '[]'::jsonb)
        from finance_docs d where d.job_id = n.job_id) as docs,
      (select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'invoice_no', i.invoice_no, 'taken_by', i.taken_by, 'created_at', i.created_at) order by i.created_at), '[]'::jsonb)
        from invoice_photos i where i.job_id = n.job_id) as inv
    from numbered n where n.rn > off and n.rn <= off + lim
  ) x;
  return jsonb_build_object('total', tot, 'rows', res);
end $$;

-- ---------- anyone at the store (not corporate): sign ----------
-- place = where the signer tapped: {"page":0,"fx":..,"fy":..,"wf":..,"x":..,"y":..,"w":..,"rot":0} (or null = signature page only)
create or replace function public.ts_fd_sign(tok text, did uuid, signer_name text, sig_png text, device text, place jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare d finance_docs; r text;
begin
  select * into d from finance_docs where id = did;
  if d.id is null then raise exception 'no_doc'; end if;
  r := ts_fd_role(tok, d.store);
  if r = 'corp' then raise exception 'need_pass'; end if;
  if d.status <> 'needs' then return; end if;            -- already signed: nothing to do
  if coalesce(trim(signer_name), '') = '' or coalesce(sig_png, '') = '' then raise exception 'need_sig'; end if;
  if place is not null and (jsonb_typeof(place) <> 'object' or length(place::text) > 400
      or jsonb_typeof(place->'page') <> 'number' or jsonb_typeof(place->'x') <> 'number' or jsonb_typeof(place->'y') <> 'number'
      or jsonb_typeof(place->'w') <> 'number' or (place->>'page')::numeric < 0 or (place->>'w')::numeric <= 0) then
    raise exception 'bad_place';
  end if;
  update finance_docs set status = 'signed', signer = left(trim(signer_name), 60), signer_role = r,
    signer_device = left(coalesce(device, ''), 200), sig = sig_png, signed_at = now(), sig_place = place
  where id = did;
  perform ts_fd_mark(d.job_id);
end $$;

-- older pages without placement still work (signature goes on the signature page)
create or replace function public.ts_fd_sign(tok text, did uuid, signer_name text, sig_png text, device text)
returns void language sql security definer set search_path = public as $$
  select public.ts_fd_sign(tok, did, signer_name, sig_png, device, null::jsonb);
$$;

-- ---------- area manager: override (deliver without a signature) ----------
create or replace function public.ts_fd_override(tok text, job text, who text, why text)
returns void language plpgsql security definer set search_path = public as $$
declare st text;
begin
  select data->>'store' into st from jobs where id::text = job;
  if st is null then raise exception 'no_car'; end if;
  if ts_fd_role(tok, st) <> 'area' then raise exception 'need_pass'; end if;
  update finance_docs set status = 'override', override_by = left(coalesce(who, 'Area manager'), 60),
    override_reason = left(coalesce(why, ''), 200), signed_at = now()
  where job_id = job and status = 'needs';
  perform ts_fd_mark(job);
end $$;

-- ---------- delete a PDF: finance before it's signed, area manager any time ----------
create or replace function public.ts_fd_del(tok text, did uuid)
returns void language plpgsql security definer set search_path = public as $$
declare d finance_docs; r text;
begin
  select * into d from finance_docs where id = did;
  if d.id is null then return; end if;
  r := ts_fd_role(tok, d.store);
  if not (r = 'area' or (r = 'finance' and d.status = 'needs')) then raise exception 'not_allowed'; end if;
  delete from finance_docs where id = did;
  perform ts_fd_mark(d.job_id);
end $$;

-- ---------- invoice photos: anyone at the store (not corporate) ----------
create or replace function public.ts_inv_add(tok text, pid uuid, job text, img text, invno text, who text)
returns uuid language plpgsql security definer set search_path = public as $$
declare j jsonb; st text; r text; sn jsonb;
begin
  if exists (select 1 from invoice_photos where id = pid) then return pid; end if;   -- already saved (a retry)
  if job like 'off:%' then   -- "vehicle not here" paperwork: no car, so the details come from the paperwork
    select d.store, jsonb_build_object('stock', d.stock, 'vehicle', d.vehicle, 'customer', d.customer, 'salesperson', d.salesperson) into st, sn
      from finance_docs d where d.job_id = job and d.off_info is not null order by d.created_at limit 1;
    if st is null then raise exception 'no_car'; end if;
  else
    select data into j from jobs where id::text = job;
    if j is null then raise exception 'no_car'; end if;
    st := j->>'store'; sn := ts_fd_snap(j);
  end if;
  r := ts_fd_role(tok, st);
  if r = 'corp' then raise exception 'need_pass'; end if;
  if (select count(*) from invoice_photos where job_id = job) >= 2 then raise exception 'two_max'; end if;
  insert into invoice_photos (id, job_id, store, img, invoice_no, taken_by, stock, vehicle, customer, salesperson)
  values (pid, job, st, img, left(coalesce(trim(invno), ''), 40), left(coalesce(who, ''), 60),
    sn->>'stock', sn->>'vehicle', sn->>'customer', sn->>'salesperson')
  on conflict (id) do nothing;
  if job like 'off:%' then update finance_docs set off_info = off_info - 'paper' - 'paper_by' - 'paper_at' where job_id = job and off_info ? 'paper'; end if;
  perform ts_fd_mark(job);
  return pid;
end $$;

create or replace function public.ts_inv_del(tok text, pid uuid)
returns void language plpgsql security definer set search_path = public as $$
declare i invoice_photos; r text;
begin
  select * into i from invoice_photos where id = pid;
  if i.id is null then return; end if;
  r := ts_fd_role(tok, i.store);
  if r = 'corp' then raise exception 'not_allowed'; end if;
  delete from invoice_photos where id = pid;
  perform ts_fd_mark(i.job_id);
end $$;

-- ---------- catch list: delivered cars with unsigned paperwork (area / corporate) ----------
create or replace function public.ts_fd_catch(tok text, since timestamptz)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r text;
begin
  r := ts_fd_role(tok, '*');
  if r not in ('area', 'corp') then raise exception 'need_pass'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('job_id', j.id::text, 'store', j.data->>'store',
      'stock', j.data->>'stock', 'vehicle', trim(concat_ws(' ', j.data->>'year', j.data->>'make', j.data->>'model')),
      'deliveredAt', j.data->>'deliveredAt', 'unsigned', (select count(*) from finance_docs d where d.job_id = j.id::text and d.status = 'needs'),
      'unverified', coalesce((j.data->>'finUnverified')::boolean, false)) order by j.created_at desc)
    from jobs j
    where j.created_at >= (extract(epoch from since) * 1000)::bigint and j.data->>'status' = 'delivered'   -- jobs.created_at is a number (ms), not a date
      and coalesce((j.data->>'finAddon')::boolean, false) = false
      and (r = 'area' or exists (select 1 from feature_flags f where f.key = 'corp:' || (j.data->>'store') and f.enabled))
      and (exists (select 1 from finance_docs d where d.job_id = j.id::text and d.status = 'needs')
           or coalesce((j.data->>'finUnverified')::boolean, false))), '[]'::jsonb);
end $$;

-- ---------- area manager: how much space paperwork uses ----------
create or replace function public.ts_fd_usage(tok text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform ts_need_area(tok);
  return jsonb_build_object('docs', (select count(*) from finance_docs), 'photos', (select count(*) from invoice_photos),
    'bytes', pg_total_relation_size('public.finance_docs') + pg_total_relation_size('public.invoice_photos') + pg_total_relation_size('public.fd_up_parts'));
end $$;

-- ---------- area manager: Finance codes ----------
create or replace function public.ts_fcodes_get(tok text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform ts_need_area(tok);
  return coalesce((select fcodes from board_secrets where id = 'settings'), '{}'::jsonb);
end $$;

-- code '' = remove that store's Finance code. Signs out that store's old finance devices.
create or replace function public.ts_fcode_set(tok text, st text, code text)
returns void language plpgsql security definer set search_path = public as $$
declare sec board_secrets;
begin
  perform ts_need_area(tok);
  select * into sec from board_secrets where id = 'settings';
  code := trim(coalesce(code, ''));
  if code <> '' then
    if code !~ '^\d{4,6}$' then raise exception 'bad_code'; end if;
    if code = coalesce(sec.master_pin, '')
       or exists (select 1 from jsonb_each_text(coalesce(sec.codes, '{}'::jsonb)) e where e.value = code)
       or exists (select 1 from jsonb_each_text(coalesce(sec.fcodes, '{}'::jsonb)) e where e.value = code and e.key <> st) then
      raise exception 'dup_code';
    end if;
    update board_secrets set fcodes = coalesce(fcodes, '{}'::jsonb) || jsonb_build_object(st, code) where id = 'settings';
  else
    update board_secrets set fcodes = coalesce(fcodes, '{}'::jsonb) - st where id = 'settings';
  end if;
  if (sec.fcodes->>st) is distinct from nullif(code, '') then
    delete from fd_passes where store = st and kind = 'finance';
  end if;
end $$;

revoke all on function public.ts_fd_on(text), public.ts_fd_role(text, text), public.ts_fd_mark(text), public.ts_fd_today(text), public.ts_fd_recent(text), public.ts_fd_snap(jsonb), public.ts_fd_off_left(text)
  from public, anon, authenticated;
grant execute on function
  public.ts_fd_pass(text, text), public.ts_fd_pass_ok(text, text), public.ts_fd_has_fcode(text), public.ts_fd_pending(text), public.ts_fd_check(text),
  public.ts_fd_list(text, text, timestamptz), public.ts_fd_get(text, uuid), public.ts_inv_get(text, uuid),
  public.ts_fd_up_part(text, uuid, text, int, text), public.ts_fd_up_done(text, uuid, text, text, text, int, text),
  public.ts_fd_job(text, text), public.ts_fd_search(text, text, text, int, text, int, int), public.ts_fd_usage(text),
  public.ts_fd_sign(text, uuid, text, text, text), public.ts_fd_sign(text, uuid, text, text, text, jsonb),
  public.ts_fd_override(text, text, text, text), public.ts_fd_del(text, uuid),
  public.ts_fd_off_part(text, text, uuid, uuid, int, text), public.ts_fd_off_done(text, text, uuid, uuid, text, text, int, text, jsonb),
  public.ts_fd_off_list(text, text), public.ts_fd_off_cards(text), public.ts_fd_off_paper(text, text, text),
  public.ts_inv_add(text, uuid, text, text, text, text), public.ts_inv_del(text, uuid),
  public.ts_fd_catch(text, timestamptz), public.ts_fcodes_get(text), public.ts_fcode_set(text, text, text)
to anon, authenticated;

commit;

-- ---------- delete paperwork + invoice photos older than 90 days, every night at 3:15am Utah time ----------
select cron.schedule('ts-findocs-cleanup', '15 9 * * *',
  $$delete from public.finance_docs where created_at < now() - interval '90 days';
    delete from public.invoice_photos where created_at < now() - interval '90 days';
    delete from public.fd_passes where expires_at < now();
    delete from public.fd_up_parts where created_at < now() - interval '1 day';$$);

-- Tell the board's connection about the new functions right away.
notify pgrst, 'reload schema';

-- Quick check: should list fd_passes, fd_up_parts, finance_docs, invoice_photos (4 rows).
select table_name from information_schema.tables
where table_schema = 'public' and table_name in ('finance_docs', 'invoice_photos', 'fd_passes', 'fd_up_parts') order by 1;
