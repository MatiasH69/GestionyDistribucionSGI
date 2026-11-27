-- Experimental, solo para Testeo. Requiere la guardia y las facturas completas.
-- Solo clasifica efectos individuales de facturas completas; el resto sigue sin verificar.
begin;

create index conciliacion_cambio_observado_transaccion
  on public.conciliacion_cambio_observado (transaccion, id);

create table public.conciliacion_factura_efecto (
  id_cambio bigint primary key references public.conciliacion_cambio_observado(id),
  id_factura integer not null references public.factura_ingreso(id_factura),
  id_sucursal integer not null,
  id_producto integer not null,
  talla text not null,
  cantidad bigint not null check (cantidad > 0),
  unique (id_factura, id_sucursal, id_producto, talla)
);
alter table public.conciliacion_factura_efecto enable row level security;
revoke all on public.conciliacion_factura_efecto from public, anon, authenticated, service_role;
grant select on public.conciliacion_factura_efecto to service_role;

alter function public.registrar_factura_completa_idempotente(uuid, uuid, text, jsonb)
  rename to registrar_factura_completa_sin_clasificacion;

create function public.registrar_factura_completa_idempotente(
  p_clave uuid, p_usuario uuid, p_hash text, p_datos jsonb
)
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public
as $function$
declare
  v_ultimo bigint;
  v_respuesta jsonb;
  v_factura integer;
  v_sucursal integer;
  v_item record;
  v_cambio bigint;
  v_cantidad_cambios bigint;
  v_variacion bigint;
  v_existia boolean;
  v_version_controlada boolean;
begin
  v_existia := exists (select 1 from public.api_idempotency_request where idempotency_key = p_clave);
  select not p.prosecdef
    and md5(replace(p.prosrc, E'\r\n', E'\n')) = '306fdaf609a445a98adfa02ed603ca6e'
  into v_version_controlada
  from pg_catalog.pg_proc p
  where p.oid = 'public.registrar_factura_completa_sin_clasificacion(uuid,uuid,text,jsonb)'::regprocedure;
  select coalesce(max(id), 0) into v_ultimo from public.conciliacion_cambio_observado
  where transaccion = txid_current();
  v_respuesta := public.registrar_factura_completa_sin_clasificacion(p_clave, p_usuario, p_hash, p_datos);
  if v_existia or v_version_controlada is distinct from true
     or v_respuesta ->> 'status' is distinct from 'success' then
    return v_respuesta;
  end if;
  v_factura := (v_respuesta ->> 'id_factura')::integer;
  select id_sucursal into strict v_sucursal from public.factura_ingreso where id_factura = v_factura;
  for v_item in
    select id_producto, talla, sum(cantidad)::bigint as cantidad
    from public.detalle_factura where id_factura = v_factura
    group by id_producto, talla
  loop
    select count(*), min(id), min(variacion)
    into v_cantidad_cambios, v_cambio, v_variacion
    from public.conciliacion_cambio_observado
    where transaccion = txid_current() and id > v_ultimo and componente = 'STOCK'
      and id_sucursal = v_sucursal and id_producto = v_item.id_producto and talla = v_item.talla;
    if v_cantidad_cambios = 1 and v_variacion = v_item.cantidad then
      insert into public.conciliacion_factura_efecto
        (id_cambio, id_factura, id_sucursal, id_producto, talla, cantidad)
      values (v_cambio, v_factura, v_sucursal, v_item.id_producto, v_item.talla, v_item.cantidad);
    end if;
  end loop;
  return v_respuesta;
end;
$function$;
revoke all on function public.registrar_factura_completa_idempotente(uuid, uuid, text, jsonb)
  from public, anon, authenticated;
grant execute on function public.registrar_factura_completa_idempotente(uuid, uuid, text, jsonb)
  to service_role;

create or replace function public.consultar_guardia_conciliacion(p_id bigint)
returns jsonb language plpgsql stable security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_resultado jsonb;
begin
  if p_id is null or p_id <= 0 then
    raise exception using errcode = 'P0001', message = 'ID de conteo inválido.';
  end if;
  with corte as (
    select c.*, g.id_conteo as id_guardia, g.transaccion, g.instantanea_transacciones,
           g.ultimo_cambio, g.conteo as conteo_guardado
    from public.conteo_inicial_conciliacion c
    left join public.conciliacion_corte_guardia g on g.id_conteo = c.id
    where c.id = p_id
  ), cambios as (
    select m.*, f.id_cambio as clasificado
    from corte c
    join public.conciliacion_cambio_observado m
      on (m.id_sucursal = c.id_sucursal or m.id_sucursal is null)
     and (m.id_producto = c.id_producto or m.id_producto is null)
     and (m.talla = c.talla or m.talla is null)
     and ((m.transaccion = c.transaccion and m.id > c.ultimo_cambio)
       or (m.transaccion <> c.transaccion
           and not txid_visible_in_snapshot(m.transaccion, c.instantanea_transacciones)))
    left join public.conciliacion_factura_efecto f on f.id_cambio = m.id
      and f.id_sucursal = m.id_sucursal and f.id_producto = m.id_producto
      and f.talla = m.talla and f.cantidad = m.variacion and m.componente = 'STOCK'
  )
  select case
    when c.estado <> 'APROBADO' then jsonb_build_object('estado', 'NO_APROBADO')
    when c.id_guardia is null then jsonb_build_object('estado', 'SIN_COBERTURA')
    when c.conteo_guardado <> jsonb_build_object(
      'id_sucursal', c.id_sucursal, 'id_producto', c.id_producto, 'talla', c.talla,
      'instantanea', c.instantanea, 'stock_contado', c.stock_contado,
      'dotacion_contada', c.dotacion_contada
    ) then jsonb_build_object('estado', 'CONTEO_MODIFICADO')
    when exists (select 1 from cambios where clasificado is null) then
      jsonb_build_object('estado', 'CAMBIOS_NO_CLASIFICADOS')
    when exists (select 1 from cambios) then jsonb_build_object(
      'estado', 'MOVIMIENTOS_CLASIFICADOS',
      'stock_inicial', c.stock_contado,
      'dotacion_inicial', c.dotacion_contada,
      'variacion_facturas', (select sum(variacion) from cambios),
      'stock_teorico', c.stock_contado::bigint + (select sum(variacion) from cambios),
      'stock_sistema', (select coalesce(sum(s.cantidad_disponible), 0) from public.inventario_stock s
                        where s.id_sucursal = c.id_sucursal and s.id_producto = c.id_producto and s.talla = c.talla),
      'diferencia_stock', (select coalesce(sum(s.cantidad_disponible), 0) from public.inventario_stock s
                           where s.id_sucursal = c.id_sucursal and s.id_producto = c.id_producto and s.talla = c.talla)
                           - c.stock_contado::bigint - (select sum(variacion) from cambios)
    )
    else jsonb_build_object(
      'estado', 'SIN_CAMBIOS',
      'stock_inicial', c.stock_contado,
      'dotacion_inicial', c.dotacion_contada
    )
  end into v_resultado from corte c;
  if not found then
    raise exception using errcode = 'P0002', message = 'Conteo no encontrado.';
  end if;
  return v_resultado;
end;
$function$;

commit;
