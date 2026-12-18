-- =============================================================================
-- 0011 — Phase 2 : un classement validé peut être repris tant que la phase est
-- ouverte et qu'aucun des derniers élèves n'est encore sorti. Il repasse en
-- brouillon et doit être revalidé pour compter. La phase 1 reste scellée.
-- =============================================================================

-- La phase 2 a-t-elle déjà commencé à marquer ? (une sortie dans le dernier carré)
create or replace function public.phase2_scoring_started(p_season_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.eliminations e
    join public.seasons s on s.id = e.season_id
    where e.season_id = p_season_id and e.exit_place <= s.phase2_threshold
  );
$$;
revoke execute on function public.phase2_scoring_started(uuid) from public, anon;
grant execute on function public.phase2_scoring_started(uuid) to authenticated;

create or replace function public.rankings_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_expected integer;
  v_count integer;
  v_positioned integer;
  v_min integer;
  v_max integer;
begin
  if tg_op = 'UPDATE' then
    if new.season_id <> old.season_id or new.user_id <> old.user_id or new.phase <> old.phase then
      raise exception 'Un classement ne change ni de saison, ni de joueur, ni de phase.';
    end if;
    if old.submitted_at is not null then
      -- Seule exception au scellé : reprendre un classement de phase 2,
      -- phase ouverte et aucune sortie dans le dernier carré.
      if new.submitted_at is null
         and old.phase = 2
         and public.phase_is_open(old.season_id, 2)
         and not public.phase2_scoring_started(old.season_id) then
        new.updated_at := now();
        return new;
      end if;
      raise exception 'Ce classement est scellé.' using errcode = '42501';
    end if;
  end if;

  new.updated_at := now();

  if new.submitted_at is not null then
    if not public.phase_is_open(new.season_id, new.phase) then
      raise exception 'La phase % n''est pas ouverte au vote.', new.phase using errcode = '42501';
    end if;
    if new.phase = 1 and (select roster_complete_at from public.seasons where id = new.season_id) is null then
      raise exception 'La liste des élèves n''est pas encore complète : la validation ouvrira à ce moment-là.' using errcode = '42501';
    end if;
    v_expected := public.expected_ranking_size(new.season_id, new.phase);
    select count(*), count(position), min(position), max(position)
      into v_count, v_positioned, v_min, v_max
      from public.ranking_items where ranking_id = new.id;
    if v_count <> v_expected or v_positioned <> v_expected or v_min <> 1 or v_max <> v_expected then
      raise exception 'Classement incomplet : % place(s) sur % remplie(s).', coalesce(v_positioned, 0), v_expected;
    end if;
    if new.phase = 2 and exists (
      select 1 from public.ranking_items ri
      join public.eliminations e on e.contestant_id = ri.contestant_id
      where ri.ranking_id = new.id
    ) then
      raise exception 'Le classement de phase 2 contient un élève déjà sorti.';
    end if;
  end if;
  return new;
end;
$$;

-- Reprendre son classement de phase 2 validé : il redevient un brouillon.
create or replace function public.reopen_ranking(p_season_id uuid, p_phase integer)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
  v_submitted timestamptz;
begin
  if auth.uid() is null or not public.is_member() then
    raise exception 'Réservé aux joueurs.' using errcode = '42501';
  end if;
  if p_phase <> 2 then
    raise exception 'Le classement de phase 1 reste scellé jusqu''à la fin de la saison.' using errcode = '42501';
  end if;
  if not public.phase_is_open(p_season_id, 2) then
    raise exception 'La phase 2 est fermée : ton classement ne peut plus changer.' using errcode = '42501';
  end if;
  if public.phase2_scoring_started(p_season_id) then
    raise exception 'Un des derniers élèves est déjà sorti : ton classement de phase 2 ne peut plus changer.' using errcode = '42501';
  end if;

  select id, submitted_at into v_id, v_submitted
    from public.rankings
    where season_id = p_season_id and user_id = auth.uid() and phase = 2;
  if v_id is null then
    raise exception 'Aucun classement de phase 2 à reprendre.';
  end if;
  if v_submitted is not null then
    update public.rankings set submitted_at = null where id = v_id;
  end if;
  return v_id;
end;
$$;
revoke execute on function public.reopen_ranking(uuid, integer) from public, anon;
grant execute on function public.reopen_ranking(uuid, integer) to authenticated;
