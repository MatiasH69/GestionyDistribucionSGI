-- Sesión 2: ejecutar durante los primeros 15 segundos de la sesión 1.
begin;
set local statement_timeout = '90s';
do $test$
declare
  v_conteo bigint;
  v_admin uuid;
begin
  select c.id into strict v_conteo from public.conteo_inicial_conciliacion c
  join public.producto_catalogo p on p.id_producto = c.id_producto
  where p.nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026'
    and c.talla = 'QA-GUARDIA-A-2026' and c.estado = 'PENDIENTE';
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  if v_admin is null then raise exception 'No hay una cuenta admin activa.'; end if;
  perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 'APROBADO', null);
  if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'SIN_CAMBIOS' then
    raise exception 'La guardia no devolvió SIN_CAMBIOS al aprobar.';
  end if;
  perform pg_sleep(25);
end;
$test$;
commit;
select 'Corte aprobado antes de las escrituras' as resultado;
