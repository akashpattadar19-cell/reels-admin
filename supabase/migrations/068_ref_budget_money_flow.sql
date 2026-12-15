-- 068: রেফার বাজেট সীমা + আয়/খরচ হিসাব
insert into settings (key, value, description) values
  ('ref_budget_monthly_paisa', '0'::jsonb, 'রেফার বোনাসে মাসে সর্বোচ্চ কত খরচ (পয়সা, ০ = সীমা নেই)')
on conflict (key) do nothing;

-- এই বাংলাদেশি মাসে রেফার বাবদ কত টাকা দেওয়া হয়েছে
create or replace function public._ref_month_spent()
returns bigint language sql stable security definer set search_path to 'public' as $$
  select coalesce(sum(amount), 0)::bigint from transactions
  where type in ('referral_bonus', 'referral_tier_bonus', 'agent_target_bonus') and amount > 0 and bucket in ('pending', 'earning')
    and created_at >= (date_trunc('month', now() at time zone 'Asia/Dhaka') at time zone 'Asia/Dhaka');
$$;

-- _check_referral: বাজেট শেষ হলে টাকা দেওয়া থামে; টাস্ক শেষ করা রেফার অপেক্ষায় থাকে, পরের মাসে বাজেট নতুন হলে ক্রন নিজে দিয়ে দেয়
do $$ declare d text; begin
  d := pg_get_functiondef('_check_referral(uuid)'::regprocedure);
  if position('ref_budget_monthly_paisa' in d) > 0 then return; end if;
  d := replace(d, '  update profiles set referral_qualified_at = now() where id = p_user;',
'  if public.setting_int(''ref_budget_monthly_paisa'') > 0 then
    rhost := (select account_type from profiles where id = p.referred_by) = ''host'';
    bonus := case when p.ref_agent then public.setting_int(''agent_ref_bonus_paisa'')::bigint else public._urate(p.referred_by, ''referral_bonus_paisa'') end;
    nb := public.setting_int(case when rhost then ''host_ref_new_user_paisa'' else ''ref_new_user_paisa'' end);
    if public._ref_month_spent() + bonus + greatest(nb, 0) > public.setting_int(''ref_budget_monthly_paisa'') then return; end if;
  end if;
  update profiles set referral_qualified_at = now() where id = p_user;');
  if position('_ref_month_spent()' in d) = 0 then raise exception 'patch failed'; end if;
  execute d;
end $$;

-- এডমিন: আয় বনাম খরচ (আজ / ৭ দিন / ৩০ দিন) + এখনকার দেনা + রেফার বাজেট
create or replace function public.admin_money_flow()
returns json language plpgsql stable security definer set search_path to 'public' as $$
declare r json; cp numeric := greatest(public.setting_int('coin_price_paisa'), 0); net numeric := coalesce(nullif(public.setting_int('play_net_pct'), 0), 70);
  bv numeric := greatest(public.setting_int('bean_value_paisa'), 0); t0 timestamptz := (date_trunc('day', now() at time zone 'Asia/Dhaka') at time zone 'Asia/Dhaka');
begin
  perform public._require_admin();
  with per(k, since) as (values ('today', t0), ('d7', now() - interval '7 days'), ('d30', now() - interval '30 days'), ('all', '-infinity'::timestamptz)),
  calc as (
    select per.k,
      (select coalesce(sum(amount_paisa), 0) from cash_in_requests where status = 'approved' and coalesce(reviewed_at, created_at) >= per.since) as cash_in,
      (select coalesce(round(sum(coins) * cp * net / 100), 0) from play_purchases where status not in ('refunded', 'failed') and created_at >= per.since) as play_in,
      (select coalesce(sum(amount), 0) from transactions where amount > 0 and bucket in ('pending', 'earning') and created_at >= per.since
         and type in ('referral_bonus', 'referral_tier_bonus', 'agent_target_bonus', 'welcome_bonus', 'season_prize', 'contest_prize', 'reward_pool', 'pk_bonus')) as promo_out,
      (select coalesce(sum(amount), 0) from transactions where amount > 0 and bucket in ('pending', 'earning') and created_at >= per.since
         and type in ('view_earning', 'like_earning', 'comment_earning', 'post_like_earning', 'post_comment_earning', 'post_share_earning', 'like_rate_paisa', 'comment_rate_paisa', 'points_convert')) as activity_out,
      (select coalesce(sum(amount), 0) from transactions where amount > 0 and bucket = 'pending' and created_at >= per.since and type in ('gift_received', 'call_earning'))
        + (select coalesce(round(sum(amount) / 100.0 * bv), 0) from transactions where amount > 0 and bucket = 'beans' and created_at >= per.since) as host_share,
      (select coalesce(sum(payable_paisa), 0) from withdraw_requests where status = 'paid' and coalesce(paid_at, reviewed_at, created_at) >= per.since) as paid_out,
      (select count(*) from cash_in_requests where status = 'approved' and coalesce(reviewed_at, created_at) >= per.since) as cash_in_count,
      (select count(*) from profiles where created_at >= per.since) as new_users
    from per)
  select json_build_object(
    'periods', (select json_object_agg(k, json_build_object('cash_in', cash_in, 'play_in', play_in, 'income', cash_in + play_in,
        'promo_out', promo_out, 'activity_out', activity_out, 'host_share', host_share, 'promised', promo_out + activity_out + host_share,
        'paid_out', paid_out, 'net', cash_in + play_in - paid_out, 'cash_in_count', cash_in_count, 'new_users', new_users)) from calc),
    'owed_now', (select coalesce(sum(earning_paisa + pending_paisa), 0) + coalesce(round(sum(beans) / 100.0 * bv), 0) from wallets w join profiles p on p.id = w.user_id where not p.is_official),
    'pending_withdraw', (select coalesce(sum(payable_paisa), 0) from withdraw_requests where status = 'pending'),
    'ref_budget', public.setting_int('ref_budget_monthly_paisa'),
    'ref_spent_month', public._ref_month_spent(),
    'ref_waiting', (select count(*) from profiles p where p.referred_by is not null and p.referral_qualified_at is null and p.referral_blocked is null
                      and coalesce((public._referral_progress(p.id)->>'done')::boolean, false))
  ) into r;
  return r;
end $$;
revoke all on function public.admin_money_flow() from public, anon;
grant execute on function public.admin_money_flow() to authenticated;
