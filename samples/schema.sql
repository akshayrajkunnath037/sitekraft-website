-- ============================================================================
-- Lucy J Cook Fitness — production database schema (Supabase / Postgres)
-- ============================================================================
-- Paste this whole file into the Supabase SQL Editor and run it once.
-- It is written to be safely re-runnable (idempotent-ish): tables, indexes
-- and functions use IF NOT EXISTS / CREATE OR REPLACE, and policies are
-- dropped and recreated. Re-running will NOT delete data.
--
-- Business rules baked in here:
--   * No online payments. Lucy arranges payment directly with the client,
--     then marks a booking 'confirmed' (or a bundle request 'confirmed').
--   * Members can book 14 days ahead; non-members 7 days ahead.
--     This is enforced server-side by RLS + can_book_slot(), so it cannot
--     be bypassed from the browser.
--   * Capacity is 1 per slot (1-to-1 PT). A partial unique index enforces
--     at most ONE active (pending/approved/confirmed) booking per slot.
--     If group sessions are ever needed, capacity + that index must change.
--   * Admin for now: rajanakshay1996@gmail.com (auto-admin on signup).
--     To hand over to Lucy later, see README.md ("Swap to Lucy later").
--   * No seed customers or bookings. Slots are created only when an admin
--     calls generate_slots() (from the Admin view or the SQL Editor).
--
-- The front-end uses the Supabase ANON key only. Row Level Security (RLS)
-- below is what protects the data. The service-role key must NEVER appear
-- in browser code.
-- ============================================================================


-- ----------------------------------------------------------------------------
-- 1. Extensions
-- ----------------------------------------------------------------------------
create extension if not exists pgcrypto;   -- gen_random_uuid()


-- ----------------------------------------------------------------------------
-- 2. Tables
-- ----------------------------------------------------------------------------

-- One row per registered user, mirroring auth.users.
-- Created automatically by the on_auth_user_created trigger (section 8),
-- which reads name / mobile / tc_accepted_at from signup metadata.
create table if not exists public.profiles (
  id                 uuid primary key references auth.users (id) on delete cascade,
  name               text,
  email              text unique,
  mobile             text,
  role               text not null default 'client'
                       check (role in ('client', 'admin')),
  is_member          boolean not null default false,
  sessions_remaining integer not null default 0 check (sessions_remaining >= 0),
  quiz               jsonb,               -- answers captured at signup
  recommended_bundle text,                -- bundle suggested from the quiz
  tc_accepted_at     timestamptz,
  created_at         timestamptz not null default now()
);

-- Bookable PT slots. starts_at/ends_at are absolute instants (timestamptz);
-- the front-end displays them in Europe/London.
create table if not exists public.slots (
  id           uuid primary key default gen_random_uuid(),
  starts_at    timestamptz not null,
  ends_at      timestamptz not null,
  gym          text not null,
  session_type text not null default 'PT session',
  capacity     integer not null default 1 check (capacity >= 1),
  is_blocked   boolean not null default false,
  created_by   uuid references public.profiles (id) on delete set null,
  created_at   timestamptz not null default now(),
  check (ends_at > starts_at),
  unique (starts_at, gym, session_type)
);

-- A client's request for a slot.
--   pending   -> waiting for Lucy
--   approved  -> Lucy approved it; payment still to arrange directly
--   confirmed -> payment sorted directly with Lucy; session is booked in
--   declined  -> Lucy declined it (frees the slot)
--   cancelled -> client (or admin) cancelled it (frees the slot)
create table if not exists public.bookings (
  id         uuid primary key default gen_random_uuid(),
  client_id  uuid not null references public.profiles (id) on delete cascade,
  slot_id    uuid not null references public.slots (id) on delete cascade,
  status     text not null default 'pending'
               check (status in ('pending', 'approved', 'confirmed', 'declined', 'cancelled')),
  price      numeric(10, 2) check (price is null or price >= 0),
  created_at timestamptz not null default now(),
  decided_at timestamptz,
  decided_by uuid references public.profiles (id) on delete set null
);

