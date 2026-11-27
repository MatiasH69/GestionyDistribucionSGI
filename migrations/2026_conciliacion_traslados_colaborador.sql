-- Experimental: requiere la guardia, las clasificaciones y la trazabilidad de traslados.
-- Solo clasifica el traslado para los cortes que acreditan la dotación física.
begin;

alter function public.resolver_transferencia_atomica(text, bigint, text, text, uuid)
  rename to resolver_transferencia_sin_corte_traslado;

create function public.resolver_transferencia_atomica(
  p_tipo text, p_id_solicitud bigint, p_estado text, p_observacion_resolucion text, p_id_usuario uuid
)
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public
as $function$
declare
  v_solicitud public.transferencia_colaborador_solicitud%rowtype;
  v_controlada boolean;
  v_sucursal integer;
  v_activo boolean;
  v_ultimo bigint;
  v_ultimo_movimiento bigint;
  v_candidatos jsonb := '[]'::jsonb;
  v_corte record;
  v_destino record;
  v_origen_estado jsonb;
  v_destino_estado jsonb;
  v_fisico bigint;
  v_sistema bigint;
  v_item jsonb;
  v_movimiento integer;
  v_numero bigint;
  v_marca_origen bigint;
  v_marca_destino bigint;
  v_cambio_origen bigint;
  v_cambio_destino bigint;
  v_delta bigint;
  v_cantidad bigint;
  v_producto integer;
  v_talla text;
  v_conteo_origen bigint;
  v_conteo_destino bigint;
  v_respuesta jsonb;
