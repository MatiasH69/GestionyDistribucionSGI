-- Experimental: requiere la guardia y las clasificaciones de facturas, entregas y salidas.
-- Los traslados de colaboradores permanecen sin clasificar.
begin;

create table public.conciliacion_traspaso_efecto (
  id_cambio bigint primary key references public.conciliacion_cambio_observado(id),
  clase text not null check (clase in ('SOLICITUD', 'LOTE_ENVIO', 'LOTE_RECIBIDO', 'LOTE_RECHAZADO')),
  referencias jsonb not null check (jsonb_typeof(referencias) = 'array' and jsonb_array_length(referencias) > 0),
  id_sucursal integer not null,
  id_producto integer not null,
  talla text not null,
  variacion bigint not null check (variacion <> 0)
);
alter table public.conciliacion_traspaso_efecto enable row level security;
revoke all on public.conciliacion_traspaso_efecto from public, anon, authenticated, service_role;
grant select on public.conciliacion_traspaso_efecto to service_role;

create function public.conciliacion_registrar_traspaso(
  p_ultimo bigint, p_sucursal integer, p_producto bigint, p_talla text,
  p_variacion bigint, p_clase text, p_referencias jsonb
)
returns void language plpgsql security definer
set search_path = pg_catalog, public
as $function$
declare
  v_numero bigint;
  v_cambio bigint;
  v_variacion bigint;
begin
  select count(*), min(id), min(variacion) into v_numero, v_cambio, v_variacion
  from public.conciliacion_cambio_observado
  where transaccion = txid_current() and id > p_ultimo
    and id_sucursal = p_sucursal and id_producto = p_producto and talla = p_talla
    and componente = 'STOCK' and id_colaborador is null;
  if v_numero = 1 and v_variacion = p_variacion then
    insert into public.conciliacion_traspaso_efecto
      (id_cambio, clase, referencias, id_sucursal, id_producto, talla, variacion)
    values (v_cambio, p_clase, p_referencias, p_sucursal, p_producto, p_talla, p_variacion);
  end if;
end;
$function$;
revoke all on function public.conciliacion_registrar_traspaso(bigint, integer, bigint, text, bigint, text, jsonb)
  from public, anon, authenticated, service_role;

alter function public.resolver_transferencia_atomica(text, bigint, text, text, uuid)
  rename to resolver_transferencia_sin_clasificacion;
create function public.resolver_transferencia_atomica(
  p_tipo text, p_id_solicitud bigint, p_estado text, p_observacion_resolucion text, p_id_usuario uuid
)
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public
as $function$
declare
  v_ultimo bigint;
  v_respuesta jsonb;
  v_controlada boolean;
  v_solicitud public.transferencia_stock_solicitud%rowtype;
begin
  select exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.resolver_transferencia_sin_clasificacion(text,bigint,text,text,uuid)'::regprocedure
      and not p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = 'cb7003c7ad7ebe7c441d5f93a4920ddc'
  ) and exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.conciliacion_registrar_cambio_observado()'::regprocedure
      and p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = 'a2696ca917aef9ef433353f326b5f404'
  ) into v_controlada;
  select coalesce(max(id), 0) into v_ultimo from public.conciliacion_cambio_observado
  where transaccion = txid_current();
  v_respuesta := public.resolver_transferencia_sin_clasificacion(
    p_tipo, p_id_solicitud, p_estado, p_observacion_resolucion, p_id_usuario
  );
  if v_controlada is distinct from true or p_tipo <> 'stock' or p_estado <> 'APROBADA'
     or v_respuesta ->> 'status' is distinct from 'success' then
    return v_respuesta;
  end if;
  select * into v_solicitud from public.transferencia_stock_solicitud
  where id_solicitud = p_id_solicitud and estado = 'APROBADA' and id_usuario_resuelve = p_id_usuario;
  if not found then return v_respuesta; end if;
  perform public.conciliacion_registrar_traspaso(
    v_ultimo, v_solicitud.id_sucursal_origen::integer, v_solicitud.id_producto, v_solicitud.talla,
    -v_solicitud.cantidad::bigint, 'SOLICITUD', jsonb_build_array(p_id_solicitud)
  );
  perform public.conciliacion_registrar_traspaso(
    v_ultimo, v_solicitud.id_sucursal_destino::integer, v_solicitud.id_producto, v_solicitud.talla,
    v_solicitud.cantidad::bigint, 'SOLICITUD', jsonb_build_array(p_id_solicitud)
  );
  return v_respuesta;
end;
$function$;
revoke all on function public.resolver_transferencia_atomica(text, bigint, text, text, uuid)
  from public, anon, authenticated;
grant execute on function public.resolver_transferencia_atomica(text, bigint, text, text, uuid) to service_role;

alter function public.crear_lotes_transferencia_atomico(integer, jsonb, uuid, text, jsonb)
  rename to crear_lotes_sin_clasificacion;
create function public.crear_lotes_transferencia_atomico(
  p_id_sucursal_origen integer, p_ids_sucursales_destino jsonb, p_id_usuario_envia uuid,
  p_motivo text, p_items jsonb
)
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public
as $function$
declare
  v_ultimo bigint;
  v_respuesta jsonb;
  v_controlada boolean;
  v_item record;
