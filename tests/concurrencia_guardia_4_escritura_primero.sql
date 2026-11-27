-- Sesión 1: ejecutar primero; iniciar el archivo 5 en otra pestaña mientras espera.
begin;
set local statement_timeout = '90s';
do $test$
declare
  v_producto integer;
begin
  select id_producto into strict v_producto from public.producto_catalogo
  where nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026';
  update public.inventario_stock set cantidad_disponible = 9
  where id_sucursal = 11 and id_producto = v_producto and talla = 'QA-GUARDIA-B-2026'
    and cantidad_disponible = 10;
  if not found then raise exception 'No se encontró el stock ficticio esperado.'; end if;
  perform pg_sleep(25);
end;
$test$;
commit;
select 'Escritura anterior al corte confirmada' as resultado;
