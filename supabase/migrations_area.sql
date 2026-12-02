-- 11. Напрям (складність предмета) — множник ціни: hum ×1, econ ×1,15, law ×1,2, tech ×1,3, med ×1,3, other ×1
alter table public.orders add column if not exists area text check (area is null or area in ('hum','econ','law','tech','med','other'));
