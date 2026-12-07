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