-- Capacity = 1 assumption: only one ACTIVE booking may exist per slot.
-- Declined/cancelled bookings do not block the slot, so it can be re-booked.
create unique index if not exists bookings_one_active_per_slot
  on public.bookings (slot_id)
  where status in ('pending', 'approved', 'confirmed');

-- A client asking to buy a bundle / membership. No online payment:
-- Lucy confirms once payment is arranged directly (see
-- confirm_bundle_request() in section 9, which credits the sessions).
create table if not exists public.bundle_requests (
  id          uuid primary key default gen_random_uuid(),
  client_id   uuid not null references public.profiles (id) on delete cascade,
  bundle_name text not null,
  sessions    integer not null check (sessions > 0),
  price       numeric(10, 2) check (price is null or price >= 0),
  status      text not null default 'pending'
                check (status in ('pending', 'confirmed', 'declined')),
  created_at  timestamptz not null default now(),
  decided_at  timestamptz
);

-- Contact-form enquiries. Anyone (even signed-out visitors) may submit;
-- only an admin can read them.
create table if not exists public.enquiries (
  id         uuid primary key default gen_random_uuid(),
  name       text,
  email      text,
  topic      text,
  message    text,
  status     text not null default 'new'
               check (status in ('new', 'read', 'replied', 'closed')),
  created_at timestamptz not null default now()
);

-- Outbound SMS queue. Rows are inserted as 'queued' (by admin actions in
-- the front-end, confirm_bundle_request(), and the reminder job), then the
-- send-sms Edge Function sends them via Twilio and marks sent/failed.
-- Until Twilio is configured, rows simply stay queued — nothing is lost.
create table if not exists public.sms_log (
  id            uuid primary key default gen_random_uuid(),
  client_id     uuid references public.profiles (id) on delete set null,
  booking_id    uuid references public.bookings (id) on delete set null,
  to_mobile     text,
  kind          text not null
                  check (kind in ('approved', 'confirmed', 'reminder_24h', 'declined', 'bundle_confirmed')),
  message       text not null,
  status        text not null default 'queued'
                  check (status in ('queued', 'sent', 'failed')),
  scheduled_for timestamptz default now(),
  created_at    timestamptz not null default now(),
  sent_at       timestamptz
);

-- Helpful lookup indexes.
create index if not exists slots_starts_at_idx        on public.slots (starts_at);
create index if not exists bookings_client_idx        on public.bookings (client_id, created_at desc);
create index if not exists bookings_slot_idx          on public.bookings (slot_id);
create index if not exists bundle_requests_client_idx on public.bundle_requests (client_id, created_at desc);
create index if not exists enquiries_created_idx      on public.enquiries (created_at desc);
create index if not exists sms_log_due_idx            on public.sms_log (status, scheduled_for);


-- ----------------------------------------------------------------------------
-- 3. Helper functions (used by RLS policies)
-- ----------------------------------------------------------------------------
-- SECURITY DEFINER so policy checks can read profiles without recursing
-- into the profiles RLS policies. The function owner bypasses RLS; the
-- functions themselves only ever answer narrow yes/no questions.

-- True when the signed-in user is an admin. The hard-coded email is the
-- bootstrap admin (Akshay for now); swap it when handing over to Lucy.
create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  -- Safe against spoofing: profiles.email is set from auth.users by the
  -- signup trigger, the insert policy requires it to match the JWT email,
  -- and the guard trigger stops a client changing their profile email.
  select exists (
    select 1
    from public.profiles p
    where p.id = auth.uid()
      and (p.role = 'admin' or lower(p.email) = 'rajanakshay1996@gmail.com')
  );
$$;

