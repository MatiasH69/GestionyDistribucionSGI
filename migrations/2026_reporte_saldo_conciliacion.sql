-- Experimental: requiere el conteo inicial y todas las etapas de conciliacion.
begin;

create function public.reporte_saldo_conciliacion(p_id bigint, p_sucursal integer)
returns jsonb language sql stable security invoker
set search_path = pg_catalog, public
as $function$
  select jsonb_build_object(
    'id_conteo', c.id,
    'fecha_resolucion', c.fecha_resolucion,
    'saldo', public.consultar_guardia_conciliacion(c.id)
  )
  from public.conteo_inicial_conciliacion c
  where c.id = p_id and (p_sucursal is null or c.id_sucursal = p_sucursal);
$function$;

revoke all on function public.reporte_saldo_conciliacion(bigint, integer)
  from public, anon, authenticated;
grant execute on function public.reporte_saldo_conciliacion(bigint, integer) to service_role;

commit;
