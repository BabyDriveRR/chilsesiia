-- =====================================================================
-- Чілсесія — база заявок для Supabase
-- Як застосувати: Supabase → SQL Editor → New query → вставити весь файл → Run.
-- Після цього додайте свою пошту в таблицю admins (останній рядок файлу).
-- =====================================================================

-- 1. Заявки
create table if not exists public.orders (
  id             uuid primary key default gen_random_uuid(),
  no             text unique not null check (no ~ '^[0-9]{5,8}$'),
  created_at     timestamptz not null default now(),
  type           text not null default 'order' check (type in ('order')),
  status         smallint not null default 0 check (status between 0 and 7),
  level          text check (char_length(level) <= 40),
  subject        text check (char_length(subject) <= 200),
  topic          text check (char_length(topic) <= 400),
  defense        date,
  name           text not null check (char_length(name) between 1 and 100),
  contact        text not null check (char_length(contact) between 2 and 100),
  message        text check (char_length(message) <= 4000),
  promo          text check (char_length(promo) <= 20),
  items          jsonb not null default '[]'::jsonb,
  total          integer not null default 0 check (total between 0 and 1000000),
  research       text check (char_length(research) <= 120),
  research_base  text check (char_length(research_base) <= 400),
  research_from  date,
  research_to    date,
  research_help  text check (char_length(research_help) <= 400),
  uniq           text check (char_length(uniq) <= 20),
  uniq_system    text check (char_length(uniq_system) <= 60),
  -- поля, які змінює лише адміністратор
  paid1          integer not null default 0,
  paid1_at       date,
  paid2          integer not null default 0,
  paid2_at       date,
  notes          text,
  archived       boolean not null default false,
  updated_at     timestamptz not null default now()
);

-- якщо таблицю вже створено раніше — додати нові поля й оновити межі статусу (8 етапів: 0–7)
alter table public.orders drop constraint if exists orders_status_check;
alter table public.orders add constraint orders_status_check check (status between 0 and 7);
alter table public.orders add column if not exists uniq text check (char_length(uniq) <= 20);
alter table public.orders add column if not exists uniq_system text check (char_length(uniq_system) <= 60);
alter table public.orders add column if not exists ready text check (char_length(ready) <= 60);
alter table public.orders add column if not exists program text check (char_length(program) <= 60);
alter table public.orders add column if not exists pages int check (pages between 1 and 500);
-- поля для Telegram-бота
alter table public.orders add column if not exists source text not null default 'site';
alter table public.orders add column if not exists tg_chat_id bigint;
alter table public.orders add column if not exists link_code text;
alter table public.orders drop constraint if exists orders_source_check;
alter table public.orders add constraint orders_source_check check (source in ('site','telegram'));
alter table public.orders drop constraint if exists orders_link_code_check;
alter table public.orders add constraint orders_link_code_check check (link_code is null or link_code ~ '^[A-Za-z0-9]{6,20}$');

create index if not exists orders_created_idx on public.orders (created_at desc);
create index if not exists orders_defense_idx on public.orders (defense);

-- автоматично оновлювати updated_at
create or replace function public.touch_updated_at() returns trigger
language plpgsql as $$ begin new.updated_at = now(); return new; end $$;
drop trigger if exists orders_touch on public.orders;
create trigger orders_touch before update on public.orders
for each row execute function public.touch_updated_at();

-- 2. Адміністратори (хто може бачити й змінювати заявки)
create table if not exists public.admins (
  email text primary key
);
alter table public.admins enable row level security;
-- таблицю admins ніхто не читає через API; перевірка йде у функції нижче
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins where email = lower(coalesce(auth.jwt() ->> 'email', '')));
$$;

-- 3. Правила доступу (Row Level Security)
alter table public.orders enable row level security;

drop policy if exists "site can create orders" on public.orders;
create policy "site can create orders" on public.orders
  for insert to anon, authenticated
  with check (status = 0 and paid1 = 0 and paid2 = 0 and notes is null and archived = false
              and source = 'site' and tg_chat_id is null);

drop policy if exists "admin reads orders" on public.orders;
create policy "admin reads orders" on public.orders
  for select to authenticated using (public.is_admin());

drop policy if exists "admin updates orders" on public.orders;
create policy "admin updates orders" on public.orders
  for update to authenticated using (public.is_admin()) with check (public.is_admin());

drop policy if exists "admin deletes orders" on public.orders;
create policy "admin deletes orders" on public.orders
  for delete to authenticated using (public.is_admin());

-- явні дозволи для API (RLS вище все одно обмежує, що саме видно)
grant usage on schema public to anon, authenticated;
grant insert on public.orders to anon;
grant select, insert, update, delete on public.orders to authenticated;
-- бот (Edge Function) працює з роллю service_role
grant usage on schema public to service_role;
grant all on public.orders to service_role;

-- 4. Статус для клієнта за номером заявки (без імені й контактів)
create or replace function public.order_status(p_no text)
returns table (no text, status smallint, items jsonb, total integer, created_at timestamptz, defense date, paid1 integer, paid2 integer)
language sql stable security definer set search_path = public as $$
  select o.no, o.status, o.items, o.total, o.created_at, o.defense, o.paid1, o.paid2
  from public.orders o
  where o.no = p_no and o.archived = false
  limit 1;
