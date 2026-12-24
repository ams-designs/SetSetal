-- Sign-in codes without paid SMS (decision D5). Supabase Auth hands each code
-- to keep_sign_in_code() (its "Send SMS" hook) instead of texting it. An admin
-- sees it on the admin screen, calls the number and reads it out.
--
-- A code signs in as that collector, so only admins can read them, and a code
-- goes once it is used or an hour old. Switch the hook on in the dashboard:
-- docs/pilot/launch-checklist.md, step 2.

create table private.sign_in_codes (
  -- One row per number: a new code replaces the last, as it does in Supabase Auth.
  phone text primary key check (phone ~ '^\+[1-9][0-9]{6,14}$'),
  code text not null,
  requested_at timestamptz not null default now()
);
revoke all on table private.sign_in_codes from public, anon, authenticated, service_role;

-- Only Supabase Auth's own role runs the hook, with just the rights it needs.
grant usage on schema private to supabase_auth_admin;
grant select, insert, update, delete on table private.sign_in_codes to supabase_auth_admin;

create function public.keep_sign_in_code(event jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
begin
  delete from private.sign_in_codes where requested_at < now() - interval '1 hour';
  -- Supabase stores the number without the +, so accept it either way.
  insert into private.sign_in_codes (phone, code)
  values ('+' || ltrim(event -> 'user' ->> 'phone', '+'), event -> 'sms' ->> 'otp')
  on conflict (phone) do update set code = excluded.code, requested_at = now();
  return '{}'::jsonb;
end $$;
revoke execute on function public.keep_sign_in_code(jsonb) from public, anon, authenticated, service_role;
grant execute on function public.keep_sign_in_code(jsonb) to supabase_auth_admin;

-- Codes still waiting to be used, oldest first. Security definer, because
-- nobody may read the table or auth.users directly.
create function public.admin_sign_in_codes()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not private.is_admin() then
    raise exception 'only an admin can read sign-in codes' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'phone', s.phone, 'code', s.code, 'requested_at', s.requested_at,
             'listing', (select c.name from public.collectors c where c.owner = u.id order by c.created_at limit 1))
           order by s.requested_at)
      from private.sign_in_codes s
      left join auth.users u on u.phone = ltrim(s.phone, '+')
     where s.requested_at > now() - interval '1 hour'
       and (u.last_sign_in_at is null or u.last_sign_in_at < s.requested_at)), '[]'::jsonb);
end $$;
revoke execute on function public.admin_sign_in_codes() from public, anon;
grant execute on function public.admin_sign_in_codes() to authenticated;

-- The nightly clean-up also removes codes nobody used. The rest is unchanged.
create or replace function private.apply_retention()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  reports_removed integer;
  events_removed integer;
  history_removed integer;
begin
  delete from private.sign_in_codes where requested_at < now() - interval '1 hour';

  delete from public.reports
   where (status <> 'open' and resolved_at < now() - interval '12 months')
      or (status = 'open' and created_at < now() - interval '24 months');
  get diagnostics reports_removed = row_count;

  delete from public.events
   where day < (now() at time zone 'utc')::date - 365;
  get diagnostics events_removed = row_count;

  delete from public.audit_log
   where collector_id is null and created_at < now() - interval '12 months';
  get diagnostics history_removed = row_count;

  return jsonb_build_object('reports', reports_removed, 'events', events_removed, 'history', history_removed);
end $$;
