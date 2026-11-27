-- Experimental: requiere la guardia y la clasificación de salidas.
-- Los cambios de actividad permanecen sin verificar hasta un nuevo conteo.
begin;

alter function public.desvincular_colaborador_trazable_atomico(integer, uuid, text)
  rename to desvincular_colaborador_sin_clasificacion;

create function public.desvincular_colaborador_trazable_atomico(
  p_id_colaborador integer, p_id_usuario uuid, p_accion_dotacion text
)
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public
as $function$
declare
  v_ultimo_cambio bigint;
  v_ultima_salida bigint;
  v_respuesta jsonb;
  v_controlada boolean;
  v_sucursal integer;
  v_item record;
  v_num_stock bigint;
  v_id_stock bigint;
  v_delta_stock bigint;
  v_num_dotacion bigint;
  v_id_dotacion bigint;
  v_delta_dotacion bigint;
begin
  select count(*) = 4 and exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.conciliacion_registrar_cambio_observado()'::regprocedure
      and p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = 'a2696ca917aef9ef433353f326b5f404'
  ) into v_controlada
  from pg_catalog.pg_proc p
  where not p.prosecdef
    and (p.oid, md5(replace(p.prosrc, E'\r\n', E'\n'))) in (
      ('public.desvincular_colaborador_sin_clasificacion(integer,uuid,text)'::regprocedure,
       'eca93bb0f4490c9708bdb3c60f594c9e'),
      ('public.desvincular_colaborador_atomico(integer,uuid,text)'::regprocedure,
       '62c952d11325424a73715e1365a7e453'),
      ('public.registrar_salida_por_desvinculacion()'::regprocedure,
       '4549f38b62bfad3710c5cfba43919123'),
      ('public.completar_trazabilidad_salida_stock()'::regprocedure,
       '3a41189b6e025564d9a817d141b9452a')
    );
  select coalesce(max(id), 0) into v_ultimo_cambio
  from public.conciliacion_cambio_observado where transaccion = txid_current();
  select coalesce(max(id_salida), 0) into v_ultima_salida from public.salida_stock;
  v_respuesta := public.desvincular_colaborador_sin_clasificacion(
    p_id_colaborador, p_id_usuario, p_accion_dotacion
  );
  if v_controlada is distinct from true or v_respuesta ->> 'status' is distinct from 'success'
     or p_accion_dotacion is null or p_accion_dotacion not in ('stock', 'merma') then
    return v_respuesta;
  end if;
  select id_sucursal into v_sucursal from public.colaborador
  where id_colaborador = p_id_colaborador and not activo;
  if not found then return v_respuesta; end if;

  for v_item in
    select min(s.id_salida) as id_salida, s.id_producto, s.talla, min(s.cantidad) as cantidad
    from public.salida_stock s
    where s.id_salida > v_ultima_salida
      and s.xmin::text::bigint = mod(txid_current(), 4294967296::bigint)
      and s.id_sucursal_origen = v_sucursal and s.id_colaborador = p_id_colaborador
      and s.id_usuario = p_id_usuario
      and s.tipo_salida = case p_accion_dotacion
        when 'stock' then 'Devolucion conforme a Stock' else 'Renuncia sin devolucion' end
    group by s.id_producto, s.talla
    having count(*) = 1
  loop
    select count(*), min(id), min(variacion) into v_num_stock, v_id_stock, v_delta_stock
    from public.conciliacion_cambio_observado
    where transaccion = txid_current() and id > v_ultimo_cambio
      and id_sucursal = v_sucursal and id_producto = v_item.id_producto
      and talla = v_item.talla and componente = 'STOCK' and id_colaborador is null;
    select count(*), min(id), min(variacion) into v_num_dotacion, v_id_dotacion, v_delta_dotacion
    from public.conciliacion_cambio_observado
    where transaccion = txid_current() and id > v_ultimo_cambio
      and id_sucursal = v_sucursal and id_producto = v_item.id_producto
      and talla = v_item.talla and componente = 'DOTACION' and id_colaborador = p_id_colaborador;
    if v_num_dotacion = 1 and v_delta_dotacion = -v_item.cantidad::bigint
       and ((p_accion_dotacion = 'stock' and v_num_stock = 1 and v_delta_stock = v_item.cantidad)
         or (p_accion_dotacion = 'merma'
           and (v_num_stock = 0 or (v_num_stock = 1 and v_delta_stock = 0)))) then
      insert into public.conciliacion_salida_efecto
        (id_cambio, id_salida, id_sucursal, id_producto, talla, id_colaborador, componente, variacion)
      values (v_id_dotacion, v_item.id_salida, v_sucursal, v_item.id_producto, v_item.talla,
              p_id_colaborador, 'DOTACION', v_delta_dotacion);
      if v_num_stock = 1 then
        insert into public.conciliacion_salida_efecto
          (id_cambio, id_salida, id_sucursal, id_producto, talla, id_colaborador, componente, variacion)
        values (v_id_stock, v_item.id_salida, v_sucursal, v_item.id_producto, v_item.talla,
                null, 'STOCK', v_delta_stock);
      end if;
    end if;
  end loop;
  return v_respuesta;
end;
$function$;
revoke all on function public.desvincular_colaborador_trazable_atomico(integer, uuid, text)
  from public, anon, authenticated;
grant execute on function public.desvincular_colaborador_trazable_atomico(integer, uuid, text) to service_role;

commit;
