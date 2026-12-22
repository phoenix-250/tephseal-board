-- ============================================================================
-- Teph Seal delivery board: REMOVE finance paperwork (undo finance-docs.sql)
--
-- Run in Supabase: SQL Editor > New query > paste all of this > Run.
-- (It will warn about destructive operations: click "Run this query".)
--
-- First turn Finance paperwork OFF for every store in Setup (or let this
-- file do it below). This DELETES all uploaded PDFs, signatures, invoice
-- photos and Finance codes. Cars, settings and other switches are untouched.
-- The small markers on cars (finPending, finInv, finAddon, finSeen,
-- finUnverified, invoicePaper) are cleared so nothing is left behind.
-- ============================================================================
begin;

-- switches off
update public.feature_flags set enabled = false, updated_at = now()
where key like 'findocs:%' or key like 'invoicenum:%';

drop function if exists
  public.ts_fd_pass(text, text), public.ts_fd_pass_ok(text, text), public.ts_fd_has_fcode(text), public.ts_fd_pending(text), public.ts_fd_check(text),
  public.ts_fd_list(text, text, timestamptz), public.ts_fd_get(text, uuid), public.ts_inv_get(text, uuid),
  public.ts_fd_up_part(text, uuid, text, int, text), public.ts_fd_up_done(text, uuid, text, text, text, int, text),
  public.ts_fd_job(text, text), public.ts_fd_search(text, text, text, int, text, int, int), public.ts_fd_usage(text),
  public.ts_fd_upload(text, text, text, text, text), public.ts_fd_sign(text, uuid, text, text, text), public.ts_fd_sign(text, uuid, text, text, text, jsonb),
  public.ts_fd_off_part(text, text, uuid, uuid, int, text), public.ts_fd_off_done(text, text, uuid, uuid, text, text, int, text, jsonb),
  public.ts_fd_off_list(text, text), public.ts_fd_off_cards(text),
  public.ts_fd_override(text, text, text, text), public.ts_fd_del(text, uuid),
  public.ts_inv_add(text, uuid, text, text, text, text), public.ts_inv_add(text, text, text, text, text), public.ts_inv_del(text, uuid),
  public.ts_fd_catch(text, timestamptz), public.ts_fcodes_get(text), public.ts_fcode_set(text, text, text),
  public.ts_fd_on(text), public.ts_fd_role(text, text), public.ts_fd_mark(text), public.ts_fd_today(text), public.ts_fd_recent(text), public.ts_fd_snap(jsonb);

drop table if exists public.finance_docs;
drop table if exists public.invoice_photos;
drop table if exists public.fd_passes;
drop table if exists public.fd_up_parts;
alter table public.board_secrets drop column if exists fcodes;

-- clear the markers on cars
update public.jobs
set data = data - 'finPending' - 'finInv' - 'finAddon' - 'finSeen' - 'finUnverified' - 'invoicePaper'
where data ?| array['finPending', 'finInv', 'finAddon', 'finSeen', 'finUnverified', 'invoicePaper'];

commit;

-- stop the nightly cleanup (ignore an error here if it was never scheduled)
select cron.unschedule('ts-findocs-cleanup');
