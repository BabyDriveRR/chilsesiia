-- ===== Новорічна акція: −50% для перших 5 клієнтів до 31.01.2027 (будь-яка робота, крім магістерської) =====
-- Акцію «за 1 ₴» вимкнено (p1 = 0, p50 = 0). Уже створені заявки з p1/p50 лишаються як були.
-- Новий тип знижки: ny = новорічна −50%.

-- 1) дозволяємо discount = 'ny'
do $$
declare c text;
begin
  for c in select con.conname from pg_constraint con
           join pg_attribute a on a.attrelid = con.conrelid and a.attnum = any(con.conkey)
           where con.conrelid = 'public.orders'::regclass and con.contype = 'c' and a.attname = 'discount'
  loop
    execute format('alter table public.orders drop constraint %I', c);
  end loop;
end $$;
alter table public.orders add constraint orders_discount_check
  check (discount is null or discount in ('p1','p50','ny','ref','refb'));

-- 2) налаштування акції
insert into public.settings (key, value)
values ('promo', '{"p1": 0, "p50": 0, "ny": 5, "ny_until": "2027-02-01T00:00:00+02:00", "max": 3000, "hold_h": 48}')
on conflict (key) do update set value = public.settings.value
  || '{"p1": 0, "p50": 0, "ny": 5, "ny_until": "2027-02-01T00:00:00+02:00"}'::jsonb;

-- 3) що бачить сайт
create or replace function public.promo_info() returns jsonb
language sql stable security definer set search_path = public, private as $$
  select jsonb_build_object(
    'p1_left',  greatest(0, coalesce((s.value->>'p1')::int, 0)  - private.promo_used('p1')),
    'p50_left', greatest(0, coalesce((s.value->>'p50')::int, 0) - private.promo_used('p50')),
    'ny_left',  case when now() < coalesce((s.value->>'ny_until')::timestamptz, '2027-02-01T00:00:00+02:00')
                     then greatest(0, coalesce((s.value->>'ny')::int, 5) - private.promo_used('ny')) else 0 end,
    'ny_total', coalesce((s.value->>'ny')::int, 5),
    'ny_until', coalesce((s.value->>'ny_until'), '2027-02-01T00:00:00+02:00'),
    'max',      coalesce((s.value->>'max')::int, 3000),
    'hold_h',   coalesce((s.value->>'hold_h')::int, 48))
  from (select coalesce((select value from public.settings where key = 'promo'), '{}'::jsonb) as value) s;
$$;
grant execute on function public.promo_info() to anon, authenticated;

-- 4) нова заявка: спершу новорічна акція, далі (за потреби) стара, промокод друга, бонус
create or replace function private.orders_promo() returns trigger
language plpgsql security definer set search_path = public, private as $$
declare
  s jsonb := coalesce((select value from public.settings where key = 'promo'), '{}'::jsonb);
  lim1 int := coalesce((s->>'p1')::int, 0); lim50 int := coalesce((s->>'p50')::int, 0);
  limny int := coalesce((s->>'ny')::int, 5);
  nyend timestamptz := coalesce((s->>'ny_until')::timestamptz, '2027-02-01T00:00:00+02:00');
  mx int := coalesce((s->>'max')::int, 3000); hold int := coalesce((s->>'hold_h')::int, 48);
  base int := new.total; big boolean; mag boolean; repeat_client boolean; had_promo boolean;
  rc public.ref_codes; bon uuid; em text := lower(new.client_email);
begin
  new.discount := null; new.promo_until := null; new.base_total := null;
  if base is null or base <= 0 then return new; end if;
  mag := exists (select 1 from jsonb_array_elements(coalesce(new.items,'[]'::jsonb)) i where (i->>'t') ilike '%магістерськ%');
  big := mag or exists (select 1 from jsonb_array_elements(coalesce(new.items,'[]'::jsonb)) i where (i->>'t') ilike '%дипломн%');
  repeat_client := exists (select 1 from public.orders o where o.id <> new.id and (
      (em is not null and lower(o.client_email) = em)
      or (new.tg_chat_id is not null and o.tg_chat_id = new.tg_chat_id)
      or lower(o.contact) = lower(new.contact)));
  had_promo := exists (select 1 from public.orders o where o.discount in ('p1','p50','ny') and (
      (em is not null and lower(o.client_email) = em)
      or (new.tg_chat_id is not null and o.tg_chat_id = new.tg_chat_id)
      or lower(o.contact) = lower(new.contact)));

  perform pg_advisory_xact_lock(424201);  -- дві одночасні заявки не займуть одне місце

  -- 1) новорічна акція: будь-яка робота, крім магістерської; один раз на клієнта; до кінця 31.01.2027
  if not mag and not had_promo and now() < nyend and private.promo_used('ny') < limny then
    new.discount := 'ny'; new.base_total := base; new.total := greatest(1, round(base * 0.5 / 10.0)::int * 10);
    new.promo_until := now() + make_interval(hours => hold);
    return new;
  end if;

  -- 2) стара акція старту (вимкнена: ліміти 0)
  if not big and base <= mx and not had_promo then
    if private.promo_used('p1') < lim1 then
      new.discount := 'p1'; new.base_total := base; new.total := 1; new.promo_until := now() + make_interval(hours => hold);
      return new;
    elsif private.promo_used('p50') < lim50 then
      new.discount := 'p50'; new.base_total := base; new.total := greatest(1, round(base * 0.5 / 10.0)::int * 10);
      new.promo_until := now() + make_interval(hours => hold);
      return new;
    end if;
  end if;

  -- 3) промокод друга: лише для нового клієнта, не власний код
  if coalesce(new.promo,'') <> '' and not repeat_client then
    select * into rc from public.ref_codes where code = upper(trim(new.promo));
    if found and (em is null or coalesce(rc.email,'') <> em) then
      new.discount := 'ref'; new.base_total := base; new.total := round(base * 0.9 / 10.0)::int * 10;
      return new;
    end if;
  end if;

  -- 4) бонус за запрошеного друга (друг уже оплатив)
  if em is not null then
    select b.id into bon from public.ref_bonuses b join public.ref_codes c on c.code = b.code
      join public.orders f on f.id = b.friend_order
      where lower(c.email) = em and b.used_order is null and (f.paid1 > 0 or f.paid2 > 0)
      order by b.created_at limit 1;
    if bon is not null then
      new.discount := 'refb'; new.base_total := base; new.total := round(base * 0.9 / 10.0)::int * 10;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists orders_promo on public.orders;
create trigger orders_promo before insert on public.orders for each row execute function private.orders_promo();