$$;
revoke all on function public.order_status(text) from public;
grant execute on function public.order_status(text) to anon, authenticated;

-- 5. ВАЖЛИВО: впишіть свою пошту (ту, з якою створите користувача в Authentication → Users)
-- insert into public.admins (email) values ('your@email.com');

-- =====================================================================
-- 6. Telegram-бот
-- =====================================================================

-- стан розмов бота (доступ лише в бота через service_role)
create table if not exists public.bot_sessions (
  chat_id    bigint primary key,
  state      jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.bot_sessions enable row level security;
revoke all on public.bot_sessions from anon, authenticated;
grant all on public.bot_sessions to service_role;

-- адресу бота і секрет зберігаємо в закритій схемі
create schema if not exists private;
revoke all on schema private from anon, authenticated;
create table if not exists private.bot_config (key text primary key, value text not null);

-- розширення для HTTP-запитів з бази (у Supabase воно є)
do $$ begin
  create extension if not exists pg_net with schema extensions;
exception when others then raise notice 'pg_net недоступне: %', sqlerrm;
end $$;

-- повідомляє бота про нову заявку, зміну етапу або оплати
create or replace function private.notify_bot() returns trigger
language plpgsql security definer set search_path = public, private as $$
declare u text; s text;
begin
  select value into u from private.bot_config where key = 'url';
  select value into s from private.bot_config where key = 'secret';
  if u is null or s is null then return new; end if;
  if tg_op = 'UPDATE'
     and new.status is not distinct from old.status
     and new.paid1  is not distinct from old.paid1
     and new.paid2  is not distinct from old.paid2 then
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
  raise warning 'notify_bot: %', sqlerrm;  -- збій сповіщення не повинен ламати заявку
  return new;
end $$;

drop trigger if exists orders_notify_bot on public.orders;
create trigger orders_notify_bot after insert or update on public.orders
for each row execute function private.notify_bot();

-- ПІСЛЯ розгортання бота виконайте (підставте свою адресу й секрет DB_HOOK_SECRET):
-- insert into private.bot_config (key, value) values
--   ('url',    'https://ВАШ-ПРОЄКТ.supabase.co/functions/v1/zalik-bot'),
--   ('secret', 'ВАШ_DB_HOOK_SECRET')
-- on conflict (key) do update set value = excluded.value;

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

-- 8. Коли роботу завершено (для рейтингу команди)
alter table public.orders add column if not exists done_at timestamptz;
create or replace function public.set_done_at() returns trigger
language plpgsql as $$
begin
  if new.status = 7 and (tg_op = 'INSERT' or old.status is distinct from 7) then new.done_at := now();
  elsif new.status <> 7 then new.done_at := null; end if;
  return new;
end $$;
drop trigger if exists orders_done_at on public.orders;
create trigger orders_done_at before insert or update of status on public.orders
for each row execute function public.set_done_at();
update public.orders set done_at = updated_at where status = 7 and done_at is null;

-- 9. Заявки, додані вручну в адмінці (особисті, знайомі тощо)
alter table public.orders drop constraint if exists orders_source_check;
alter table public.orders add constraint orders_source_check check (source in ('site','telegram','manual'));
alter table public.orders add column if not exists channel text check (channel is null or char_length(channel) <= 40);
drop policy if exists "admin creates orders" on public.orders;
create policy "admin creates orders" on public.orders for insert to authenticated with check (public.is_admin());

-- 10. Чат із клієнтом: кабінет на сайті (вхід за поштою), повідомлення з файлами, Telegram
-- Спосіб зв'язку і власник заявки (акаунт клієнта на сайті)
alter table public.orders add column if not exists contact_pref text check (contact_pref is null or contact_pref in ('site','telegram'));
alter table public.orders add column if not exists client_user_id uuid references auth.users(id) on delete set null;
alter table public.orders add column if not exists client_email text check (client_email is null or char_length(client_email) <= 200);
alter table public.orders add column if not exists last_client_msg_at timestamptz;
alter table public.orders add column if not exists last_staff_msg_at timestamptz;
alter table public.orders add column if not exists unread_staff integer not null default 0;
alter table public.orders add column if not exists unread_client integer not null default 0;
create index if not exists orders_client_idx on public.orders(client_user_id);

-- сайт створює заявку без прив'язки до акаунта і без лічильників чату
drop policy if exists "site can create orders" on public.orders;
create policy "site can create orders" on public.orders
  for insert to anon, authenticated
  with check (status = 0 and paid1 = 0 and paid2 = 0 and notes is null and archived = false
              and source = 'site' and tg_chat_id is null
              and approved = false and executor_id is null and executor_pay = 0 and exec_msgs is null
              and client_user_id is null and unread_staff = 0 and unread_client = 0
              and last_client_msg_at is null and last_staff_msg_at is null);

-- Повідомлення
create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  sender text not null check (sender in ('client','staff')),
  staff_id uuid references public.staff(id) on delete set null,
  via text not null default 'site' check (via in ('site','telegram','admin')),
  body text check (body is null or char_length(body) <= 4000),
  files jsonb not null default '[]'::jsonb check (jsonb_typeof(files) = 'array' and jsonb_array_length(files) <= 10),
  created_at timestamptz not null default now(),
  read_at timestamptz,
  check (coalesce(char_length(body), 0) > 0 or jsonb_array_length(files) > 0)
);
create index if not exists messages_order_idx on public.messages(order_id, created_at);
alter table public.messages enable row level security;

