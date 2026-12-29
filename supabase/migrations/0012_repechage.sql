-- =============================================================================
-- 0012 — Semaine de repêchage : pas de nominés ni d'éliminé. Les candidats sont
-- des élèves déjà sortis ; chacun pronostique qui sera repêché (pour la
-- tournée : les sorties restent acquises). Bonne pioche = points du pronostic.
-- =============================================================================

alter table public.weeks
  add column if not exists kind text not null default 'normal' check (kind in ('normal', 'repechage')),
  add column if not exists rescued_contestant_id uuid references public.contestants (id) on delete set null,
  add column if not exists rescued_at timestamptz;

-- Cohérence d'une semaine de repêchage.
create or replace function public.weeks_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'UPDATE' and new.kind <> old.kind and (
       exists (select 1 from public.nominations n where n.week_id = new.id)
       or exists (select 1 from public.eliminations e where e.week_id = new.id)
     ) then
    raise exception 'Le type d''une semaine ne change plus une fois les candidats ou une sortie saisis.';
  end if;
  if new.kind = 'normal' then
    new.rescued_contestant_id := null;
    new.rescued_at := null;
    return new;
  end if;
  if new.rescued_contestant_id is null then
    new.rescued_at := null;
  else
    if not exists (select 1 from public.nominations n where n.week_id = new.id and n.contestant_id = new.rescued_contestant_id) then
      raise exception 'Le repêché doit faire partie des candidats de la semaine.';
    end if;
    if new.picks_closed_at is null then
      raise exception 'Ferme les pronostics avant d''annoncer le repêché.';
    end if;
    if tg_op = 'INSERT' or old.rescued_contestant_id is distinct from new.rescued_contestant_id then
      new.rescued_at := now();
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists weeks_guard on public.weeks;
create trigger weeks_guard before insert or update on public.weeks
  for each row execute function public.weeks_guard();

-- Candidats : en semaine de repêchage, uniquement des élèves déjà sortis.
create or replace function public.nominations_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_week_season uuid;
  v_kind text;
  v_cont_season uuid;
  v_out boolean;
begin
  select season_id, kind into v_week_season, v_kind from public.weeks where id = new.week_id;
  select season_id into v_cont_season from public.contestants where id = new.contestant_id;
  if v_week_season is null or v_week_season <> v_cont_season then
    raise exception 'L''élève et la semaine n''appartiennent pas à la même saison.';
  end if;
  v_out := exists (select 1 from public.eliminations e where e.contestant_id = new.contestant_id);
  if v_kind = 'repechage' and not v_out then
    raise exception 'Seul un élève déjà sorti peut être candidat au repêchage.';
  end if;
  if v_kind <> 'repechage' and v_out then
    raise exception 'Cet élève a déjà quitté l''aventure.';
  end if;
  return new;
end;
$$;

-- Pas de sortie pendant une semaine de repêchage (créer la semaine suivante).
create or replace function public.eliminations_week_kind_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if (select kind from public.weeks where id = new.week_id) = 'repechage' then
    raise exception 'Semaine de repêchage : aucune sortie ne s''y saisit. Ouvre la semaine suivante.';
  end if;
  return new;
end;
$$;
drop trigger if exists eliminations_week_kind_guard on public.eliminations;
create trigger eliminations_week_kind_guard before insert or update of week_id on public.eliminations
  for each row execute function public.eliminations_week_kind_guard();

