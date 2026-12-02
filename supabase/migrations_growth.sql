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
