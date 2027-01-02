alter table public.cup_competitions
  add column if not exists scorer_market_value_percent numeric(5,2) not null default 10,
  add column if not exists assist_market_value_percent numeric(5,2) not null default 5,
  add column if not exists awards_processed_at timestamptz;

alter table public.cup_competitions
  drop constraint if exists cup_competitions_scorer_market_value_percent_check,
  add constraint cup_competitions_scorer_market_value_percent_check
    check (scorer_market_value_percent between 0 and 100),
  drop constraint if exists cup_competitions_assist_market_value_percent_check,
  add constraint cup_competitions_assist_market_value_percent_check
    check (assist_market_value_percent between 0 and 100);

update public.cup_competitions
set scorer_market_value_percent = 10,
    assist_market_value_percent = 5
where scorer_market_value_percent is null
   or assist_market_value_percent is null;

create or replace function public.apply_cup_market_value_awards(p_competition_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = public, pg_temp
as $function$
declare
  v_cup public.cup_competitions%rowtype;
  v_updated integer := 0;
begin
  if auth.uid() is null then
    raise exception 'Utilizador não autenticado.';
  end if;

  select *
    into v_cup
  from public.cup_competitions
  where id = p_competition_id
  for update;

  if not found then
    raise exception 'Copa não encontrada.';
  end if;

  if not public.is_league_admin(v_cup.league_id)
     and not exists (
       select 1 from public.leagues l
       where l.id = v_cup.league_id and l.created_by = auth.uid()
     ) then
    raise exception 'Apenas o administrador da liga pode aplicar as valorizações da Copa.';
  end if;

  if v_cup.awards_processed_at is not null then
    return jsonb_build_object('processed', true, 'updated_players', 0);
  end if;

  with event_counts as (
    select e.player_id, count(*)::numeric as goals, 0::numeric as assists
    from public.cup_match_events e
    where e.competition_id = p_competition_id
      and e.event_type = 'goal'
      and e.player_id is not null
    group by e.player_id

    union all

    select e.assist_player_id as player_id, 0::numeric as goals, count(*)::numeric as assists
    from public.cup_match_events e
    where e.competition_id = p_competition_id
      and e.event_type = 'goal'
      and e.assist_player_id is not null
    group by e.assist_player_id
  ),
  totals as (
    select player_id, sum(goals) as goals, sum(assists) as assists
    from event_counts
    group by player_id
  ),
  maxima as (
    select max(goals) as max_goals, max(assists) as max_assists
    from totals
  ),
  award_rates as (
    select
      t.player_id,
      (case when t.goals > 0 and t.goals = m.max_goals
        then v_cup.scorer_market_value_percent else 0 end)
      +
      (case when t.assists > 0 and t.assists = m.max_assists
        then v_cup.assist_market_value_percent else 0 end) as percent
    from totals t
    cross join maxima m
  ),
  new_values as (
    select
      p.id,
      p.league_id,
      coalesce(p.market_value, 0)::numeric as old_value,
      round(coalesce(p.market_value, 0)::numeric * (1 + ar.percent / 100)) as new_value
    from public.players p
    join award_rates ar on ar.player_id = p.id
    where p.league_id = v_cup.league_id
      and ar.percent > 0
  )
  update public.players p
  set market_value = nv.new_value,
      salary = round(nv.new_value * 0.0005)::bigint,
      release_clause = coalesce(p.release_clause, 0) + ((nv.new_value - nv.old_value) * 4)
  from new_values nv
  where p.id = nv.id
    and p.league_id = nv.league_id;

  get diagnostics v_updated = row_count;

  update public.cup_competitions
  set awards_processed_at = now()
  where id = p_competition_id;

  return jsonb_build_object('processed', true, 'updated_players', v_updated);
end;
$function$;

revoke all on function public.apply_cup_market_value_awards(uuid) from public;
grant execute on function public.apply_cup_market_value_awards(uuid) to authenticated;
