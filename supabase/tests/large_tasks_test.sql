begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(30);

select has_column('public', 'team_tasks', 'parent_id', 'subtasks reference a parent task');

insert into auth.users (id)
select ('d4000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid
from generate_series(1, 5) as n;

set local role authenticated;
set local request.jwt.claim.sub = 'd4000000-0000-0000-0000-000000000001';
do $$begin
  perform set_config('tower.city', create_city('Tower city')::text, true);
  perform set_config('tower.invite', get_city_invite(current_setting('tower.city')::uuid)::text, true);
end$$;
set local request.jwt.claim.sub = 'd4000000-0000-0000-0000-000000000002';
do $$begin perform join_city(current_setting('tower.invite')::uuid); end$$;
set local request.jwt.claim.sub = 'd4000000-0000-0000-0000-000000000003';
do $$begin perform join_city(current_setting('tower.invite')::uuid); end$$;
reset role;
insert into city_members (city_id, user_id, role, seat) values
  (current_setting('tower.city')::uuid, 'd4000000-0000-0000-0000-000000000004', 'guest', 4);

-- Shorten fixture calls without bypassing grants, RLS or RPC permission checks.
create function pg_temp.make_tower(titles text[], assignees uuid[] default '{}') returns uuid
language sql security invoker as $$
  select public.create_large_task(current_setting('tower.city')::uuid, 'Library', date '2099-04-01',
    titles, assignees, 'Reading rooms')
$$;
create function pg_temp.tower_state() returns text[]
language sql security invoker as $$
  select array[t.status::text, o.stage::text] from public.team_tasks t
  join public.city_objects o on o.task_id = t.id where t.id = current_setting('tower.task')::uuid
$$;

set local role anon;
select throws_ok($$select pg_temp.make_tower(array['One'])$$,
  '42501', null, 'an anonymous caller cannot create a tower');
set local role authenticated;
set local request.jwt.claim.sub = 'd4000000-0000-0000-0000-000000000002';
select throws_ok($$select pg_temp.make_tower(array['One'])$$,
  '42501', null, 'a working member cannot create a large task');
set local request.jwt.claim.sub = 'd4000000-0000-0000-0000-000000000001';
select throws_ok($$select pg_temp.make_tower('{}')$$,
  '23514', null, 'the leader cannot create a tower without subtasks');
select throws_ok($$select pg_temp.make_tower(array['Foundations','   '])$$,
  '23514', null, 'a blank subtask invalidates the whole list');
select throws_ok($$select pg_temp.make_tower(array['Foundations',null])$$,
  '23514', null, 'a null entry invalidates the whole list');
select throws_ok($$select pg_temp.make_tower(array['Foundations'],
  array['d4000000-0000-0000-0000-000000000002','d4000000-0000-0000-0000-000000000005']::uuid[])$$,
  '23514', null, 'a mixed assignment cannot include an outsider');
select throws_ok($$select pg_temp.make_tower(array['Foundations'],
  array['d4000000-0000-0000-0000-000000000004']::uuid[])$$,
  '23514', null, 'guests cannot be assigned to tower construction');
select ok(not exists (select from team_tasks) and not exists (select from task_assignees)
  and not exists (select from city_objects) and not exists (select from city_events where task_title is not null),
  'failed creations leave no task, assignment, foundation or building event');

select lives_ok($$select set_config('tower.task', pg_temp.make_tower(
  array(select 'Section ' || n from generate_series(1, 16) n order by n),
  array['d4000000-0000-0000-0000-000000000002']::uuid[])::text, true)$$,
  'a leader can create and assign sixteen subtasks in one operation');
select results_eq($$select size::text, title, description, due_on from team_tasks where parent_id is null$$,
  $$values ('L','Library','Reading rooms', date '2099-04-01')$$,
  'one root task preserves the requested tower metadata');
select results_eq($$select title, subtask_position::int from team_tasks
    where parent_id = current_setting('tower.task')::uuid and size = 'S'
    and city_id = current_setting('tower.city')::uuid and due_on = date '2099-04-01'
    order by subtask_position$$,
  $$select 'Section ' || n, n from generate_series(1,16) as n$$,
  'all children keep the parent city, deadline and original list order');
select is((select count(*) from task_assignees where user_id = 'd4000000-0000-0000-0000-000000000002'),
  17::bigint, 'the parent and all sixteen children have the working member assigned');
select results_eq($$select size::text, task_id, stage::text from city_objects$$,
  $$values ('L', current_setting('tower.task')::uuid, 'foundation')$$,
  'one L-sized foundation serves every subtask');

do $$begin
  perform set_config('tower.first', (select id::text from team_tasks
    where parent_id = current_setting('tower.task')::uuid and subtask_position = 1), true);
end$$;
select throws_ok($$select set_task_status(current_setting('tower.task')::uuid, 'done')$$,
  '23514', null, 'even a leader cannot finish the parent independently');
select throws_ok($$update team_tasks set status = 'done' where id = current_setting('tower.first')::uuid$$,
  '42501', null, 'even a leader cannot update a child directly');
select throws_ok($$update city_objects set stage = 'complete' where task_id = current_setting('tower.task')::uuid$$,
  '42501', null, 'a leader cannot update the tower directly');

set local request.jwt.claim.sub = 'd4000000-0000-0000-0000-000000000005';
do $$begin perform create_city('Independent city'); end$$;
select is_empty($$select id from team_tasks where city_id = current_setting('tower.city')::uuid$$,
  'another city leader cannot read the parent or children');
select throws_ok($$select set_task_status(current_setting('tower.first')::uuid, 'done')$$,
  '42501', null, 'knowing a foreign child ID does not grant write access');
set local request.jwt.claim.sub = 'd4000000-0000-0000-0000-000000000004';
select is((select count(*) from team_tasks where parent_id = current_setting('tower.task')::uuid),
  16::bigint, 'a city guest can see all sixteen subtasks');
select throws_ok($$select set_task_status(current_setting('tower.first')::uuid, 'done')$$,
  '42501', null, 'a guest cannot change a subtask status');
set local request.jwt.claim.sub = 'd4000000-0000-0000-0000-000000000003';
select throws_ok($$select set_task_status(current_setting('tower.first')::uuid, 'done')$$,
  '42501', null, 'an unassigned member cannot change a subtask status');

set local request.jwt.claim.sub = 'd4000000-0000-0000-0000-000000000002';
do $$begin perform set_task_status(current_setting('tower.first')::uuid, 'in_progress'); end$$;
select is(pg_temp.tower_state(), array['in_progress','construction'],
  'a working subtask moves both parent and building into construction');
do $$begin perform set_task_status(current_setting('tower.first')::uuid, 'todo'); end$$;
select is(pg_temp.tower_state(), array['todo','foundation'], 'returning all children to todo restores the foundation');
do $$declare child uuid; begin
  for child in select id from team_tasks where parent_id = current_setting('tower.task')::uuid
    and subtask_position <= 15 order by subtask_position loop
    perform set_task_status(child, 'done');
  end loop;
end$$;
select is(pg_temp.tower_state(), array['in_progress','construction'],
  'fifteen closed subtasks leave construction open while a sixteenth is outstanding');
set local request.jwt.claim.sub = 'd4000000-0000-0000-0000-000000000001';
do $$begin perform set_task_status((select id from team_tasks where parent_id = current_setting('tower.task')::uuid
  and subtask_position = 16), 'done'); end$$;
select is(pg_temp.tower_state(), array['done','complete'], 'the leader can complete the final subtask for the team');
select is((select count(*) from team_tasks where parent_id = current_setting('tower.task')::uuid and status = 'done'),
  16::bigint, 'the actual completion count continues beyond the fifteenth floor');
do $$begin
  perform set_config('tower.closed', (select closed_at::text from team_tasks where id = current_setting('tower.task')::uuid), true);
  perform set_task_status(current_setting('tower.first')::uuid, 'done');
end$$;
select ok((select closed_at = current_setting('tower.closed')::timestamptz from team_tasks where id = current_setting('tower.task')::uuid)
  and (select count(*) = 1 from city_events where task_title = 'Library' and kind = 'completed'),
  'retrying closure preserves its timestamp and single completion event');
do $$begin perform set_task_status(current_setting('tower.first')::uuid, 'todo'); end$$;
select is(pg_temp.tower_state(), array['in_progress','construction'], 'reopening a child reopens the completed tower');
select ok((select closed_at is null from team_tasks where id = current_setting('tower.task')::uuid),
  'the reopened tower no longer has a completion timestamp');

select * from finish();
rollback;
