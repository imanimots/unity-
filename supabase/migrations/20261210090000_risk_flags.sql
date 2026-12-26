-- RISK FLAGS — conservative, admin-review-only fraud/abuse monitoring
-- (Phase 2 Item 3). Deliberately minimal and additive, same posture as
-- public.listing_reports/public.review_reports: a signal queue for a
-- human admin to act on, never an enforcement system of its own. No
-- function in this file ever updates accounts, bookings, payments, or
-- listings -- it only ever inserts/updates its own risk_flags row.
--
-- The detection sweep (src/lib/risk/detect.ts, run from
-- /api/internal/risk/scan, the same internal-cron pattern as
-- send-payment-reminders) calls create_or_bump_risk_flag() once per
-- candidate it finds. Re-running the sweep for an already-flagged,
-- still-open pattern bumps the SAME row (via the dedup_key unique
-- constraint) rather than creating a duplicate; an admin's dismissal of
-- a given dedup_key is respected -- the sweep does not reopen it.
--
-- Modeled directly on public.listing_reports (status lifecycle,
-- resolved_at/resolved_by/resolution_note, zero client RLS policies,
-- RPC-gated writes only) and public.admin_intelligence_evaluations
-- (deterministic, fingerprint-keyed signal rows an admin reacts to).

create table if not exists public.risk_flags (
  id                 uuid primary key default gen_random_uuid(),
  flag_type          text not null check (flag_type in ('payment_failure_burst', 'listing_burst', 'booking_burst', 'duplicate_listings', 'abusive_reporting')),
  severity           text not null check (severity in ('low', 'medium', 'high')),
  subject_type       text not null check (subject_type in ('profile', 'listing')),
  subject_id         uuid not null,
  detail             jsonb not null default '{}'::jsonb,
  dedup_key          text not null,
  status             text not null default 'open' check (status in ('open', 'dismissed', 'escalated')),
  occurrence_count   int not null default 1,
  first_detected_at  timestamptz not null default now(),
  last_detected_at   timestamptz not null default now(),
  resolved_at        timestamptz,
  resolved_by        uuid references public.profiles(id),
  resolution_note    text,
  constraint risk_flags_dedup_key_uniq unique (dedup_key)
);

create index if not exists risk_flags_status_idx on public.risk_flags (status) where status = 'open';
create index if not exists risk_flags_subject_idx on public.risk_flags (subject_type, subject_id);

alter table public.risk_flags enable row level security;

-- Postgres has no CREATE POLICY IF NOT EXISTS -- the DROP here mirrors
-- the exact rerun-safety fix applied to
-- supabase/migrations/20261026000000_support_centre_schema.sql (its own
-- CREATE POLICY statements failed live on reconciliation rerun with
-- "policy ... already exists", SQLSTATE 42710) so this migration can
-- never hit the same live failure.
drop policy if exists "risk_flags: admin read" on public.risk_flags;
create policy "risk_flags: admin read" on public.risk_flags
  for select using (exists (select 1 from public.profiles where profiles.id = auth.uid() and profiles.role = 'admin'));

-- Deliberately zero client INSERT/UPDATE/DELETE policy -- rows are
-- written only by the two SECURITY DEFINER functions below, matching
-- every other report/flag table's established convention in this
-- codebase.

comment on table public.risk_flags is 'Conservative, admin-review-only fraud/abuse signal queue (Phase 2 Item 3). Never auto-enforces -- no account restriction, booking change, or payment action follows from a flag automatically. See docs/FRAUD_MONITORING.md for thresholds and false-positive handling.';

-- ─────────────────────────────────────────
-- create_or_bump_risk_flag — the single write path the detection sweep
-- uses. Idempotent per dedup_key: a fresh key inserts a new open flag;
-- an existing OPEN row with the same key has its occurrence_count and
-- detail refreshed in place; an existing DISMISSED/ESCALATED row with
-- the same key is left untouched (the admin's decision on that
-- specific occurrence is final, the sweep never reopens it).
-- ─────────────────────────────────────────
create or replace function public.create_or_bump_risk_flag(
  p_flag_type text,
  p_severity text,
  p_subject_type text,
  p_subject_id uuid,
  p_detail jsonb,
  p_dedup_key text
)
returns public.risk_flags
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row public.risk_flags;
begin
  if auth.role() <> 'service_role' then raise exception 'not authorized'; end if;
  if p_flag_type not in ('payment_failure_burst', 'listing_burst', 'booking_burst', 'duplicate_listings', 'abusive_reporting') then
    raise exception 'invalid flag_type';
  end if;
  if p_severity not in ('low', 'medium', 'high') then raise exception 'invalid severity'; end if;
  if p_subject_type not in ('profile', 'listing') then raise exception 'invalid subject_type'; end if;

  insert into public.risk_flags (flag_type, severity, subject_type, subject_id, detail, dedup_key)
  values (p_flag_type, p_severity, p_subject_type, p_subject_id, p_detail, p_dedup_key)
  on conflict (dedup_key) do update set
    occurrence_count = risk_flags.occurrence_count + 1,
    last_detected_at = now(),
    detail = excluded.detail
  where risk_flags.status = 'open'
  returning * into v_row;

  if v_row.id is null then
    -- The conflicting row exists but is not 'open' (the WHERE clause
    -- on the DO UPDATE excluded it) -- fetch it as-is rather than
    -- erroring; the caller gets back the (untouched) existing row.
    select * into v_row from public.risk_flags where dedup_key = p_dedup_key;
  end if;

  return v_row;
end;
$$;
revoke all on function public.create_or_bump_risk_flag(text, text, text, uuid, jsonb, text) from public, anon, authenticated;
grant execute on function public.create_or_bump_risk_flag(text, text, text, uuid, jsonb, text) to service_role;

-- ─────────────────────────────────────────
-- admin_review_risk_flag — dismiss or escalate an open flag. Escalating
-- is a labeling action only (it marks the row for closer admin
-- attention); it still never itself restricts the subject account or
-- listing -- any resulting account/listing action happens through the
-- existing, separate admin tooling for that entity.
-- ─────────────────────────────────────────
create or replace function public.admin_review_risk_flag(
  p_admin_id uuid,
  p_flag_id uuid,
  p_status text,
  p_resolution_note text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.role() <> 'service_role' then raise exception 'not authorized'; end if;
  if p_status not in ('dismissed', 'escalated') then raise exception 'invalid flag status'; end if;
  if not exists (select 1 from public.profiles where id = p_admin_id and role = 'admin') then
    raise exception 'not authorized';
  end if;

  update public.risk_flags set status = p_status, resolved_at = now(), resolved_by = p_admin_id, resolution_note = p_resolution_note
    where id = p_flag_id and status = 'open';
  if not found then raise exception 'flag not found or already closed'; end if;

  return jsonb_build_object('flag_id', p_flag_id, 'status', p_status);
end;
$$;
revoke all on function public.admin_review_risk_flag(uuid, uuid, text, text) from public, anon, authenticated;
grant execute on function public.admin_review_risk_flag(uuid, uuid, text, text) to service_role;
