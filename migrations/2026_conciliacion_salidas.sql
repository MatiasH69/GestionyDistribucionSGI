-- Experimental: requiere la guardia y las clasificaciones de facturas y entregas.
-- Probar solo en Testeo antes de instalar. No clasifica todavía otros movimientos.
begin;

create table public.conciliacion_salida_efecto (
  id_cambio bigint primary key references public.conciliacion_cambio_observado(id),
  id_salida integer not null references public.salida_stock(id_salida),
  id_sucursal integer not null,
  id_producto integer not null,
  talla text not null,
  id_colaborador integer,
  componente text not null check (componente in ('STOCK', 'DOTACION')),
  variacion bigint not null,
  check ((componente = 'STOCK' and id_colaborador is null)
      or (componente = 'DOTACION' and id_colaborador is not null)),
  unique (id_salida, componente)
);
alter table public.conciliacion_salida_efecto enable row level security;
revoke all on public.conciliacion_salida_efecto from public, anon, authenticated, service_role;
grant select on public.conciliacion_salida_efecto to service_role;

alter function public.registrar_salida_stock_trazable_atomico(text, integer, uuid, integer, text, integer, integer, text)
  rename to registrar_salida_stock_sin_clasificacion;

create function public.registrar_salida_stock_trazable_atomico(
  p_origen text, p_id_colaborador integer, p_id_usuario uuid, p_id_producto integer,
  p_talla text, p_cantidad integer, p_id_sucursal integer, p_tipo_salida text
)
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public
as $function$
declare
  v_ultimo_cambio bigint;
  v_ultima_salida bigint;
  v_respuesta jsonb;
  v_controlada boolean;
  v_id_salida integer;
  v_salidas bigint;
  v_id_stock bigint;
  v_num_stock bigint;
  v_delta_stock bigint;
  v_id_dotacion bigint;
  v_num_dotacion bigint;
  v_delta_dotacion bigint;
begin
  select count(*) = 4 and exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.conciliacion_registrar_cambio_observado()'::regprocedure
      and p.prosecdef
      and md5(replace(p.prosrc, E'\r\n', E'\n')) = 'a2696ca917aef9ef433353f326b5f404'
  ) into v_controlada
  from pg_catalog.pg_proc p
  where not p.prosecdef
    and (p.oid, md5(replace(p.prosrc, E'\r\n', E'\n'))) in (
      ('public.registrar_salida_stock_sin_clasificacion(text,integer,uuid,integer,text,integer,integer,text)'::regprocedure,
       '0bda7935f894ac3a760cd43037775361'),
      ('public.registrar_stock_out_atomico(text,integer,uuid,integer,text,integer,integer,text)'::regprocedure,
       '5cad39e45f22614a2f7304a472963fec'),
      ('public.validar_colaborador_activo_para_dotacion()'::regprocedure,
       'bf915302218a56998756d241a523788d'),
      ('public.completar_trazabilidad_salida_stock()'::regprocedure,
       '3a41189b6e025564d9a817d141b9452a')
    );
  select coalesce(max(id), 0) into v_ultimo_cambio from public.conciliacion_cambio_observado
  where transaccion = txid_current();
  select coalesce(max(id_salida), 0) into v_ultima_salida from public.salida_stock;
  v_respuesta := public.registrar_salida_stock_sin_clasificacion(
    p_origen, p_id_colaborador, p_id_usuario, p_id_producto, p_talla,
    p_cantidad, p_id_sucursal, p_tipo_salida
  );
  if v_controlada is distinct from true or v_respuesta ->> 'status' is distinct from 'success' then
    return v_respuesta;
  end if;
  select count(*), min(id_salida) into v_salidas, v_id_salida
  from public.salida_stock s
  where s.id_salida > v_ultima_salida
    and s.xmin::text::bigint = mod(txid_current(), 4294967296::bigint)
    and s.id_sucursal_origen = p_id_sucursal and s.id_producto = p_id_producto
    and s.talla = p_talla and s.cantidad = p_cantidad and s.tipo_salida = p_tipo_salida
    and s.id_usuario = p_id_usuario
    and s.id_colaborador is not distinct from
      (case when p_origen = 'dotacion' then p_id_colaborador else null end);
  if v_salidas <> 1 then
    return v_respuesta;
  end if;

  select count(*), min(id), min(variacion) into v_num_stock, v_id_stock, v_delta_stock
  from public.conciliacion_cambio_observado
  where transaccion = txid_current() and id > v_ultimo_cambio
    and id_sucursal = p_id_sucursal and id_producto = p_id_producto
    and talla = p_talla and componente = 'STOCK' and id_colaborador is null;
  select count(*), min(id), min(variacion) into v_num_dotacion, v_id_dotacion, v_delta_dotacion
  from public.conciliacion_cambio_observado
  where transaccion = txid_current() and id > v_ultimo_cambio
    and id_sucursal = p_id_sucursal and id_producto = p_id_producto
    and talla = p_talla and componente = 'DOTACION' and id_colaborador = p_id_colaborador;

  if p_origen = 'inventario' and v_num_stock = 1 and v_delta_stock = -p_cantidad::bigint then
    insert into public.conciliacion_salida_efecto
      (id_cambio, id_salida, id_sucursal, id_producto, talla, id_colaborador, componente, variacion)
    values (v_id_stock, v_id_salida, p_id_sucursal, p_id_producto, p_talla, null, 'STOCK', v_delta_stock);
  elsif p_origen = 'dotacion' and v_num_dotacion = 1 and v_delta_dotacion = -p_cantidad::bigint
    and ((p_tipo_salida = 'Devolucion conforme a Stock' and v_num_stock = 1 and v_delta_stock = p_cantidad)
      or (p_tipo_salida = 'Renuncia sin devolucion'
          and (v_num_stock = 0 or (v_num_stock = 1 and v_delta_stock = 0)))) then
    insert into public.conciliacion_salida_efecto
      (id_cambio, id_salida, id_sucursal, id_producto, talla, id_colaborador, componente, variacion)
    values (v_id_dotacion, v_id_salida, p_id_sucursal, p_id_producto, p_talla, p_id_colaborador, 'DOTACION', v_delta_dotacion);
    if v_num_stock = 1 then
      insert into public.conciliacion_salida_efecto
        (id_cambio, id_salida, id_sucursal, id_producto, talla, id_colaborador, componente, variacion)
      values (v_id_stock, v_id_salida, p_id_sucursal, p_id_producto, p_talla, null, 'STOCK', v_delta_stock);
    end if;
  end if;
  return v_respuesta;
end;
$function$;
revoke all on function public.registrar_salida_stock_trazable_atomico(text, integer, uuid, integer, text, integer, integer, text)
  from public, anon, authenticated;
grant execute on function public.registrar_salida_stock_trazable_atomico(text, integer, uuid, integer, text, integer, integer, text)
  to service_role;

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
from public.conciliacion_salida_efecto s;

commit;
