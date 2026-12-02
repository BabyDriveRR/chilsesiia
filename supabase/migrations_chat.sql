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
