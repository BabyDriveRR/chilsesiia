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
