-- ============================================================================
-- Teph Seal delivery board: REMOVE finance paperwork (undo finance-docs.sql)
--
-- *** DO NOT RUN THIS AS PART OF AN INSTALL OR UPDATE. ***
-- It permanently deletes every uploaded PDF, signature and invoice photo.
-- It is locked: it stops with an error and changes nothing unless you first
-- change the word LOCKED below to DELETE.
--
-- First turn Finance paperwork OFF for every store in Setup (or let this
-- file do it below). This DELETES all uploaded PDFs, signatures, invoice
-- photos and Finance codes. Cars, settings and other switches are untouched.
-- The small markers on cars (finPending, finInv, finAddon, finSeen,
-- finUnverified, invoicePaper) are cleared so nothing is left behind.
-- ============================================================================
begin;

do $lock$
declare answer text := 'LOCKED';
begin
  if answer <> 'DELETE' then
    raise exception 'STOPPED: nothing was changed. This is the UNDO file. It deletes all finance paperwork. To install or update, run finance-docs.sql instead.';
  end if;
end $lock$;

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
  public.ts_fd_off_list(text, text), public.ts_fd_off_cards(text), public.ts_fd_off_paper(text, text, text), public.ts_fd_off_left(text),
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

-- stop the nightly cleanup
do $c$ begin perform cron.unschedule('ts-findocs-cleanup'); exception when others then null; end $c$;

commit;