begin
  select exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.crear_lotes_sin_clasificacion(integer,jsonb,uuid,text,jsonb)'::regprocedure
      and not p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = '8e5d81f87791f07e1b59cafbb4f74204'
  ) and exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.conciliacion_registrar_cambio_observado()'::regprocedure
      and p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = 'a2696ca917aef9ef433353f326b5f404'
  ) into v_controlada;
  select coalesce(max(id), 0) into v_ultimo from public.conciliacion_cambio_observado
  where transaccion = txid_current();
  v_respuesta := public.crear_lotes_sin_clasificacion(
    p_id_sucursal_origen, p_ids_sucursales_destino, p_id_usuario_envia, p_motivo, p_items
  );
  if v_controlada is distinct from true or v_respuesta ->> 'status' is distinct from 'success' then
    return v_respuesta;
  end if;
  for v_item in
    select d.id_producto, d.talla, sum(d.cantidad)::bigint as cantidad,
           jsonb_agg(distinct l.id_lote) as referencias
    from public.transferencia_lote l
    join public.transferencia_lote_detalle d on d.id_lote = l.id_lote
    where l.id_lote in (select value::bigint from jsonb_array_elements_text(v_respuesta -> 'ids_lote'))
      and l.id_sucursal_origen = p_id_sucursal_origen
      and l.id_usuario_envia = p_id_usuario_envia and l.estado = 'EN_TRANSITO'
    group by d.id_producto, d.talla
  loop
    perform public.conciliacion_registrar_traspaso(
      v_ultimo, p_id_sucursal_origen, v_item.id_producto, v_item.talla,
      -v_item.cantidad, 'LOTE_ENVIO', v_item.referencias
    );
  end loop;
  return v_respuesta;
end;
$function$;
revoke all on function public.crear_lotes_transferencia_atomico(integer, jsonb, uuid, text, jsonb)
  from public, anon, authenticated;
grant execute on function public.crear_lotes_transferencia_atomico(integer, jsonb, uuid, text, jsonb) to service_role;

alter function public.resolver_lote_transferencia_atomico(bigint, text, uuid, text)
  rename to resolver_lote_sin_clasificacion;
create function public.resolver_lote_transferencia_atomico(
  p_id_lote bigint, p_estado text, p_id_usuario uuid, p_observacion_resolucion text
)
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public
as $function$
declare
  v_ultimo bigint;
  v_respuesta jsonb;
  v_controlada boolean;
  v_item record;
begin
  select exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.resolver_lote_sin_clasificacion(bigint,text,uuid,text)'::regprocedure
      and not p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = '5a101af5fe5b598d18e19821497ab262'
  ) and exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.conciliacion_registrar_cambio_observado()'::regprocedure
      and p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = 'a2696ca917aef9ef433353f326b5f404'
  ) into v_controlada;
  select coalesce(max(id), 0) into v_ultimo from public.conciliacion_cambio_observado
  where transaccion = txid_current();
  v_respuesta := public.resolver_lote_sin_clasificacion(
    p_id_lote, p_estado, p_id_usuario, p_observacion_resolucion
  );
  if v_controlada is distinct from true or v_respuesta ->> 'status' is distinct from 'success' then
    return v_respuesta;
  end if;
  for v_item in
    select case when p_estado = 'RECIBIDO' then l.id_sucursal_destino else l.id_sucursal_origen end as sucursal,
           d.id_producto, d.talla, sum(d.cantidad)::bigint as cantidad
    from public.transferencia_lote l
    join public.transferencia_lote_detalle d on d.id_lote = l.id_lote
    where l.id_lote = p_id_lote and l.estado = p_estado and l.id_usuario_recibe = p_id_usuario
    group by l.id_sucursal_origen, l.id_sucursal_destino, d.id_producto, d.talla
  loop
    perform public.conciliacion_registrar_traspaso(
      v_ultimo, v_item.sucursal::integer, v_item.id_producto, v_item.talla, v_item.cantidad,
      case when p_estado = 'RECIBIDO' then 'LOTE_RECIBIDO' else 'LOTE_RECHAZADO' end,
      jsonb_build_array(p_id_lote)
    );
  end loop;
  return v_respuesta;
end;
$function$;
revoke all on function public.resolver_lote_transferencia_atomico(bigint, text, uuid, text)
  from public, anon, authenticated;
grant execute on function public.resolver_lote_transferencia_atomico(bigint, text, uuid, text) to service_role;

create or replace view public.conciliacion_efectos_clasificados as
select f.id_cambio, f.id_sucursal, f.id_producto, f.talla,
       null::integer as id_colaborador, 'STOCK'::text as componente,
       f.cantidad as variacion, 'FACTURA'::text as tipo
from public.conciliacion_factura_efecto f
union all
select e.id_cambio, e.id_sucursal, e.id_producto, e.talla,
       case when e.componente = 'DOTACION' then e.id_colaborador else null end,
       e.componente, case when e.componente = 'STOCK' then -e.cantidad else e.cantidad end,
       'ENTREGA'::text
from public.conciliacion_entrega_efecto e
union all
select s.id_cambio, s.id_sucursal, s.id_producto, s.talla, s.id_colaborador,
       s.componente, s.variacion, 'SALIDA'::text
from public.conciliacion_salida_efecto s
union all
select t.id_cambio, t.id_sucursal, t.id_producto, t.talla, null::integer,
       'STOCK'::text, t.variacion, 'TRASPASO'::text
from public.conciliacion_traspaso_efecto t;

commit;
