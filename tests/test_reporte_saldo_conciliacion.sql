-- Solo Testeo; requiere las etapas de conciliacion y los fixtures de traslado.
begin;
do $test$
declare
  v_conteo bigint;
  v_sucursal integer;
  v_resultado jsonb;
begin
  select c.id, c.id_sucursal into strict v_conteo, v_sucursal
  from public.conteo_inicial_conciliacion c
  join public.producto_catalogo p on p.id_producto = c.id_producto
  where p.nombre_item = 'CONCILIACION-TRASLADO-CORTE' and c.estado = 'APROBADO'
  order by c.id desc limit 1;
  v_resultado := public.reporte_saldo_conciliacion(v_conteo, v_sucursal);
  if (v_resultado ->> 'id_conteo')::bigint is distinct from v_conteo
     or v_resultado -> 'saldo' is distinct from public.consultar_guardia_conciliacion(v_conteo)
     or public.reporte_saldo_conciliacion(v_conteo, null) is distinct from v_resultado
     or public.reporte_saldo_conciliacion(v_conteo, -1) is not null
     or public.reporte_saldo_conciliacion(0, v_sucursal) is not null then
    raise exception 'El reporte no respeta el conteo, el alcance o el estado de la guardia.';
  end if;
  if has_function_privilege('authenticated', 'public.reporte_saldo_conciliacion(bigint,integer)', 'EXECUTE')
     or has_function_privilege('anon', 'public.reporte_saldo_conciliacion(bigint,integer)', 'EXECUTE')
     or not has_function_privilege('service_role', 'public.reporte_saldo_conciliacion(bigint,integer)', 'EXECUTE') then
    raise exception 'Los permisos del reporte son incorrectos.';
  end if;
end;
$test$;
rollback;
