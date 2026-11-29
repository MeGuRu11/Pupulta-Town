alter table public.team_tasks
  drop constraint team_tasks_size_check,
  add column parent_id uuid,
  add column subtask_position integer,
  add constraint team_tasks_parent_fk foreign key (city_id, parent_id)
    references public.team_tasks(city_id, id) on delete cascade,
  add constraint team_tasks_child_shape check (
    (parent_id is null and subtask_position is null)
    or (parent_id is not null and parent_id <> id and size = 'S'
        and subtask_position is not null and subtask_position >= 1)
  );

create unique index team_tasks_child_position_idx
  on public.team_tasks (parent_id, subtask_position) where parent_id is not null;

-- Both task creation RPCs use the same placement lock, validation and event trigger.
create function private.create_building_task(
  p_city_id uuid, p_title text, p_size public.task_size, p_due_on date,
  p_assignee_ids uuid[], p_description text
)
returns uuid language plpgsql set search_path = ''
as $$
declare
  v_task_id uuid;
begin
  if private.city_role_for(p_city_id) is distinct from 'leader' then
    raise exception 'Only the city leader can create a task' using errcode = '42501';
  end if;
  perform 1 from public.cities where id = p_city_id for update;
  if exists (
    select 1 from unnest(p_assignee_ids) as a(user_id)
    where not exists (
      select 1 from public.city_members as m
      where m.city_id = p_city_id and m.user_id = a.user_id and m.role in ('leader', 'member')
    )
  ) then
    raise exception 'Assignees must be working members of the city' using errcode = '23514';
  end if;

  insert into public.team_tasks (city_id, title, description, size, due_on)
  values (p_city_id, btrim(p_title), coalesce(p_description, ''), p_size, p_due_on)
  returning id into v_task_id;

  insert into public.task_assignees (task_id, city_id, user_id)
  select distinct v_task_id, p_city_id, a.user_id from unnest(p_assignee_ids) as a(user_id);

  insert into public.city_objects (task_id, city_id, size, cell_x, cell_z)
  select v_task_id, p_city_id, p_size, cell_x, cell_z from private.first_free_cell(p_city_id, p_size);
  return v_task_id;
end;
$$;
revoke execute on function private.create_building_task(uuid,text,public.task_size,date,uuid[],text)
  from public, anon, authenticated;

create or replace function public.create_team_task(
  p_city_id uuid, p_title text, p_size public.task_size, p_due_on date,
  p_assignee_ids uuid[] default '{}', p_description text default ''
)
returns uuid language plpgsql security definer set search_path = ''
as $$
begin
  if p_size is null or p_size not in ('S', 'M') then
    if private.city_role_for(p_city_id) is distinct from 'leader' then
      raise exception 'Only the city leader can create a task' using errcode = '42501';
    end if;
    raise exception 'Use create_large_task with subtasks for size L' using errcode = '23514';
  end if;
  return private.create_building_task(p_city_id, p_title, p_size, p_due_on, p_assignee_ids, p_description);
end;
$$;

create function public.create_large_task(
  p_city_id uuid, p_title text, p_due_on date, p_subtask_titles text[],
  p_assignee_ids uuid[] default '{}', p_description text default ''
)
returns uuid language plpgsql security definer set search_path = ''
as $$
declare
  v_parent_id uuid;
begin
  v_parent_id := private.create_building_task(p_city_id, p_title, 'L', p_due_on, p_assignee_ids, p_description);
  if coalesce(cardinality(p_subtask_titles), 0) = 0 or array_ndims(p_subtask_titles) <> 1 or exists (
    select 1 from unnest(p_subtask_titles) as s(title) where title is null or title !~ '[^[:space:]]'
  ) then
    raise exception 'Large tasks require named subtasks' using errcode = '23514';
  end if;

  with children as (
    insert into public.team_tasks (city_id, title, size, due_on, parent_id, subtask_position)
    select p_city_id, btrim(s.title), 'S', p_due_on, v_parent_id, s.ordinality
    from unnest(p_subtask_titles) with ordinality as s(title, ordinality)
    returning id
  )
  insert into public.task_assignees (task_id, city_id, user_id)
  select children.id, p_city_id, a.user_id from children
  cross join public.task_assignees as a where a.task_id = v_parent_id;
  return v_parent_id;
end;
$$;
revoke execute on function public.create_large_task(uuid,text,date,text[],uuid[],text) from public, anon, authenticated;
grant execute on function public.create_large_task(uuid,text,date,text[],uuid[],text) to authenticated;

create or replace function public.set_task_status(p_task_id uuid, p_status public.task_status)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_parent_id uuid;
  v_size public.task_size;
  v_building_status public.task_status := p_status;
  v_last_closed_at timestamptz;
begin
  select t.parent_id, t.size into v_parent_id, v_size from public.team_tasks as t
  where t.id = p_task_id and (
    private.city_role_for(t.city_id) = 'leader'
    or (private.city_role_for(t.city_id) = 'member' and exists (
      select 1 from public.task_assignees as a where a.task_id = t.id and a.user_id = (select auth.uid())
    ))
  );
  if not found then
    raise exception 'Only the city leader or an assigned member can change status' using errcode = '42501';
  end if;
  if v_size = 'L' then
    raise exception 'Large task status is determined by its subtasks' using errcode = '23514';
  end if;
  if v_parent_id is not null then
    -- Serialise sibling updates before writing the child or reading the group.
    perform 1 from public.team_tasks where id = v_parent_id for update;
  end if;
  update public.team_tasks
  set status = p_status, closed_at = case when p_status = 'done' then statement_timestamp() end
  where id = p_task_id and status is distinct from p_status;
  if not found then return; end if;

  if v_parent_id is not null then
    select case
      when bool_and(status = 'done') then 'done'::public.task_status
      when bool_and(status = 'todo') then 'todo'::public.task_status
      else 'in_progress'::public.task_status end,
      max(closed_at)
    into v_building_status, v_last_closed_at
    from public.team_tasks where parent_id = v_parent_id;

    update public.team_tasks set status = v_building_status,
      closed_at = case when v_building_status = 'done' then v_last_closed_at end
    where id = v_parent_id and status is distinct from v_building_status;
    if not found then return; end if;
  end if;
  update public.city_objects set stage = case v_building_status
    when 'todo' then 'foundation'::public.object_stage
    when 'in_progress' then 'construction'::public.object_stage
    when 'done' then 'complete'::public.object_stage
  end where task_id = coalesce(v_parent_id, p_task_id);
end;
$$;
