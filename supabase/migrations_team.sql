-- =====================================================================
-- 7. Команда: власник, менеджери, виконавці
-- =====================================================================
create table if not exists public.staff (
  id          uuid primary key default gen_random_uuid(),
  email       text unique check (email is null or email = lower(email)),
  name        text not null check (char_length(name) between 1 and 60),
  role        text not null check (role in ('owner','manager','executor')),
  active      boolean not null default true,
  user_id     uuid,
  tg_chat_id  bigint unique,
  tg_code     text unique check (tg_code is null or tg_code ~ '^[A-Za-z0-9]{8,20}$'),
  created_at  timestamptz not null default now()
);
alter table public.staff enable row level security;

-- перенести власника з таблиці admins
insert into public.staff (email, name, role)
select email, 'Власник', 'owner' from public.admins
on conflict (email) do update set role = 'owner';

create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.staff
  where active and email = lower(coalesce(auth.jwt() ->> 'email', '')) limit 1;
$$;
create or replace function public.is_owner() returns boolean
language sql stable security definer set search_path = public as $$ select coalesce(public.my_role() = 'owner', false) $$;
-- адмінка із заявками: власник і менеджери
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$ select coalesce(public.my_role() in ('owner','manager'), false) $$;

drop policy if exists "staff: owner manages" on public.staff;
create policy "staff: owner manages" on public.staff for all to authenticated
  using (public.is_owner()) with check (public.is_owner());
drop policy if exists "staff: managers read" on public.staff;
create policy "staff: managers read" on public.staff for select to authenticated
  using (public.is_admin() or email = lower(coalesce(auth.jwt() ->> 'email', '')));
grant select, insert, update, delete on public.staff to authenticated;
grant all on public.staff to service_role;

-- нові поля заявки
alter table public.orders add column if not exists approved     boolean not null default false;
alter table public.orders add column if not exists approved_at  timestamptz;
alter table public.orders add column if not exists deadline     date;
alter table public.orders add column if not exists executor_id  uuid references public.staff(id) on delete set null;
alter table public.orders add column if not exists taken_at     timestamptz;
alter table public.orders add column if not exists taken_via    text check (taken_via in ('bot','self','admin'));
alter table public.orders add column if not exists executor_pay integer not null default 0 check (executor_pay between 0 and 1000000);
alter table public.orders add column if not exists exec_msgs    jsonb;

-- внутрішній дедлайн: за тиждень до захисту (але не раніше завтра)
create or replace function public.set_deadline() returns trigger
language plpgsql as $$
begin
  if new.defense is not null and (new.deadline is null
     or (tg_op = 'UPDATE' and new.defense is distinct from old.defense and new.deadline is not distinct from old.deadline)) then
    new.deadline := least(new.defense, greatest(new.defense - 7, current_date + 1));
  end if;
  return new;
end $$;
drop trigger if exists orders_deadline on public.orders;
create trigger orders_deadline before insert or update on public.orders
for each row execute function public.set_deadline();
update public.orders set deadline = least(defense, greatest(defense - 7, current_date + 1)) where deadline is null and defense is not null;

-- сайт не може сам затвердити заявку чи призначити виконавця
drop policy if exists "site can create orders" on public.orders;
create policy "site can create orders" on public.orders
  for insert to anon, authenticated
  with check (status = 0 and paid1 = 0 and paid2 = 0 and notes is null and archived = false
              and source = 'site' and tg_chat_id is null
              and approved = false and executor_id is null and executor_pay = 0 and exec_msgs is null);

-- Виконавець бачить лише затверджені роботи: вільні і свої. Без контактів клієнта й цін.
create or replace function public.exec_orders()
returns table (id uuid, no text, status smallint, level text, subject text, topic text, pages int, services text,
               ready text, program text, uniq text, research text, research_base text, research_from date, research_to date,
               research_help text, message text, deadline date, defense date, mine boolean, executor_pay integer, taken_at timestamptz)
language sql stable security definer set search_path = public as $$
  with me as (select s.id from public.staff s where s.active and s.role in ('executor','owner','manager')
              and s.email = lower(coalesce(auth.jwt() ->> 'email', '')) limit 1)
  select o.id, o.no, o.status, o.level, o.subject, o.topic, o.pages,
         (select string_agg(i ->> 't', ', ') from jsonb_array_elements(o.items) i),
         o.ready, o.program, o.uniq, o.research, o.research_base, o.research_from, o.research_to,
         o.research_help, o.message, o.deadline, o.defense, o.executor_id = me.id,
         case when o.executor_id = me.id or o.executor_id is null then o.executor_pay else 0 end, o.taken_at
  from public.orders o, me
  where o.approved and not o.archived and (o.executor_id = me.id or (o.executor_id is null and o.status < 7))
  order by o.deadline nulls last;
$$;
create or replace function public.exec_take(p_id uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare me uuid;
begin
  select s.id into me from public.staff s where s.active and s.role = 'executor'
    and s.email = lower(coalesce(auth.jwt() ->> 'email', '')) limit 1;
  if me is null then return false; end if;
  update public.orders set executor_id = me, taken_at = now(), taken_via = 'self'
   where id = p_id and approved and executor_id is null and not archived;
  return found;
end $$;
revoke all on function public.exec_orders() from public;
revoke all on function public.exec_take(uuid) from public;
grant execute on function public.exec_orders() to authenticated;
grant execute on function public.exec_take(uuid) to authenticated;
grant execute on function public.my_role() to authenticated;

-- бот отримує події також про затвердження, призначення й дедлайн
create or replace function private.notify_bot() returns trigger
language plpgsql security definer set search_path = public, private as $$
declare u text; s text;
begin
  select value into u from private.bot_config where key = 'url';
  select value into s from private.bot_config where key = 'secret';
  if u is null or s is null then return new; end if;
  if tg_op = 'UPDATE'
     and new.status      is not distinct from old.status
     and new.paid1       is not distinct from old.paid1
     and new.paid2       is not distinct from old.paid2
     and new.approved    is not distinct from old.approved
     and new.executor_id is not distinct from old.executor_id then
    return new;
  end if;
  perform net.http_post(
    url     := u,
    body    := jsonb_build_object('type', tg_op, 'record', to_jsonb(new) - 'link_code',
                                  'old_record', case when tg_op = 'UPDATE' then to_jsonb(old) - 'link_code' end),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-zalik-secret', s)
  );
  return new;
exception when others then
  raise warning 'notify_bot: %', sqlerrm;
  return new;
end $$;

-- розподіл доходу (змінює лише власник): % маркетингу і % виконавцю за замовчуванням
create table if not exists public.settings (key text primary key, value jsonb not null);
alter table public.settings enable row level security;
drop policy if exists "settings: staff read" on public.settings;
create policy "settings: staff read" on public.settings for select to authenticated using (public.is_admin());
drop policy if exists "settings: owner writes" on public.settings;
create policy "settings: owner writes" on public.settings for all to authenticated using (public.is_owner()) with check (public.is_owner());
grant select, insert, update, delete on public.settings to authenticated;
grant all on public.settings to service_role;
insert into public.settings (key, value) values ('split', '{"marketing": 15, "executor": 50}') on conflict (key) do nothing;