-- True when the signed-in client may book this slot right now:
-- the slot exists, is in the future, is not blocked, and starts within
-- the client's priority window (members 14 days, non-members 7 days).
-- Note: "slot already taken" is enforced separately by the partial
-- unique index on bookings, so a race for the last slot fails cleanly.
create or replace function public.can_book_slot(p_slot_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.slots s
    join public.profiles p on p.id = auth.uid()
    where s.id = p_slot_id
      and s.is_blocked = false
      and s.starts_at > now()
      and s.starts_at <= now() + case
            when p.is_member then interval '14 days'
            else interval '7 days'
          end
  );
$$;


-- ----------------------------------------------------------------------------
-- 4. Privilege guards (triggers)
-- ----------------------------------------------------------------------------
-- RLS lets a client UPDATE their own profile (name, mobile, quiz, ...).
-- This trigger stops them escalating themselves by also changing
-- role / is_member / sessions_remaining. Admins may change those fields.
-- auth.uid() is null for the SQL Editor / service role, which is trusted.
create or replace function public.guard_profile_privileges()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is not null and not public.is_admin() then
    if new.id                 is distinct from old.id
       or new.email           is distinct from old.email
       or new.role            is distinct from old.role
       or new.is_member       is distinct from old.is_member
       or new.sessions_remaining is distinct from old.sessions_remaining then
      raise exception 'Only an admin can change email, role, membership or sessions remaining.';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists profiles_guard_privileges on public.profiles;
create trigger profiles_guard_privileges
  before update on public.profiles
  for each row execute function public.guard_profile_privileges();

-- A client may only CANCEL their own booking — not move it to another
-- slot, change the price, or approve/confirm it themselves.
create or replace function public.guard_booking_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is not null and not public.is_admin() then
    if new.client_id is distinct from old.client_id
       or new.slot_id   is distinct from old.slot_id
       or new.price     is distinct from old.price
       or new.status    is distinct from 'cancelled' then
      raise exception 'Clients can only cancel their own booking.';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists bookings_guard_update on public.bookings;
create trigger bookings_guard_update
  before update on public.bookings
  for each row execute function public.guard_booking_update();


-- ----------------------------------------------------------------------------
-- 5. Row Level Security
-- ----------------------------------------------------------------------------
alter table public.profiles        enable row level security;
alter table public.slots           enable row level security;
alter table public.bookings        enable row level security;
alter table public.bundle_requests enable row level security;
alter table public.enquiries       enable row level security;
alter table public.sms_log         enable row level security;

-- Base table privileges. RLS policies below then restrict WHICH rows.
-- Start from a clean slate so re-runs cannot leave stray grants behind.
revoke all on public.profiles, public.slots, public.bookings,
              public.bundle_requests, public.enquiries, public.sms_log
  from anon, authenticated;

grant select, insert, update                 on public.profiles        to authenticated;
grant select                                 on public.slots           to anon, authenticated;
grant insert, update, delete                 on public.slots           to authenticated;  -- admin only, via policy
grant select, insert, update                 on public.bookings        to authenticated;
grant select, insert, update                 on public.bundle_requests to authenticated;
grant insert                                 on public.enquiries       to anon, authenticated;
grant select, update                         on public.enquiries       to authenticated;  -- admin only, via policy
grant select, insert, update, delete         on public.sms_log         to authenticated;  -- admin writes, via policy

-- --- profiles ---------------------------------------------------------------
drop policy if exists "profiles: select own or admin" on public.profiles;
create policy "profiles: select own or admin"
  on public.profiles for select to authenticated
  using (id = auth.uid() or public.is_admin());