-- --- Points : + les pronostics de repêchage --------------------------------
create or replace view public.score_events
with (security_invoker = false) as
with elim as (
  select
    e.id, e.season_id, e.week_id, e.contestant_id, e.exit_place, e.is_scored, e.announced_at, e.reason,
    w.number as week_number,
    (select count(*) from public.nominations n where n.week_id = e.week_id) as nominee_count,
    (select count(*) from public.contestants c where c.season_id = e.season_id)
      - (select count(*) from public.eliminations e2 where e2.season_id = e.season_id and e2.exit_place > e.exit_place)
      as remaining_before
  from public.eliminations e
  join public.weeks w on w.id = e.week_id
),
visible_rankings as (
  select r.*
  from public.rankings r
  where r.submitted_at is not null
    and public.is_member()
    and (r.user_id = auth.uid() or public.phase_is_revealed(r.season_id, r.phase))
),
ranking_events as (
  select
    e.season_id, e.week_id, e.week_number, e.id as elimination_id,
    r.user_id, r.phase, 'ranking'::text as source,
    e.exit_place, e.contestant_id as eliminated_contestant_id,
    ri.contestant_id as placed_contestant_id,
    e.is_scored, e.announced_at,
    case
      when ri.contestant_id = e.contestant_id then 'exact'
      when e.reason = 'elimination'
           and e.nominee_count < e.remaining_before
           and exists (select 1 from public.nominations n where n.week_id = e.week_id and n.contestant_id = ri.contestant_id)
        then 'nominated'
      else 'miss'
    end as outcome,
    coalesce(sr.points_exact, 0) as points_exact,
    coalesce(sr.points_nominated, 0) as points_nominated
  from elim e
  join public.seasons s on s.id = e.season_id
  join visible_rankings r on r.season_id = e.season_id and r.submitted_at <= e.announced_at
  join public.ranking_items ri on ri.ranking_id = r.id and ri.position = e.exit_place
  left join public.scoring_rules sr
    on sr.season_id = e.season_id and sr.phase = r.phase
   and e.exit_place between sr.exit_place_min and sr.exit_place_max
  where r.phase = 1
     or (r.phase = 2 and e.exit_place <= s.phase2_threshold)
),
pick_events as (
  select
    e.season_id, e.week_id, e.week_number, e.id as elimination_id,
    wp.user_id, 0::smallint as phase, 'pick'::text as source,
    e.exit_place, e.contestant_id as eliminated_contestant_id,
    wp.contestant_id as placed_contestant_id,
    e.is_scored, e.announced_at,
    case when wp.contestant_id = e.contestant_id then 'pick_hit' else 'pick_miss' end as outcome,
    coalesce(sr.points_exact, 0) as points_exact,
    0 as points_nominated
  from elim e
  join public.weekly_picks wp on wp.week_id = e.week_id
  join public.weeks w on w.id = e.week_id
  left join public.scoring_rules sr on sr.season_id = e.season_id and sr.phase = 0
  where exists (select 1 from visible_rankings r where r.season_id = e.season_id and r.user_id = wp.user_id and r.phase = 1)
    -- Abandon : seul compte le pronostic posé sur lui avant l'annonce ; les autres sont neutralisés.
    and (e.reason = 'elimination' or (wp.contestant_id = e.contestant_id and wp.created_at <= e.announced_at))
    and (w.picks_closed_at is not null or wp.user_id = auth.uid())
    and w.kind = 'normal'
),
-- Semaine de repêchage : bonne pioche si on a désigné l'élève repêché.
repechage_events as (
  select
    w.season_id, w.id as week_id, w.number as week_number, null::uuid as elimination_id,
    wp.user_id, 0::smallint as phase, 'repechage'::text as source,
    null::integer as exit_place, w.rescued_contestant_id as eliminated_contestant_id,
    wp.contestant_id as placed_contestant_id,
    true as is_scored, w.rescued_at as announced_at,
    case when wp.contestant_id = w.rescued_contestant_id then 'pick_hit' else 'pick_miss' end as outcome,
    coalesce(sr.points_exact, 0) as points_exact,
    0 as points_nominated
  from public.weeks w
  join public.weekly_picks wp on wp.week_id = w.id
  left join public.scoring_rules sr
    on sr.season_id = w.season_id and sr.phase = 0 and sr.exit_place_min = 1
  where w.kind = 'repechage'
    and w.rescued_contestant_id is not null
    and public.is_member()
    and exists (select 1 from visible_rankings r where r.season_id = w.season_id and r.user_id = wp.user_id and r.phase = 1)
    and wp.created_at <= w.rescued_at
),
all_events as (
  select * from ranking_events
  union all
  select * from pick_events
  union all
  select * from repechage_events
)
select
  season_id, week_id, week_number, elimination_id, user_id, phase, source,
  exit_place, eliminated_contestant_id, placed_contestant_id, is_scored, announced_at, outcome,
  case outcome
    when 'exact'     then points_exact
    when 'nominated' then points_nominated
    when 'pick_hit'  then points_exact
    else 0
  end as points
from all_events;
