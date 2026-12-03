-- ===== Коли востаннє змінили дату захисту (для терміновості: від цього моменту до захисту) =====
alter table public.orders add column if not exists defense_set_at timestamptz;
create or replace function private.orders_defense_set() returns trigger
language plpgsql as $$
begin
  if tg_op = 'INSERT' then
    new.defense_set_at := coalesce(new.defense_set_at, new.created_at, now());
  elsif new.defense is distinct from old.defense then
    new.defense_set_at := now();
  end if;
  return new;
end $$;
drop trigger if exists orders_defense_set on public.orders;
create trigger orders_defense_set before insert or update of defense on public.orders
  for each row execute function private.orders_defense_set();
update public.orders set defense_set_at = created_at where defense_set_at is null;