begin
  if p_tipo is distinct from 'colaborador' or p_estado is distinct from 'APROBADA' then
    return public.resolver_transferencia_sin_corte_traslado(
      p_tipo, p_id_solicitud, p_estado, p_observacion_resolucion, p_id_usuario
    );
  end if;
  select count(*) = 3 and exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.resolver_transferencia_sin_corte_traslado(text,bigint,text,text,uuid)'::regprocedure
      and p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = '7066c7d7090ec4d45d945d957e4ee501'
  ) and exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.conciliacion_registrar_cambio_observado()'::regprocedure
      and p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = 'a2696ca917aef9ef433353f326b5f404'
  ) into v_controlada
  from pg_catalog.pg_proc p
  where not p.prosecdef
    and (p.oid, md5(replace(p.prosrc, E'\r\n', E'\n'))) in (
      ('public.resolver_transferencia_sin_clasificacion(text,bigint,text,text,uuid)'::regprocedure,
       'cb7003c7ad7ebe7c441d5f93a4920ddc'),
      ('public.registrar_dotacion_trasladada()'::regprocedure, 'e561986a8c7e939320f13b9c01bc509e'),
      ('public.consultar_guardia_conciliacion(bigint)'::regprocedure, '1e806a8f6289406287866bc80f0c650c')
    );
  if v_controlada is distinct from true or not exists (
    select 1 from public.sucursal_usuaria where id_usuario = p_id_usuario and estado and rol = 'admin'
  ) then
    return public.resolver_transferencia_sin_corte_traslado(
      p_tipo, p_id_solicitud, p_estado, p_observacion_resolucion, p_id_usuario
    );
  end if;
  select * into v_solicitud from public.transferencia_colaborador_solicitud
  where id_solicitud = p_id_solicitud for update;
  if not found or v_solicitud.estado <> 'PENDIENTE'
     or v_solicitud.id_sucursal_origen = v_solicitud.id_sucursal_destino then
    return public.resolver_transferencia_sin_corte_traslado(
      p_tipo, p_id_solicitud, p_estado, p_observacion_resolucion, p_id_usuario
    );
  end if;
  select id_sucursal, activo into v_sucursal, v_activo from public.colaborador
  where id_colaborador = v_solicitud.id_colaborador for no key update;
  if not found or v_activo is distinct from true or v_sucursal <> v_solicitud.id_sucursal_origen then
    return public.resolver_transferencia_sin_corte_traslado(
      p_tipo, p_id_solicitud, p_estado, p_observacion_resolucion, p_id_usuario
    );
  end if;
  select coalesce(max(id), 0) into v_ultimo from public.conciliacion_cambio_observado
  where transaccion = txid_current();
  select coalesce(max(id_movimiento), 0) into v_ultimo_movimiento from public.colaborador_movimiento;

  for v_corte in
    select distinct on (c.id_producto, c.talla) c.id, c.id_producto, c.talla, c.instantanea
    from public.conteo_inicial_conciliacion c
    join public.conciliacion_corte_guardia g on g.id_conteo = c.id
    where c.estado = 'APROBADO' and c.id_sucursal = v_solicitud.id_sucursal_origen
    order by c.id_producto, c.talla, c.fecha_resolucion desc, c.id desc
  loop
    if not exists (
      select 1 from jsonb_array_elements(v_corte.instantanea -> 'colaboradores') c
      where (c ->> 'id')::integer = v_solicitud.id_colaborador
    ) then continue; end if;
    select c.id, c.instantanea into v_destino
    from public.conteo_inicial_conciliacion c
    join public.conciliacion_corte_guardia g on g.id_conteo = c.id
    where c.estado = 'APROBADO' and c.id_sucursal = v_solicitud.id_sucursal_destino
      and c.id_producto = v_corte.id_producto and c.talla = v_corte.talla
    order by c.fecha_resolucion desc, c.id desc limit 1;
    if not found or exists (
      select 1 from jsonb_array_elements(v_destino.instantanea -> 'colaboradores') c
      where (c ->> 'id')::integer = v_solicitud.id_colaborador
    ) then continue; end if;

    v_origen_estado := public.consultar_guardia_conciliacion(v_corte.id);
    v_destino_estado := public.consultar_guardia_conciliacion(v_destino.id);
    if v_origen_estado ->> 'estado' not in ('SIN_CAMBIOS', 'MOVIMIENTOS_CLASIFICADOS')
       or v_destino_estado ->> 'estado' not in ('SIN_CAMBIOS', 'MOVIMIENTOS_CLASIFICADOS') then
      continue;
    end if;
    if v_origen_estado ->> 'estado' = 'SIN_CAMBIOS' then
      select (d ->> 'cantidad')::bigint into v_fisico
      from jsonb_array_elements(v_origen_estado -> 'dotacion_inicial') d
      where (d ->> 'id_colaborador')::integer = v_solicitud.id_colaborador;
    else
      select (d ->> 'teorica')::bigint into v_fisico
      from jsonb_array_elements(v_origen_estado -> 'dotacion') d
      where (d ->> 'id_colaborador')::integer = v_solicitud.id_colaborador;
    end if;
    select coalesce(sum(d.cantidad_en_uso), 0)::bigint into v_sistema
    from public.colaborador_stock_dotacion d
    where d.id_colaborador = v_solicitud.id_colaborador
      and d.id_producto = v_corte.id_producto and d.talla = v_corte.talla;
    if v_fisico is distinct from v_sistema then continue; end if;
    if v_destino_estado ->> 'estado' = 'MOVIMIENTOS_CLASIFICADOS'
       and exists (
         select 1 from jsonb_array_elements(v_destino_estado -> 'dotacion') d
         where (d ->> 'id_colaborador')::integer = v_solicitud.id_colaborador
           and ((d ->> 'teorica')::bigint <> 0 or (d ->> 'sistema')::bigint <> 0)
       ) then continue; end if;
    v_candidatos := v_candidatos || jsonb_build_array(jsonb_build_object(
      'origen', v_corte.id, 'destino', v_destino.id, 'producto', v_corte.id_producto,
      'talla', v_corte.talla, 'cantidad', v_sistema
    ));
  end loop;

  v_respuesta := public.resolver_transferencia_sin_corte_traslado(
    p_tipo, p_id_solicitud, p_estado, p_observacion_resolucion, p_id_usuario
  );
  if v_respuesta ->> 'status' is distinct from 'success' then return v_respuesta; end if;
  select count(*), min(m.id_movimiento) into v_numero, v_movimiento
  from public.colaborador_movimiento m
  join public.traslado_dotacion_registro r on r.id_movimiento = m.id_movimiento
  where m.id_movimiento > v_ultimo_movimiento
    and m.xmin::text::bigint = mod(txid_current(), 4294967296::bigint)
    and m.id_colaborador = v_solicitud.id_colaborador
    and m.id_sucursal_origen = v_solicitud.id_sucursal_origen
    and m.id_sucursal_destino = v_solicitud.id_sucursal_destino
    and m.id_usuario_autoriza = p_id_usuario;
  if v_numero <> 1 then return v_respuesta; end if;
  select count(*), min(id) into v_numero, v_marca_origen from public.conciliacion_cambio_observado
  where transaccion = txid_current() and id > v_ultimo and componente = 'DOTACION'
    and id_sucursal = v_solicitud.id_sucursal_origen and id_colaborador = v_solicitud.id_colaborador
    and id_producto is null and talla is null and variacion is null;
  if v_numero <> 1 then return v_respuesta; end if;
  select count(*), min(id) into v_numero, v_marca_destino from public.conciliacion_cambio_observado
  where transaccion = txid_current() and id > v_ultimo and componente = 'DOTACION'
    and id_sucursal = v_solicitud.id_sucursal_destino and id_colaborador = v_solicitud.id_colaborador
    and id_producto is null and talla is null and variacion is null;
  if v_numero <> 1 then return v_respuesta; end if;

  for v_item in select value from jsonb_array_elements(v_candidatos)
  loop
    v_producto := (v_item ->> 'producto')::integer;
    v_talla := v_item ->> 'talla';
    v_cantidad := (v_item ->> 'cantidad')::bigint;
    v_conteo_origen := (v_item ->> 'origen')::bigint;
    v_conteo_destino := (v_item ->> 'destino')::bigint;
    if v_cantidad = 0 then
      if exists (select 1 from public.traslado_dotacion_detalle
                 where id_movimiento = v_movimiento and id_producto = v_producto and talla = v_talla) then
        continue;
      end if;
    elsif not exists (
      select 1 from public.traslado_dotacion_detalle
      where id_movimiento = v_movimiento and id_producto = v_producto
        and talla = v_talla and cantidad = v_cantidad
    ) then continue;
    end if;
    select count(*), min(id), min(variacion) into v_numero, v_cambio_origen, v_delta
    from public.conciliacion_cambio_observado
    where transaccion = txid_current() and id > v_ultimo and componente = 'DOTACION'
      and id_sucursal = v_solicitud.id_sucursal_origen and id_colaborador = v_solicitud.id_colaborador
      and id_producto = v_producto and talla = v_talla;
    if (v_cantidad = 0 and v_numero <> 0)
       or (v_cantidad > 0 and (v_numero <> 1 or v_delta is distinct from -v_cantidad)) then continue; end if;
    select count(*), min(id), min(variacion) into v_numero, v_cambio_destino, v_delta
    from public.conciliacion_cambio_observado
    where transaccion = txid_current() and id > v_ultimo and componente = 'DOTACION'
      and id_sucursal = v_solicitud.id_sucursal_destino and id_colaborador = v_solicitud.id_colaborador
      and id_producto = v_producto and talla = v_talla;
    if (v_cantidad = 0 and v_numero <> 0)
       or (v_cantidad > 0 and (v_numero <> 1 or v_delta is distinct from v_cantidad)) then continue; end if;
    insert into public.conciliacion_traslado_corte (id_cambio, id_conteo, id_movimiento)
    values (v_marca_origen, v_conteo_origen, v_movimiento),
           (v_marca_destino, v_conteo_destino, v_movimiento);
    if v_cantidad > 0 then
      insert into public.conciliacion_traslado_corte (id_cambio, id_conteo, id_movimiento)
      values (v_cambio_origen, v_conteo_origen, v_movimiento),
             (v_cambio_destino, v_conteo_destino, v_movimiento);
    end if;
  end loop;
  return v_respuesta;
end;
$function$;
revoke all on function public.resolver_transferencia_atomica(text, bigint, text, text, uuid)
  from public, anon, authenticated;
grant execute on function public.resolver_transferencia_atomica(text, bigint, text, text, uuid) to service_role;

commit;
