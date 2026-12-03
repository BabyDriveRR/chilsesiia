-- ===== Виконавець бачить нотатки менеджера в роботі (бот і адмінка) =====
drop function if exists public.exec_orders();
create or replace function public.exec_orders()
returns table (id uuid, no text, status smallint, level text, subject text, topic text, pages int, services text,
               ready text, program text, uniq text, research text, research_base text, research_from date, research_to date,
               research_help text, message text, deadline date, defense date, mine boolean, executor_pay integer, taken_at timestamptz, notes text)
language sql stable security definer set search_path = public as $$
  with me as (select s.id from public.staff s where s.active and s.role in ('executor','owner','manager')
              and s.email = lower(coalesce(auth.jwt() ->> 'email', '')) limit 1)
  select o.id, o.no, o.status, o.level, o.subject, o.topic, o.pages,
         (select string_agg(i ->> 't', ', ') from jsonb_array_elements(o.items) i),
         o.ready, o.program, o.uniq, o.research, o.research_base, o.research_from, o.research_to,
         o.research_help, o.message, o.deadline, o.defense, o.executor_id = me.id,
         case when o.executor_id = me.id or o.executor_id is null then o.executor_pay else 0 end, o.taken_at, o.notes
  from public.orders o, me
  where o.approved and not o.archived and (o.executor_id = me.id or (o.executor_id is null and o.status < 7))
  order by o.deadline nulls last;
$$;
revoke all on function public.exec_orders() from public;
grant execute on function public.exec_orders() to authenticated;
