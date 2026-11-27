-- Experimental: requiere la guardia y la clasificación de facturas completas.
-- Cubre el flujo anterior mientras siga habilitado.
begin;

alter function public.registrar_factura_ingreso_atomica(integer, text, text, integer, uuid, jsonb)
  rename to registrar_factura_ingreso_sin_clasificacion;

create function public.registrar_factura_ingreso_atomica(
  p_correlativo_factura integer, p_rut_proveedor text, p_nombre_proveedor text,
  p_id_sucursal integer, p_id_usuario_registra uuid, p_items jsonb
)
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public
as $function$
declare
  v_ultimo bigint;
  v_respuesta jsonb;
  v_controlada boolean;
  v_factura integer;
  v_item record;
  v_numero bigint;
  v_cambio bigint;
  v_variacion bigint;
begin
  select exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.registrar_factura_ingreso_sin_clasificacion(integer,text,text,integer,uuid,jsonb)'::regprocedure
      and not p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = 'fe1061e06957c87bc2c2ffbf1ba4d305'
  ) and exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.conciliacion_registrar_cambio_observado()'::regprocedure
      and p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = 'a2696ca917aef9ef433353f326b5f404'
  ) into v_controlada;
  select coalesce(max(id), 0) into v_ultimo
  from public.conciliacion_cambio_observado where transaccion = txid_current();
  v_respuesta := public.registrar_factura_ingreso_sin_clasificacion(
    p_correlativo_factura, p_rut_proveedor, p_nombre_proveedor,
    p_id_sucursal, p_id_usuario_registra, p_items
  );
  if v_controlada is distinct from true or v_respuesta ->> 'status' is distinct from 'success' then
    return v_respuesta;
  end if;
  v_factura := (v_respuesta ->> 'id_factura')::integer;
  if not exists (
    select 1 from public.factura_ingreso f
    where f.id_factura = v_factura and f.id_sucursal = p_id_sucursal
      and f.id_usuario_registra = p_id_usuario_registra and f.correlativo_factura = p_correlativo_factura
  ) then return v_respuesta; end if;
  for v_item in
    select id_producto, talla, sum(cantidad)::bigint as cantidad
    from public.detalle_factura where id_factura = v_factura
    group by id_producto, talla
  loop
    select count(*), min(id), min(variacion) into v_numero, v_cambio, v_variacion
    from public.conciliacion_cambio_observado
    where transaccion = txid_current() and id > v_ultimo and componente = 'STOCK'
      and id_sucursal = p_id_sucursal and id_producto = v_item.id_producto
      and talla = v_item.talla and id_colaborador is null;
    if v_numero = 1 and v_variacion = v_item.cantidad then
      insert into public.conciliacion_factura_efecto
        (id_cambio, id_factura, id_sucursal, id_producto, talla, cantidad)
      values (v_cambio, v_factura, p_id_sucursal, v_item.id_producto, v_item.talla, v_item.cantidad);
    end if;
  end loop;
  return v_respuesta;
end;
$function$;
revoke all on function public.registrar_factura_ingreso_atomica(integer, text, text, integer, uuid, jsonb)
  from public, anon, authenticated;
grant execute on function public.registrar_factura_ingreso_atomica(integer, text, text, integer, uuid, jsonb)
  to service_role;

commit;
