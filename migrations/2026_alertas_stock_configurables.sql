-- Keeps the existing low-stock threshold of 3 while allowing per-branch,
-- product, and size configuration on each inventory row.

alter table public.inventario_stock
  add column if not exists umbral_stock_bajo integer not null default 3
  check (umbral_stock_bajo between 0 and 1000000);