-- чи це заявка поточного клієнта (security definer, щоб не відкривати клієнту таблицю orders)
create or replace function public.is_my_order(p uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and exists (select 1 from public.orders where id = p and client_user_id = auth.uid());
$$;
create or replace function public.is_my_order_path(p text) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and exists (select 1 from public.orders where id::text = split_part(p, '/', 1) and client_user_id = auth.uid());
$$;

drop policy if exists "messages: staff" on public.messages;
create policy "messages: staff" on public.messages for all to authenticated
  using (public.is_admin()) with check (public.is_admin() and sender = 'staff' and via = 'admin');
drop policy if exists "messages: client reads" on public.messages;
create policy "messages: client reads" on public.messages for select to authenticated
  using (public.is_my_order(order_id));
drop policy if exists "messages: client writes" on public.messages;
create policy "messages: client writes" on public.messages for insert to authenticated
  with check (public.is_my_order(order_id) and sender = 'client' and via = 'site' and staff_id is null and read_at is null);
grant select, insert, update, delete on public.messages to authenticated;
grant all on public.messages to service_role;

-- лічильники «не прочитано» і час останніх повідомлень
create or replace function private.on_message() returns trigger
language plpgsql security definer set search_path = public, private as $$
declare u text; s text;
begin
  if new.sender = 'client' then
    update public.orders set last_client_msg_at = new.created_at, unread_staff = unread_staff + 1 where id = new.order_id;
  else
    update public.orders set last_staff_msg_at = new.created_at, unread_client = unread_client + 1 where id = new.order_id;
  end if;
  select value into u from private.bot_config where key = 'url';
  select value into s from private.bot_config where key = 'secret';
  if u is not null and s is not null then
    perform net.http_post(url := u, body := jsonb_build_object('type', 'MESSAGE', 'record', to_jsonb(new)),
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-zalik-secret', s));
  end if;
  return new;
exception when others then
  raise warning 'on_message: %', sqlerrm;
  return new;
end $$;
drop trigger if exists messages_after_insert on public.messages;
create trigger messages_after_insert after insert on public.messages for each row execute function private.on_message();

-- позначити прочитаним: команда (повідомлення клієнта) і клієнт (відповіді команди)
create or replace function public.staff_read(p uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  update public.messages set read_at = now() where order_id = p and sender = 'client' and read_at is null;
  update public.orders set unread_staff = 0 where id = p and unread_staff <> 0;
end $$;
create or replace function public.client_read(p uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_my_order(p) then raise exception 'forbidden'; end if;
  update public.messages set read_at = now() where order_id = p and sender = 'staff' and read_at is null;
  update public.orders set unread_client = 0 where id = p and unread_client <> 0;
end $$;

-- кабінет клієнта: лише його заявки й лише потрібні поля
create or replace function public.my_orders()
returns table (id uuid, no text, status smallint, items jsonb, total integer, created_at timestamptz, defense date,
               paid1 integer, paid2 integer, subject text, topic text, unread_client integer, archived boolean)
language sql stable security definer set search_path = public as $$
  select o.id, o.no, o.status, o.items, o.total, o.created_at, o.defense, o.paid1, o.paid2, o.subject, o.topic, o.unread_client, o.archived
  from public.orders o where auth.uid() is not null and o.client_user_id = auth.uid()
  order by o.created_at desc limit 50;
$$;
-- прив'язати заявку до акаунта: за номером і кодом із браузера, або за підтвердженою поштою
create or replace function public.claim_order(p_no text, p_code text) returns uuid
language sql security definer set search_path = public as $$
  update public.orders set client_user_id = auth.uid(), client_email = coalesce(client_email, lower(auth.jwt() ->> 'email'))
  where auth.uid() is not null and no = p_no and link_code is not null and link_code = p_code
    and (client_user_id is null or client_user_id = auth.uid())
  returning id;
$$;
create or replace function public.claim_by_email() returns integer
language plpgsql security definer set search_path = public as $$
declare n integer; e text := lower(coalesce(auth.jwt() ->> 'email', ''));
begin
  if auth.uid() is null or e = '' then return 0; end if;
  update public.orders set client_user_id = auth.uid() where client_user_id is null and lower(client_email) = e;
  get diagnostics n = row_count; return n;
end $$;
revoke all on function public.staff_read(uuid), public.client_read(uuid), public.my_orders(), public.claim_order(text, text), public.claim_by_email() from public, anon;
grant execute on function public.staff_read(uuid), public.client_read(uuid), public.my_orders(), public.claim_order(text, text), public.claim_by_email() to authenticated;
grant execute on function public.is_my_order(uuid), public.is_my_order_path(text) to authenticated;

-- Файли чату: закрите сховище, шлях <id заявки>/<файл>
insert into storage.buckets (id, name, public, file_size_limit)
values ('chat', 'chat', false, 20971520)
on conflict (id) do update set public = false, file_size_limit = 20971520;
drop policy if exists "chat files: staff" on storage.objects;
create policy "chat files: staff" on storage.objects for all to authenticated
  using (bucket_id = 'chat' and public.is_admin()) with check (bucket_id = 'chat' and public.is_admin());
drop policy if exists "chat files: client reads" on storage.objects;
create policy "chat files: client reads" on storage.objects for select to authenticated
  using (bucket_id = 'chat' and public.is_my_order_path(name));
drop policy if exists "chat files: client uploads" on storage.objects;
create policy "chat files: client uploads" on storage.objects for insert to authenticated
  with check (bucket_id = 'chat' and public.is_my_order_path(name));

-- нові повідомлення одразу в адмінці й кабінеті (Realtime)
do $$ begin
  alter publication supabase_realtime add table public.messages;
exception when others then null; end $$;

-- 11. Напрям (складність предмета) — множник ціни: hum ×1, econ ×1,15, law ×1,2, tech ×1,3, med ×1,3, other ×1
alter table public.orders add column if not exists area text check (area is null or area in ('hum','econ','law','tech','med','other'));

-- 12. Нагадування, «Звідки дізнались», відгуки
alter table public.orders add column if not exists passed3_at timestamptz;      -- коли пройдено «Погодження з керівником»
alter table public.orders add column if not exists pay_reminded_at timestamptz; -- нагадування про 2-гу частину вже надіслано
alter table public.orders add column if not exists review_asked_at timestamptz;

create or replace function public.mark_passed3() returns trigger
language plpgsql as $$
begin
  if new.status >= 4 and new.passed3_at is null and (tg_op = 'INSERT' or coalesce(old.status, 0) < 4) then
    new.passed3_at := now();
  end if;
  return new;
end $$;
drop trigger if exists orders_passed3 on public.orders;
create trigger orders_passed3 before insert or update of status on public.orders for each row execute function public.mark_passed3();

-- сайт не може сам ставити службові позначки
drop policy if exists "site can create orders" on public.orders;
create policy "site can create orders" on public.orders
  for insert to anon, authenticated
  with check (status = 0 and paid1 = 0 and paid2 = 0 and notes is null and archived = false
              and source = 'site' and tg_chat_id is null
              and approved = false and executor_id is null and executor_pay = 0 and exec_msgs is null
              and client_user_id is null and unread_staff = 0 and unread_client = 0
              and last_client_msg_at is null and last_staff_msg_at is null
              and pay_reminded_at is null and review_asked_at is null);

-- Відгуки
create table if not exists public.reviews (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null unique references public.orders(id) on delete cascade,
  rating smallint not null check (rating between 1 and 5),
  body text check (body is null or char_length(body) <= 1000),
  can_publish boolean not null default false,   -- клієнт дозволив показати
  published boolean not null default false,     -- власниця/менеджер вирішили показати
  name text check (name is null or char_length(name) <= 60),
  via text not null default 'site' check (via in ('site','telegram')),
  created_at timestamptz not null default now()
);
alter table public.reviews enable row level security;
drop policy if exists "reviews: staff" on public.reviews;
create policy "reviews: staff" on public.reviews for all to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists "reviews: client reads" on public.reviews;
create policy "reviews: client reads" on public.reviews for select to authenticated using (public.is_my_order(order_id));
drop policy if exists "reviews: client writes" on public.reviews;
create policy "reviews: client writes" on public.reviews for insert to authenticated
  with check (public.is_my_order(order_id) and published = false and via = 'site');
grant select, insert, update, delete on public.reviews to authenticated;
grant all on public.reviews to service_role;

-- опубліковані відгуки для сайту (лише ім'я, оцінка, текст)
create or replace function public.public_reviews()
returns table (rating smallint, body text, name text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select r.rating, r.body, coalesce(nullif(split_part(r.name, ' ', 1), ''), 'Клієнт'), r.created_at
  from public.reviews r where r.published and r.can_publish and r.body is not null
  order by r.created_at desc limit 12;
$$;
grant execute on function public.public_reviews() to anon, authenticated;

-- кабінет: чи вже є відгук
drop function if exists public.my_orders();
create or replace function public.my_orders()
returns table (id uuid, no text, status smallint, items jsonb, total integer, created_at timestamptz, defense date,
               paid1 integer, paid2 integer, subject text, topic text, unread_client integer, archived boolean, reviewed boolean)
language sql stable security definer set search_path = public as $$
  select o.id, o.no, o.status, o.items, o.total, o.created_at, o.defense, o.paid1, o.paid2, o.subject, o.topic, o.unread_client, o.archived,
         exists (select 1 from public.reviews r where r.order_id = o.id)
  from public.orders o where auth.uid() is not null and o.client_user_id = auth.uid()
  order by o.created_at desc limit 50;
$$;
revoke all on function public.my_orders() from public, anon;
grant execute on function public.my_orders() to authenticated;

-- Щоденний запуск нагадувань (09:00 за Києвом = 07:00 UTC)
create extension if not exists pg_cron;
do $$ begin perform cron.unschedule('chilsesiia-daily'); exception when others then null; end $$;
select cron.schedule('chilsesiia-daily', '0 7 * * *', $cron$
  select net.http_post(
    url := (select value from private.bot_config where key = 'url'),
    body := '{"type":"CRON"}'::jsonb,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-zalik-secret', (select value from private.bot_config where key = 'secret'))
  );
$cron$);

-- ===== Мої платежі (нагадування власнику) і заповненість сховища =====
create table if not exists public.bills (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  amount numeric,
  due date not null,
  period text not null default 'year' check (period in ('once','month','quarter','year')),
  url text,
  note text,
  created_at timestamptz not null default now()
);
alter table public.bills enable row level security;
drop policy if exists bills_owner on public.bills;
create policy bills_owner on public.bills for all to authenticated using (public.is_owner()) with check (public.is_owner());
grant select, insert, update, delete on public.bills to authenticated;

create or replace function public.storage_used() returns jsonb
language plpgsql security definer set search_path = public, storage as $$
begin
  if not (public.is_owner() or coalesce(auth.role(),'') = 'service_role') then raise exception 'forbidden'; end if;
  return jsonb_build_object(
    'files', (select coalesce(sum((metadata->>'size')::bigint),0) from storage.objects),
    'db', pg_database_size(current_database()));
end $$;
revoke all on function public.storage_used() from public, anon;
grant execute on function public.storage_used() to authenticated, service_role;

insert into public.bills (title, amount, due, period, url, note)
select * from (values
  ('Домен chilsesiia.com.ua', 713::numeric, date '2027-12-01', 'year', 'https://nic.ua/uk/my/domains', 'Продовження в nic.ua. Якщо не продовжити — сайт і пошта перестануть працювати.'),
  ('DNS-сервери nic.ua', null, date '2027-03-01', 'year', 'https://nic.ua/uk/my/nameservers/2903314', 'Без них домен не знатиме, куди вести на сайт, і не працюватиме пошта Brevo.'),
  ('ЄСВ за квартал', 5707.02, date '2027-01-20', 'quarter', 'https://cabinet.tax.gov.ua', 'До 20 числа місяця після кварталу. Мінімальний ЄСВ 2026; на 2027 сума зміниться — звір у кабінеті.'),
  ('Єдиний податок 5% + військовий збір 1%', null, date '2027-02-19', 'quarter', 'https://cabinet.tax.gov.ua', 'Для 3 групи: декларація до 9 числа, оплата до 19 числа другого місяця після кварталу. Суму див. у «Фінансах». Звір з бухгалтером, яка в тебе група.')
) v(title, amount, due, period, url, note)
where not exists (select 1 from public.bills);

-- ===== ШІ-помічник у чаті з клієнтом =====
-- режим чату заявки: on — відповідає ШІ; off — веде менеджер; handoff — клієнт/ШІ покликали менеджера
alter table public.orders add column if not exists ai_mode text not null default 'on' check (ai_mode in ('on','off','handoff'));
alter table public.orders add column if not exists ai_handoff_reason text check (ai_handoff_reason is null or char_length(ai_handoff_reason) <= 300);
alter table public.orders add column if not exists ai_handoff_at timestamptz;

-- повідомлення від ШІ (відповідь клієнту від імені «Помічника Чілсесії»)
alter table public.messages drop constraint if exists messages_sender_check;
alter table public.messages add constraint messages_sender_check check (sender in ('client','staff','ai'));

-- лічильники: відповідь ШІ рахується як відповідь команди (клієнт бачить «непрочитане»)
create or replace function private.on_message() returns trigger
language plpgsql security definer set search_path = public, private as $$
declare u text; s text;
begin
  if new.sender = 'client' then
    update public.orders set last_client_msg_at = new.created_at, unread_staff = unread_staff + 1 where id = new.order_id;
  else
    update public.orders set last_staff_msg_at = new.created_at, unread_client = unread_client + 1,
      ai_mode = case when new.sender = 'staff' and ai_mode <> 'off' then 'off' else ai_mode end
    where id = new.order_id;
  end if;
  select value into u from private.bot_config where key = 'url';
  select value into s from private.bot_config where key = 'secret';
  if u is not null and s is not null then
    perform net.http_post(url := u, body := jsonb_build_object('type', 'MESSAGE', 'record', to_jsonb(new)),
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-zalik-secret', s), timeout_milliseconds := 60000);
  end if;
  return new;
exception when others then
  raise warning 'on_message: %', sqlerrm;
  return new;
end $$;

-- клієнт читає й відповіді ШІ
create or replace function public.client_read(p uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_my_order(p) then raise exception 'forbidden'; end if;
  update public.messages set read_at = now() where order_id = p and sender in ('staff','ai') and read_at is null;
  update public.orders set unread_client = 0 where id = p and unread_client <> 0;
end $$;

-- кнопка «Покликати менеджера» в кабінеті на сайті
create or replace function public.client_handoff(p uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_my_order(p) then raise exception 'forbidden'; end if;
  update public.orders set ai_mode = 'handoff', ai_handoff_at = now(), ai_handoff_reason = 'Клієнт натиснув «Покликати менеджера»'
  where id = p and ai_mode <> 'handoff';
  insert into public.messages (order_id, sender, via, body) values (p, 'client', 'site', '🙋 Покличте, будь ласка, менеджера');
end $$;
revoke all on function public.client_handoff(uuid) from public, anon;
grant execute on function public.client_handoff(uuid) to authenticated;

-- кабінет клієнта: + режим чату
drop function if exists public.my_orders();
create or replace function public.my_orders()
returns table (id uuid, no text, status smallint, items jsonb, total integer, created_at timestamptz, defense date,
               paid1 integer, paid2 integer, subject text, topic text, unread_client integer, archived boolean, reviewed boolean, ai_mode text)
language sql stable security definer set search_path = public as $$
  select o.id, o.no, o.status, o.items, o.total, o.created_at, o.defense, o.paid1, o.paid2, o.subject, o.topic, o.unread_client, o.archived,
         exists (select 1 from public.reviews r where r.order_id = o.id), o.ai_mode
  from public.orders o where auth.uid() is not null and o.client_user_id = auth.uid()
  order by o.created_at desc limit 50;
$$;
grant execute on function public.my_orders() to authenticated;

-- загальний вимикач (Налаштування → «ШІ відповідає клієнтам»)
insert into public.settings (key, value) values ('ai_chat', '{"on": true}') on conflict (key) do nothing;

-- ===== Коли востаннє змінили дату захисту (для терміновості: від цього моменту до захисту) =====
alter table public.orders add column if not exists defense_set_at timestamptz;
create or replace function private.orders_defense_set() returns trigger
language plpgsql as $$
begin
  if tg_op = 'INSERT' then
    new.defense_set_at := coalesce(new.defense_set_at, new.created_at, now());
  elsif new.defense is distinct from old.defense then
    new.defense_set_at := now();
  end if;
  return new;
end $$;
drop trigger if exists orders_defense_set on public.orders;
create trigger orders_defense_set before insert or update of defense on public.orders
  for each row execute function private.orders_defense_set();
update public.orders set defense_set_at = created_at where defense_set_at is null;

-- ===== monobank: журнал вхідних платежів (кожна операція обробляється один раз) =====
create table if not exists public.mono_payments (
  id text primary key,
  amount integer not null,
  text text,
  payer text,
  at timestamptz not null default now(),
  order_id uuid references public.orders(id) on delete set null,
  created_at timestamptz not null default now()
);
alter table public.mono_payments enable row level security;
drop policy if exists mono_owner_read on public.mono_payments;
create policy mono_owner_read on public.mono_payments for select to authenticated using (public.is_owner());
grant select on public.mono_payments to authenticated;
grant all on public.mono_payments to service_role;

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

-- ===== Акція старту (3 × 1 ₴, 5 × −50%) і промокоди друга (−10%) =====
-- discount: p1 = за 1 ₴, p50 = −50%, ref = −10% за промокодом друга, refb = −10% бонус тому, хто запросив
alter table public.orders add column if not exists discount text check (discount is null or discount in ('p1','p50','ref','refb'));
alter table public.orders add column if not exists base_total integer check (base_total is null or base_total between 0 and 1000000);
alter table public.orders add column if not exists promo_until timestamptz;  -- бронь місця в акції (до оплати)

-- Промокоди: один на акаунт кабінету
create table if not exists public.ref_codes (
  code       text primary key check (code ~ '^ZL-[A-Z0-9]{5}$'),
  user_id    uuid unique not null references auth.users(id) on delete cascade,
  email      text,
  created_at timestamptz not null default now()
);
alter table public.ref_codes enable row level security;
drop policy if exists "ref_codes: owner reads" on public.ref_codes;
create policy "ref_codes: owner reads" on public.ref_codes for select to authenticated using (public.is_owner());

-- Бонус тому, хто запросив: −10% на наступне замовлення, коли друг оплатив
create table if not exists public.ref_bonuses (
  id           uuid primary key default gen_random_uuid(),
  code         text not null references public.ref_codes(code) on delete cascade,
  friend_order uuid unique not null references public.orders(id) on delete cascade,
  used_order   uuid references public.orders(id) on delete set null,
  created_at   timestamptz not null default now()
);
alter table public.ref_bonuses enable row level security;
drop policy if exists "ref_bonuses: owner reads" on public.ref_bonuses;
create policy "ref_bonuses: owner reads" on public.ref_bonuses for select to authenticated using (public.is_owner());

-- ліміти акції
insert into public.settings (key, value) values ('promo', '{"p1": 3, "p50": 5, "max": 3000, "hold_h": 48}') on conflict (key) do nothing;

-- скільки місць зайнято (оплачені + заброньовані й ще не прострочені)
create or replace function private.promo_used(t text, skip uuid default null) returns integer
language sql stable security definer set search_path = public as $$
  select count(*)::int from public.orders o
  where o.discount = t and (skip is null or o.id <> skip)
    and (o.paid1 > 0 or o.paid2 > 0 or (not o.archived and o.promo_until > now()));
$$;

create or replace function public.promo_info() returns jsonb
language sql stable security definer set search_path = public, private as $$
  select jsonb_build_object(
    'p1_left',  greatest(0, coalesce((s.value->>'p1')::int, 3)  - private.promo_used('p1')),
    'p50_left', greatest(0, coalesce((s.value->>'p50')::int, 5) - private.promo_used('p50')),
    'max',      coalesce((s.value->>'max')::int, 3000),
    'hold_h',   coalesce((s.value->>'hold_h')::int, 48))
  from (select coalesce((select value from public.settings where key = 'promo'), '{}'::jsonb) as value) s;
$$;
grant execute on function public.promo_info() to anon, authenticated;

-- чи дійсний промокод (для підказки на сайті)
create or replace function public.ref_check(p text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.ref_codes where code = upper(trim(p)));
$$;
grant execute on function public.ref_check(text) to anon, authenticated;

-- мій промокод (створюється при першому зверненні)
create or replace function public.my_ref_code() returns text
language plpgsql security definer set search_path = public as $$
declare c text; a text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; i int;
begin
  if auth.uid() is null then return null; end if;
  select code into c from public.ref_codes where user_id = auth.uid();
  if c is not null then return c; end if;
  loop
    c := 'ZL-'; for i in 1..5 loop c := c || substr(a, 1 + floor(random()*32)::int, 1); end loop;
    begin
      insert into public.ref_codes (code, user_id, email) values (c, auth.uid(), lower(auth.jwt() ->> 'email'));
      return c;
    exception when unique_violation then
      select code into c from public.ref_codes where user_id = auth.uid();
      if c is not null then return c; end if;
    end;
  end loop;
end $$;
revoke all on function public.my_ref_code() from public, anon;
grant execute on function public.my_ref_code() to authenticated;

-- скільки друзів прийшло за кодом і чи є бонус
create or replace function public.my_ref_stats() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'friends', (select count(*) from public.ref_bonuses b join public.ref_codes c on c.code = b.code where c.user_id = auth.uid()),
    'bonus',   (select count(*) from public.ref_bonuses b join public.ref_codes c on c.code = b.code
                join public.orders f on f.id = b.friend_order
                where c.user_id = auth.uid() and b.used_order is null and (f.paid1 > 0 or f.paid2 > 0)));
$$;
revoke all on function public.my_ref_stats() from public, anon;
grant execute on function public.my_ref_stats() to authenticated;

-- Нова заявка: автоматично застосовуємо акцію / промокод (сума з сайту чи бота — без знижок)
create or replace function private.orders_promo() returns trigger
language plpgsql security definer set search_path = public, private as $$
declare
  s jsonb := coalesce((select value from public.settings where key = 'promo'), '{}'::jsonb);
  lim1 int := coalesce((s->>'p1')::int, 3); lim50 int := coalesce((s->>'p50')::int, 5);
  mx int := coalesce((s->>'max')::int, 3000); hold int := coalesce((s->>'hold_h')::int, 48);
  base int := new.total; big boolean; repeat_client boolean; rc public.ref_codes; bon uuid; em text := lower(new.client_email);
begin
  new.discount := null; new.promo_until := null; new.base_total := null;
  if base is null or base <= 0 then return new; end if;
  big := exists (select 1 from jsonb_array_elements(coalesce(new.items,'[]'::jsonb)) i
                 where (i->>'t') ilike '%дипломн%' or (i->>'t') ilike '%магістерськ%');
  repeat_client := exists (select 1 from public.orders o where o.id <> new.id and (
      (em is not null and lower(o.client_email) = em)
      or (new.tg_chat_id is not null and o.tg_chat_id = new.tg_chat_id)
      or lower(o.contact) = lower(new.contact)));

  -- 1) акція старту: курсова й менші послуги, одна на клієнта
  perform pg_advisory_xact_lock(424201);  -- дві одночасні заявки не займуть одне місце
  if not big and base <= mx and not exists (select 1 from public.orders o where o.discount in ('p1','p50') and (
        (em is not null and lower(o.client_email) = em)
        or (new.tg_chat_id is not null and o.tg_chat_id = new.tg_chat_id)
        or lower(o.contact) = lower(new.contact))) then
    if private.promo_used('p1') < lim1 then
      new.discount := 'p1'; new.base_total := base; new.total := 1; new.promo_until := now() + make_interval(hours => hold);
      return new;
    elsif private.promo_used('p50') < lim50 then
      new.discount := 'p50'; new.base_total := base; new.total := greatest(1, round(base * 0.5 / 10.0)::int * 10);
      new.promo_until := now() + make_interval(hours => hold);
      return new;
    end if;
  end if;

  -- 2) промокод друга: лише для нового клієнта, не власний код
  if coalesce(new.promo,'') <> '' and not repeat_client then
    select * into rc from public.ref_codes where code = upper(trim(new.promo));
    if found and (em is null or coalesce(rc.email,'') <> em) then
      new.discount := 'ref'; new.base_total := base; new.total := round(base * 0.9 / 10.0)::int * 10;
      return new;
    end if;
  end if;

  -- 3) бонус за запрошеного друга (друг уже оплатив)
  if em is not null then
    select b.id into bon from public.ref_bonuses b join public.ref_codes c on c.code = b.code
      join public.orders f on f.id = b.friend_order
      where lower(c.email) = em and b.used_order is null and (f.paid1 > 0 or f.paid2 > 0)
      order by b.created_at limit 1;
    if bon is not null then
      new.discount := 'refb'; new.base_total := base; new.total := round(base * 0.9 / 10.0)::int * 10;  -- бонус позначає orders_ref_link
    end if;
  end if;
  return new;
end $$;
drop trigger if exists orders_promo on public.orders;
create trigger orders_promo before insert on public.orders for each row execute function private.orders_promo();

-- після вставки: записуємо, хто кого запросив
create or replace function private.orders_ref_link() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.discount = 'ref' then
    insert into public.ref_bonuses (code, friend_order) values (upper(trim(new.promo)), new.id) on conflict do nothing;
  elsif new.discount = 'refb' then
    update public.ref_bonuses set used_order = new.id where id = (
      select b.id from public.ref_bonuses b join public.ref_codes c on c.code = b.code
        join public.orders f on f.id = b.friend_order
        where lower(c.email) = lower(new.client_email) and b.used_order is null and (f.paid1 > 0 or f.paid2 > 0)
        order by b.created_at limit 1);
  end if;
  return null;
end $$;
drop trigger if exists orders_ref_link on public.orders;
create trigger orders_ref_link after insert on public.orders for each row execute function private.orders_ref_link();

-- кабінет: + знижка
drop function if exists public.my_orders();
create or replace function public.my_orders()
returns table (id uuid, no text, status smallint, items jsonb, total integer, created_at timestamptz, defense date,
               paid1 integer, paid2 integer, subject text, topic text, unread_client integer, archived boolean, reviewed boolean, ai_mode text,
               discount text, base_total integer, promo_until timestamptz)
language sql stable security definer set search_path = public as $$
  select o.id, o.no, o.status, o.items, o.total, o.created_at, o.defense, o.paid1, o.paid2, o.subject, o.topic, o.unread_client, o.archived,
         exists (select 1 from public.reviews r where r.order_id = o.id), o.ai_mode, o.discount, o.base_total, o.promo_until
  from public.orders o where auth.uid() is not null and o.client_user_id = auth.uid()
  order by o.created_at desc limit 50;
$$;
grant execute on function public.my_orders() to authenticated;

-- статус за номером: + знижка (щоб сайт одразу показав суму після акції)
drop function if exists public.order_status(text);
create or replace function public.order_status(p_no text)
returns table (no text, status smallint, items jsonb, total integer, created_at timestamptz, defense date, paid1 integer, paid2 integer,
               discount text, base_total integer)
language sql stable security definer set search_path = public as $$
  select o.no, o.status, o.items, o.total, o.created_at, o.defense, o.paid1, o.paid2, o.discount, o.base_total
  from public.orders o where o.no = p_no and not o.archived limit 1;
$$;
revoke all on function public.order_status(text) from public;
grant execute on function public.order_status(text) to anon, authenticated;

-- ===== Власний лічильник відвідувань (без cookie, без сторонніх сервісів) =====
create table if not exists public.visits (
  id   bigserial primary key,
  at   timestamptz not null default now(),
  sid  text not null check (sid ~ '^[a-z0-9]{6,16}$'),           -- випадковий id вкладки (sessionStorage), не людина
  ev   text not null check (ev in ('visit','page','cart','submit')),
  page text check (page is null or length(page) <= 20),
  src  text check (src is null or length(src) <= 30),
  dev  text check (dev is null or dev in ('mobile','desktop'))
);
create index if not exists visits_at on public.visits (at desc);
alter table public.visits enable row level security;
drop policy if exists "visits: anyone adds" on public.visits;
create policy "visits: anyone adds" on public.visits for insert to anon, authenticated with check (at > now() - interval '1 minute' and at < now() + interval '1 minute');
drop policy if exists "visits: owner reads" on public.visits;
create policy "visits: owner reads" on public.visits for select to authenticated using (public.is_owner());
grant insert on public.visits to anon, authenticated;
grant usage on sequence public.visits_id_seq to anon, authenticated;

-- Зведення для адмінки (лише власниця)
create or replace function public.visit_stats(p_days int default 7) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare since timestamptz := date_trunc('day', now() at time zone 'Europe/Kyiv') at time zone 'Europe/Kyiv' - make_interval(days => greatest(p_days,1) - 1);
begin
  if not public.is_owner() then raise exception 'forbidden'; end if;
  return jsonb_build_object(
    'visits', (select count(distinct sid) from visits where at >= since and ev = 'visit'),
    'cart',   (select count(distinct sid) from visits where at >= since and ev = 'cart'),
    'submit', (select count(distinct sid) from visits where at >= since and ev = 'submit'),
    'src',  coalesce((select jsonb_object_agg(src, n) from (select coalesce(src,'напряму') src, count(distinct sid) n from visits where at >= since and ev='visit' group by 1 order by 2 desc) x), '{}'),
    'page', coalesce((select jsonb_object_agg(page, n) from (select page, count(distinct sid) n from visits where at >= since and ev='page' and page is not null group by 1) x), '{}'),
    'dev',  coalesce((select jsonb_object_agg(dev, n) from (select coalesce(dev,'?') dev, count(distinct sid) n from visits where at >= since and ev='visit' group by 1) x), '{}'),
    'days', coalesce((select jsonb_agg(jsonb_build_array(d, n) order by m) from (select to_char(at at time zone 'Europe/Kyiv','DD.MM') d, min(at) m, count(distinct sid) n from visits where at >= since and ev='visit' group by 1) x), '[]'));
end $$;
revoke all on function public.visit_stats(int) from public, anon;
grant execute on function public.visit_stats(int) to authenticated;


-- ===== Перефразування на сайті: облік використань (ліміти). Пишe лише бот (service role) =====
create table if not exists public.para_uses (
  id    bigserial primary key,
  at    timestamptz not null default now(),
  who   text not null,           -- хеш IP (саму адресу не зберігаємо)
  mode  text,
  chars integer
);
create index if not exists para_uses_who_at on public.para_uses (who, at desc);
create index if not exists para_uses_at on public.para_uses (at desc);
alter table public.para_uses enable row level security;
drop policy if exists "para_uses: owner reads" on public.para_uses;
create policy "para_uses: owner reads" on public.para_uses for select to authenticated using (public.is_owner());
