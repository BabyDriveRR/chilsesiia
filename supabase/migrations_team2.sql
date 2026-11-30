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