-- The auth trigger normally creates the profile; this covers a front-end
-- insert fallback. A client cannot insert themselves as admin (unless they
-- are the bootstrap admin email, verified against the JWT email).
drop policy if exists "profiles: insert own" on public.profiles;
create policy "profiles: insert own"
  on public.profiles for insert to authenticated
  with check (
    id = auth.uid()
    and (role = 'client' or lower(email) = 'rajanakshay1996@gmail.com')
    and (email is null
         or lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')))
  );

-- Update own profile (guard trigger protects privileged columns), or admin.
drop policy if exists "profiles: update own or admin" on public.profiles;
create policy "profiles: update own or admin"
  on public.profiles for update to authenticated
  using (id = auth.uid() or public.is_admin())
  with check (id = auth.uid() or public.is_admin());

-- --- slots ------------------------------------------------------------------
-- Everyone (including signed-out visitors) can see future slots.
drop policy if exists "slots: public select future" on public.slots;
create policy "slots: public select future"
  on public.slots for select to anon, authenticated
  using (starts_at > now());

drop policy if exists "slots: admin all" on public.slots;
create policy "slots: admin all"
  on public.slots for all to authenticated
  using (public.is_admin())
  with check (public.is_admin());

-- --- bookings ---------------------------------------------------------------
drop policy if exists "bookings: select own or admin" on public.bookings;
create policy "bookings: select own or admin"
  on public.bookings for select to authenticated
  using (client_id = auth.uid() or public.is_admin());

-- Insert only for yourself, only as 'pending', only for a future,
-- unblocked slot inside your priority window (14d member / 7d non-member).
drop policy if exists "bookings: client insert own pending" on public.bookings;
create policy "bookings: client insert own pending"
  on public.bookings for insert to authenticated
  with check (
    client_id = auth.uid()
    and status = 'pending'
    and public.can_book_slot(slot_id)
  );

-- Client may cancel their own active booking (guard trigger enforces
-- that nothing else changes).
drop policy if exists "bookings: client cancel own" on public.bookings;
create policy "bookings: client cancel own"
  on public.bookings for update to authenticated
  using (
    client_id = auth.uid()
    and status in ('pending', 'approved', 'confirmed')
  )
  with check (
    client_id = auth.uid()
    and status = 'cancelled'
  );

-- Admin can do everything (approve / confirm / decline / cancel, set price,
-- decided_at / decided_by, and insert the matching sms_log row).
drop policy if exists "bookings: admin all" on public.bookings;
create policy "bookings: admin all"
  on public.bookings for all to authenticated
  using (public.is_admin())
  with check (public.is_admin());

-- --- bundle_requests ----------------------------------------------------------
drop policy if exists "bundle_requests: select own or admin" on public.bundle_requests;
create policy "bundle_requests: select own or admin"
  on public.bundle_requests for select to authenticated
  using (client_id = auth.uid() or public.is_admin());

drop policy if exists "bundle_requests: client insert own pending" on public.bundle_requests;
create policy "bundle_requests: client insert own pending"
  on public.bundle_requests for insert to authenticated
  with check (client_id = auth.uid() and status = 'pending');

drop policy if exists "bundle_requests: admin all" on public.bundle_requests;
create policy "bundle_requests: admin all"
  on public.bundle_requests for all to authenticated
  using (public.is_admin())
  with check (public.is_admin());

-- --- enquiries ----------------------------------------------------------------
drop policy if exists "enquiries: anyone insert" on public.enquiries;
create policy "enquiries: anyone insert"
  on public.enquiries for insert to anon, authenticated
  with check (status = 'new');

drop policy if exists "enquiries: admin select" on public.enquiries;
create policy "enquiries: admin select"
  on public.enquiries for select to authenticated
  using (public.is_admin());

drop policy if exists "enquiries: admin update" on public.enquiries;
create policy "enquiries: admin update"
  on public.enquiries for update to authenticated
  using (public.is_admin())
  with check (public.is_admin());

-- --- sms_log ------------------------------------------------------------------
drop policy if exists "sms_log: select own or admin" on public.sms_log;
create policy "sms_log: select own or admin"
  on public.sms_log for select to authenticated
  using (client_id = auth.uid() or public.is_admin());

drop policy if exists "sms_log: admin all" on public.sms_log;
create policy "sms_log: admin all"
  on public.sms_log for all to authenticated
  using (public.is_admin())
  with check (public.is_admin());


-- ----------------------------------------------------------------------------
-- 6. Public availability view
-- ----------------------------------------------------------------------------
-- Lets the (possibly signed-out) front-end show which future slots are
-- free vs booked. It reveals ONLY slot details + a booked/free flag —
-- no client names, emails, mobiles or booking rows.
-- security_invoker = false: the view runs as its owner, so it can see the
-- bookings table to compute is_booked even though anon cannot read it.
create or replace view public.slot_availability
with (security_invoker = false) as
select
  s.id,
  s.starts_at,
  s.ends_at,
  s.gym,
  s.session_type,
  s.capacity,
  s.is_blocked,
  exists (
    select 1
    from public.bookings b
    where b.slot_id = s.id
      and b.status in ('pending', 'approved', 'confirmed')
  ) as is_booked
from public.slots s
where s.starts_at > now();

revoke all on public.slot_availability from anon, authenticated;
grant select on public.slot_availability to anon, authenticated;


-- ----------------------------------------------------------------------------
-- 7. Function execute grants
-- ----------------------------------------------------------------------------
-- is_admin / can_book_slot must be executable by the roles whose policies
-- call them. Admin actions are authenticated-only (never anon); the
-- functions also check is_admin() internally. Calling them from the SQL
-- Editor (auth.uid() is null, trusted) is allowed for setup/testing.
revoke all on function public.is_admin()            from public;
revoke all on function public.can_book_slot(uuid)   from public;
grant execute on function public.is_admin()          to anon, authenticated;
grant execute on function public.can_book_slot(uuid) to authenticated;


-- ----------------------------------------------------------------------------
-- 8. Auto-create a profile when a user signs up
-- ----------------------------------------------------------------------------
-- Reads name / mobile / tc_accepted_at from the signup metadata the
-- front-end passes to supabase.auth.signUp({ options: { data: {...} } }).
-- Google OAuth users get their name from full_name/name automatically;
-- mobile and quiz are collected in the front-end after first sign-in.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tc timestamptz;
begin
  -- Accept tc_accepted_at as an ISO timestamp, or tc_accepted = true.
  begin
    v_tc := nullif(new.raw_user_meta_data ->> 'tc_accepted_at', '')::timestamptz;
  exception when others then
    v_tc := null;
  end;
  if v_tc is null and lower(coalesce(new.raw_user_meta_data ->> 'tc_accepted', '')) = 'true' then
    v_tc := now();
  end if;

  insert into public.profiles (id, name, email, mobile, role, tc_accepted_at)
  values (
    new.id,
    coalesce(new.raw_user_meta_data ->> 'name',
             new.raw_user_meta_data ->> 'full_name'),
    new.email,
    new.raw_user_meta_data ->> 'mobile',
    case when lower(new.email) = 'rajanakshay1996@gmail.com'
         then 'admin' else 'client' end,
    v_tc
  )
  on conflict (id) do update
    set email = excluded.email,
        name  = coalesce(public.profiles.name, excluded.name),
        role  = case when lower(excluded.email) = 'rajanakshay1996@gmail.com'
                     then 'admin' else public.profiles.role end;
  return new;
end;
$$;

revoke all on function public.handle_new_user() from public, anon, authenticated;
revoke all on function public.guard_profile_privileges() from public, anon, authenticated;
revoke all on function public.guard_booking_update()     from public, anon, authenticated;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();


-- ----------------------------------------------------------------------------
-- 9. Admin actions
-- ----------------------------------------------------------------------------

-- Generate bookable slots for the next N days (default 14) at the default
-- gyms and Europe/London start times, 60 minutes each. Existing slots are
-- skipped (unique starts_at+gym+session_type), past times today are
-- skipped, and the number of NEW slots inserted is returned.
-- Admin-only when called through the API; also callable from SQL Editor.
--
-- Examples:
--   select public.generate_slots();                       -- 14 days, defaults
--   select public.generate_slots(21);                     -- 21 days
--   select public.generate_slots(14,
--     array['MP Fit Brighouse'],
--     array[time '07:00', time '17:30']);
create or replace function public.generate_slots(
  p_days         integer default 14,
  p_gyms         text[]  default array['MP Fit Brighouse', 'Aden Fitwell'],
  p_times        time[]  default array[time '07:00', time '09:30', time '12:00',
                                       time '17:30', time '19:00'],
  p_session_type text    default 'PT session'
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_inserted integer;
begin
  if auth.uid() is not null and not public.is_admin() then
    raise exception 'Only an admin can generate slots.';
  end if;
  if p_days is null or p_days < 1 or p_days > 90 then
    raise exception 'p_days must be between 1 and 90.';
  end if;

  with candidate as (
    select
      -- Local wall-clock date+time in Europe/London -> absolute instant.
      -- (timestamp '...' at time zone 'Europe/London') handles BST/GMT.
      ((d::date + t) at time zone 'Europe/London') as starts_at,
      g as gym
    from generate_series(
           (now() at time zone 'Europe/London')::date,
           (now() at time zone 'Europe/London')::date + (p_days - 1),
           interval '1 day'
         ) as d
    cross join unnest(p_gyms)  as g
    cross join unnest(p_times) as t
  ),
  inserted as (
    insert into public.slots (starts_at, ends_at, gym, session_type, created_by)
    select starts_at,
           starts_at + interval '60 minutes',
           gym,
           p_session_type,
           auth.uid()
    from candidate
    where starts_at > now()
    on conflict (starts_at, gym, session_type) do nothing
    returning 1
  )
  select count(*) into v_inserted from inserted;

  return v_inserted;
end;
$$;

revoke all on function public.generate_slots(integer, text[], time[], text)
  from public, anon;
grant execute on function public.generate_slots(integer, text[], time[], text)
  to authenticated;

-- Confirm a bundle request after Lucy has arranged payment directly:
-- marks it confirmed, credits the sessions, sets membership when the
-- bundle name contains "membership", and queues a confirmation SMS.
-- Refuses to run twice, so sessions can never be double-credited.
create or replace function public.confirm_bundle_request(p_request_id uuid)
returns public.bundle_requests
language plpgsql
security definer
set search_path = public
as $$
declare
  v_req     public.bundle_requests;
  v_profile public.profiles;
begin
  if auth.uid() is not null and not public.is_admin() then
    raise exception 'Only an admin can confirm a bundle request.';
  end if;

  select * into v_req
  from public.bundle_requests
  where id = p_request_id
  for update;

  if not found then
    raise exception 'Bundle request % not found.', p_request_id;
  end if;
  if v_req.status <> 'pending' then
    raise exception 'Bundle request is already %; sessions were not credited again.', v_req.status;
  end if;

  update public.bundle_requests
     set status = 'confirmed', decided_at = now()
   where id = p_request_id
   returning * into v_req;

  update public.profiles
     set sessions_remaining = sessions_remaining + v_req.sessions,
         is_member = is_member or (v_req.bundle_name ilike '%membership%')
   where id = v_req.client_id
   returning * into v_profile;

  insert into public.sms_log (client_id, to_mobile, kind, message, scheduled_for)
  values (
    v_req.client_id,
    v_profile.mobile,
    'bundle_confirmed',
    'Hi ' || coalesce(nullif(split_part(v_profile.name, ' ', 1), ''), 'there')
      || ', your ' || v_req.bundle_name || ' is confirmed. '
      || v_req.sessions || ' session(s) added — you now have '
      || v_profile.sessions_remaining || '. See you soon! Lucy x',
    now()
  );

  return v_req;
end;
$$;

revoke all on function public.confirm_bundle_request(uuid) from public, anon;
grant execute on function public.confirm_bundle_request(uuid) to authenticated;

-- Note on booking transitions: approve / confirm / decline are plain
-- admin UPDATEs from the front-end (RLS "bookings: admin all" allows
-- them), e.g.
--   update bookings set status='confirmed', decided_at=now(),
--          decided_by=auth.uid() where id = ...;
-- followed by an admin INSERT into sms_log (kind 'approved' / 'confirmed'
-- / 'declined') so the client gets a text once Twilio is switched on.
-- Sessions are NOT auto-deducted on booking confirmation; Lucy/admin
-- adjusts sessions_remaining in the Admin view (see README assumptions).


-- ----------------------------------------------------------------------------
-- 10. 24-hour reminder queueing (+ pg_cron, commented out)
-- ----------------------------------------------------------------------------
-- Queues a reminder_24h SMS for every confirmed booking starting within
-- the next 24 hours that does not already have one. Idempotent: safe to
-- run hourly. Returns how many reminders were queued.
create or replace function public.queue_booking_reminders()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_queued integer;
begin
  if auth.uid() is not null and not public.is_admin() then
    raise exception 'Only an admin can queue reminders.';
  end if;

  with inserted as (
    insert into public.sms_log (client_id, booking_id, to_mobile, kind, message, scheduled_for)
    select
      b.client_id,
      b.id,
      p.mobile,
      'reminder_24h',
      'Hi ' || coalesce(nullif(split_part(p.name, ' ', 1), ''), 'there')
        || ', reminder: your PT session with Lucy is on '
        || to_char(s.starts_at at time zone 'Europe/London', 'Dy DD Mon at HH24:MI')
        || ' at ' || s.gym || '. See you there!',
      greatest(s.starts_at - interval '24 hours', now())
    from public.bookings b
    join public.slots    s on s.id = b.slot_id
    join public.profiles p on p.id = b.client_id
    where b.status = 'confirmed'
      and s.starts_at > now()
      and s.starts_at <= now() + interval '24 hours'
      and not exists (
        select 1 from public.sms_log l
        where l.booking_id = b.id and l.kind = 'reminder_24h'
      )
    returning 1
  )
  select count(*) into v_queued from inserted;

  return v_queued;
end;
$$;

revoke all on function public.queue_booking_reminders() from public, anon;
grant execute on function public.queue_booking_reminders() to authenticated;

-- To automate reminders + sending, enable pg_cron (Dashboard ->
-- Database -> Extensions -> pg_cron, and pg_net for the HTTP call to the
-- Edge Function), then uncomment and run:
--
--   create extension if not exists pg_cron;
--   create extension if not exists pg_net;
--
--   -- Queue reminders hourly.
--   select cron.schedule(
--     'lucy-queue-reminders', '5 * * * *',
--     $$ select public.queue_booking_reminders(); $$);
--
--   -- Send queued SMS every 15 minutes via the send-sms Edge Function.
--   -- Replace <PROJECT_REF> and <CRON_SECRET>; store the secret in
--   -- Supabase Vault rather than pasting it here long-term.
--   select cron.schedule(
--     'lucy-send-sms', '*/15 * * * *',
--     $$ select net.http_post(
--          url := 'https://<PROJECT_REF>.supabase.co/functions/v1/send-sms',
--          headers := jsonb_build_object(
--            'Content-Type', 'application/json',
--            'x-cron-secret', '<CRON_SECRET>'),
--          body := '{}'::jsonb); $$);
--
-- Alternatively use an external scheduler (e.g. cron-job.org / GitHub
-- Actions) to POST to the Edge Function, and Supabase Dashboard ->
-- Edge Functions -> send-sms -> Schedules if available on the plan.
-- See README.md ("SMS later").


-- ============================================================================
-- Done. Next steps (README.md): Auth settings, Google provider, paste the
-- project URL + anon key into index.html CONFIG, sign up as
-- rajanakshay1996@gmail.com (auto-admin), then generate slots:
--   select public.generate_slots(14);
-- ============================================================================
