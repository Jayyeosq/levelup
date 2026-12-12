-- 0012: head-to-head challenges.
-- One runner challenges another (a friend, or a bot) to the most distance over a
-- set window. Bots accept automatically, so a solo runner always has an opponent.
-- Distance counts app + Apple Health runs (not Strava), same rule as the leaderboard.

create table if not exists public.challenges (
  id            uuid primary key default gen_random_uuid(),
  challenger    uuid not null references public.profiles (id) on delete cascade,
  opponent      uuid not null references public.profiles (id) on delete cascade,
  metric        text not null default 'distance' check (metric in ('distance')),
  duration_days int  not null check (duration_days between 1 and 30),
  status        text not null default 'pending' check (status in ('pending','active','declined','cancelled','done')),
  starts_at     timestamptz,     -- set when accepted
  ends_at       timestamptz,     -- set when accepted
  winner        uuid references public.profiles (id),  -- null once done = tie
  settled       boolean not null default false,
  created_at    timestamptz not null default now(),
  constraint challenge_two_people check (challenger <> opponent)
);
create index if not exists challenges_challenger on public.challenges (challenger, status);
create index if not exists challenges_opponent on public.challenges (opponent, status);

alter table public.challenges enable row level security;
drop policy if exists "challenges: read own" on public.challenges;
create policy "challenges: read own" on public.challenges for select to authenticated
  using (challenger = auth.uid() or opponent = auth.uid());
-- All writes go through the security-definer functions below.

-- Distance a runner covered in a window (app + health, never Strava).
create or replace function public._challenge_km(p_user uuid, p_from timestamptz, p_to timestamptz)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(r.km), 0)::numeric
  from public.runs r
  where r.user_id = p_user and r.source <> 'strava'
    and r.started_at >= p_from and r.started_at < p_to;
$$;
revoke all on function public._challenge_km(uuid, timestamptz, timestamptz) from public, anon, authenticated;

-- Issue a challenge. Returns 'sent' (a human, now pending), 'started' (a bot, live now),
-- 'exists' (you already have a live one with them) or 'not_allowed'.
create or replace function public.issue_challenge(p_opponent uuid, p_duration_days int)
returns text language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid(); v_name text; v_is_bot boolean;
begin
  if v_me is null or p_opponent = v_me then return 'not_allowed'; end if;
  if p_duration_days < 1 or p_duration_days > 30 then return 'not_allowed'; end if;
  select is_bot into v_is_bot from public.profiles where id = p_opponent;
  if v_is_bot is null then return 'not_allowed'; end if;               -- no such runner
  if not (v_is_bot or public.are_friends(v_me, p_opponent)) then return 'not_allowed'; end if;
  if exists (select 1 from public.challenges c
             where c.status in ('pending','active')
               and ((c.challenger = v_me and c.opponent = p_opponent)
                 or (c.challenger = p_opponent and c.opponent = v_me))) then
    return 'exists';
  end if;
  if v_is_bot then
    insert into public.challenges (challenger, opponent, duration_days, status, starts_at, ends_at)
      values (v_me, p_opponent, p_duration_days, 'active', now(), now() + make_interval(days => p_duration_days));
    return 'started';
  end if;
  insert into public.challenges (challenger, opponent, duration_days)
    values (v_me, p_opponent, p_duration_days);
  select username into v_name from public.profiles where id = v_me;
  perform public._send_push(p_opponent, format('@%s challenged you', v_name),
    format('Most distance in %s days — tap to accept.', p_duration_days), 'community');
  return 'sent';
end $$;
revoke all on function public.issue_challenge(uuid, int) from public, anon;
grant execute on function public.issue_challenge(uuid, int) to authenticated;

-- Opponent accepts or declines a pending challenge.
create or replace function public.respond_challenge(p_id uuid, p_accept boolean)
returns text language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid(); c public.challenges; v_name text;
begin
  select * into c from public.challenges where id = p_id;
  if not found or c.opponent <> v_me or c.status <> 'pending' then return 'not_found'; end if;
  if p_accept then
    update public.challenges set status = 'active', starts_at = now(),
      ends_at = now() + make_interval(days => c.duration_days) where id = p_id;
    select username into v_name from public.profiles where id = v_me;
    perform public._send_push(c.challenger, format('@%s accepted your challenge', v_name),
      'It''s on. Most distance wins.', 'community');
    return 'accepted';
  end if;
  update public.challenges set status = 'declined' where id = p_id;
  return 'declined';
end $$;
revoke all on function public.respond_challenge(uuid, boolean) from public, anon;
grant execute on function public.respond_challenge(uuid, boolean) to authenticated;

-- Challenger cancels a still-pending challenge.
create or replace function public.cancel_challenge(p_id uuid)
returns text language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid(); c public.challenges;
begin
  select * into c from public.challenges where id = p_id;
  if not found or c.challenger <> v_me or c.status <> 'pending' then return 'not_found'; end if;
  update public.challenges set status = 'cancelled' where id = p_id;
  return 'cancelled';
end $$;
revoke all on function public.cancel_challenge(uuid) from public, anon;
grant execute on function public.cancel_challenge(uuid) to authenticated;

