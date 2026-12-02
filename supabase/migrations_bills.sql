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
