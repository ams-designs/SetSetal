-- Sign-in codes are kept for admins only, and go once used or an hour old.
begin;
create extension if not exists pgtap with schema extensions;
select plan(17);

insert into auth.users (id, phone, last_sign_in_at) values
  ('00000000-0000-0000-0000-00000000000a', null, null),
  ('00000000-0000-0000-0000-00000000000b', '220877000001', now() - interval '1 day'),
  ('00000000-0000-0000-0000-00000000000c', '220877000002', null);
insert into public.admins (user_id) values ('00000000-0000-0000-0000-00000000000a');
insert into public.collectors (id, owner, name, vehicle_type) values
  ('10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000b', 'Cart', 'donkey-cart');

-- Supabase Auth ------------------------------------------------------------------
set local role supabase_auth_admin;
select is(public.keep_sign_in_code('{"user":{"phone":"+220877000001"},"sms":{"otp":"111111"}}'), '{}'::jsonb,
  'the hook answers with an empty object, which means sent');
select lives_ok($$select public.keep_sign_in_code('{"user":{"phone":"220877000001"},"sms":{"otp":"222222"}}')$$,
  'a second code for the same number, without the +, is accepted');
select lives_ok($$select public.keep_sign_in_code('{"user":{"phone":"+220877000002"},"sms":{"otp":"333333"}}')$$,
  'a new collector gets a code');
select throws_ok($$select public.keep_sign_in_code('{"user":{},"sms":{"otp":"444444"}}')$$, '23502', null,
  'a request without a number fails instead of being lost');

-- Everyone else ------------------------------------------------------------------
reset role;
set local role anon;
select set_config('request.jwt.claims', '', true);
select throws_ok($$select public.admin_sign_in_codes()$$, '42501', null, 'anon cannot read codes');
select throws_ok($$select public.keep_sign_in_code('{}')$$, '42501', null, 'anon cannot run the hook');
select throws_ok($$select * from private.sign_in_codes$$, '42501', null, 'anon cannot read the table');

reset role;
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000b"}', true);
select throws_ok($$select public.admin_sign_in_codes()$$, '42501', null, 'a collector cannot read codes, not even their own');
select throws_ok($$select public.keep_sign_in_code('{}')$$, '42501', null, 'a collector cannot run the hook');
select throws_ok($$select * from private.sign_in_codes$$, '42501', null, 'a collector cannot read the table');

-- An admin -----------------------------------------------------------------------
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000a"}', true);
select is((select jsonb_agg(jsonb_build_array(e ->> 'phone', e ->> 'code', e ->> 'listing') order by e ->> 'phone')
             from jsonb_array_elements(public.admin_sign_in_codes()) e),
  '[["+220877000001", "222222", "Cart"], ["+220877000002", "333333", null]]'::jsonb,
  'an admin sees the newest code for each number, and whose listing it is');
select throws_ok($$select * from private.sign_in_codes$$, '42501', null, 'an admin cannot read the table directly');

-- Used and expired codes -----------------------------------------------------------
reset role;
update auth.users set last_sign_in_at = now() + interval '1 second' where phone = '220877000001';
set local role authenticated;
select is(jsonb_array_length(public.admin_sign_in_codes()), 1, 'a used code is no longer shown');
reset role;
update private.sign_in_codes set requested_at = now() - interval '61 minutes' where phone = '+220877000002';
set local role authenticated;
select is(public.admin_sign_in_codes(), '[]'::jsonb, 'a code over an hour old is no longer shown');

set local role supabase_auth_admin;
select lives_ok($$select public.keep_sign_in_code('{"user":{"phone":"+220877000003"},"sms":{"otp":"555555"}}')$$, 'another request');
reset role;
select is((select count(*)::int from private.sign_in_codes where phone = '+220877000002'), 0, 'which also removes expired codes');
update private.sign_in_codes set requested_at = now() - interval '2 hours';
select private.apply_retention();
select is((select count(*)::int from private.sign_in_codes), 0, 'the nightly clean-up removes the rest');

select * from finish();
rollback;
