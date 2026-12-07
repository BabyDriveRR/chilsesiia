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

