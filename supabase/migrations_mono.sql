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