-- My challenges, with live progress. Settles any that have run out (and pushes the result)
-- when it's read, so there's no cron to run.
create or replace function public.my_challenges()
returns table (
  id uuid, status text, metric text, duration_days int,
  starts_at timestamptz, ends_at timestamptz, role text,
  other_id uuid, other_username text, other_avatar text, other_is_bot boolean,
  my_km numeric, their_km numeric, winner uuid
) language plpgsql volatile security definer set search_path = public as $$
declare v_me uuid := auth.uid(); r public.challenges; v_a numeric; v_b numeric; v_win uuid; v_cname text; v_oname text;
begin
  if v_me is null then return; end if;
  for r in select * from public.challenges c
           where (c.challenger = v_me or c.opponent = v_me) and c.status = 'active' and c.ends_at <= now() and not c.settled loop
    v_a := public._challenge_km(r.challenger, r.starts_at, r.ends_at);
    v_b := public._challenge_km(r.opponent, r.starts_at, r.ends_at);
    v_win := case when v_a > v_b then r.challenger when v_b > v_a then r.opponent else null end;
    update public.challenges set status = 'done', settled = true, winner = v_win where id = r.id;
    select username into v_cname from public.profiles where id = r.challenger;
    select username into v_oname from public.profiles where id = r.opponent;
    perform public._send_push(r.challenger,
      case when v_win = r.challenger then 'You won your challenge 🏆' when v_win is null then 'Challenge tied' else 'Challenge lost' end,
      format('vs @%s · %s–%s km', v_oname, round(v_a, 1), round(v_b, 1)), 'community');
    perform public._send_push(r.opponent,
      case when v_win = r.opponent then 'You won your challenge 🏆' when v_win is null then 'Challenge tied' else 'Challenge lost' end,
      format('vs @%s · %s–%s km', v_cname, round(v_b, 1), round(v_a, 1)), 'community');
  end loop;

  return query
    select c.id, c.status, c.metric, c.duration_days, c.starts_at, c.ends_at,
      case when c.challenger = v_me then 'challenger' else 'opponent' end,
      case when c.challenger = v_me then c.opponent else c.challenger end,
      p.username, p.avatar, p.is_bot,
      public._challenge_km(v_me, coalesce(c.starts_at, now()), coalesce(c.ends_at, now())),
      public._challenge_km(case when c.challenger = v_me then c.opponent else c.challenger end,
                           coalesce(c.starts_at, now()), coalesce(c.ends_at, now())),
      c.winner
    from public.challenges c
    join public.profiles p on p.id = (case when c.challenger = v_me then c.opponent else c.challenger end)
    where (c.challenger = v_me or c.opponent = v_me)
      and c.status in ('pending','active','done')
      and (c.status <> 'done' or c.ends_at > now() - interval '7 days')
    order by array_position(array['active','pending','done'], c.status), c.created_at desc;
end $$;
revoke all on function public.my_challenges() from public, anon;
grant execute on function public.my_challenges() to authenticated;

-- runner_card gains is_bot, so the card knows to offer "Challenge" to bots.
drop function if exists public.runner_card(uuid);
create or replace function public.runner_card(p_user uuid)
returns table (username text, avatar text, home_town text, level int, tiles_held bigint, king_of text[], week_xp bigint, friendship text, is_bot boolean)
language sql stable security definer set search_path = public as $$
  with mine as (
    select distinct s.tile_id from public.tile_scores s
    where s.user_id = p_user and s.day > (now() at time zone 'Asia/Singapore')::date - 30
  ),
  held as (
    select count(*) as n from public._tile_standing(array(select tile_id from mine)) t where t.owner_id = p_user
  ),
  wk as (select (date_trunc('week', now() at time zone 'Asia/Singapore') at time zone 'Asia/Singapore') as start),
  xp as (
    select coalesce(sum(coalesce(r.xp, round(r.km * 10)::int)), 0) as n
    from public.runs r, wk where r.user_id = p_user and r.started_at >= wk.start and r.source <> 'strava'
  )
  select p.username, p.avatar, p.home_town, p.level, held.n,
         coalesce((select array_agg(k.town order by k.town) from public.town_kings() k where k.king_id = p_user), '{}'),
         xp.n,
         case
           when p.id = auth.uid() then 'self'
           when exists (select 1 from public.friendships f where f.status = 'accepted' and auth.uid() in (f.requester, f.addressee) and p.id in (f.requester, f.addressee)) then 'friends'
           when exists (select 1 from public.friendships f where f.status = 'pending' and f.requester = auth.uid() and f.addressee = p.id) then 'sent'
           when exists (select 1 from public.friendships f where f.status = 'pending' and f.requester = p.id and f.addressee = auth.uid()) then 'incoming'
           else 'none'
         end,
         p.is_bot
  from public.profiles p, held, xp
  where p.id = p_user and auth.uid() is not null;
$$;
revoke all on function public.runner_card(uuid) from public, anon;
grant execute on function public.runner_card(uuid) to authenticated;

notify pgrst, 'reload schema';
