-- 9. Заявки, додані вручну в адмінці (особисті, знайомі тощо)
alter table public.orders drop constraint if exists orders_source_check;
alter table public.orders add constraint orders_source_check check (source in ('site','telegram','manual'));
alter table public.orders add column if not exists channel text check (channel is null or char_length(channel) <= 40);
drop policy if exists "admin creates orders" on public.orders;
create policy "admin creates orders" on public.orders for insert to authenticated with check (public.is_admin());
