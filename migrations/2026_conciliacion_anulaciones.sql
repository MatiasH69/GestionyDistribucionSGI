-- Experimental: requiere la guardia y las clasificaciones previas.
-- Solo clasifica unidades efectivamente revertidas y respaldadas por una revisión.
begin;

create table public.conciliacion_anulacion_efecto (
  id_cambio bigint primary key references public.conciliacion_cambio_observado(id),
  id_revision integer not null unique references public.anulacion_factura_detalle_revision(id_revision),
  id_sucursal integer not null,
  id_producto integer not null,
  talla text not null,
  cantidad bigint not null check (cantidad > 0)
);
alter table public.conciliacion_anulacion_efecto enable row level security;
revoke all on public.conciliacion_anulacion_efecto from public, anon, authenticated, service_role;
grant select on public.conciliacion_anulacion_efecto to service_role;

alter function public.resolver_anulacion_factura_atomica(integer, text, text, uuid)
  rename to resolver_anulacion_sin_clasificacion;
create function public.resolver_anulacion_factura_atomica(
  p_id_solicitud integer, p_estado text, p_observacion_resolucion text, p_id_usuario_resuelve uuid
)
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public
as $function$
declare
  v_ultimo_cambio bigint;
  v_ultima_revision bigint;
  v_respuesta jsonb;
  v_controlada boolean;
  v_sucursal integer;
  v_factura integer;
  v_item record;
  v_numero bigint;
  v_cambio bigint;
  v_variacion bigint;
begin
  select exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.resolver_anulacion_sin_clasificacion(integer,text,text,uuid)'::regprocedure
      and not p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = '38bfdc08364364d04847c364394f0efd'
  ) and exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.conciliacion_registrar_cambio_observado()'::regprocedure
      and p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = 'a2696ca917aef9ef433353f326b5f404'
  ) into v_controlada;
  select coalesce(max(id), 0) into v_ultimo_cambio
  from public.conciliacion_cambio_observado where transaccion = txid_current();
  select coalesce(max(id_revision), 0) into v_ultima_revision from public.anulacion_factura_detalle_revision;
  v_respuesta := public.resolver_anulacion_sin_clasificacion(
    p_id_solicitud, p_estado, p_observacion_resolucion, p_id_usuario_resuelve
  );
  if v_controlada is distinct from true or p_estado <> 'APROBADA'
     or v_respuesta ->> 'status' is distinct from 'success' then
    return v_respuesta;
  end if;
  select f.id_factura, f.id_sucursal into v_factura, v_sucursal
  from public.anulacion_factura_solicitud s
  join public.factura_ingreso f on f.id_factura = s.id_factura
  where s.id_solicitud = p_id_solicitud and s.estado = 'APROBADA'
    and s.id_usuario_resuelve = p_id_usuario_resuelve;
  if not found then return v_respuesta; end if;

  for v_item in
    select min(r.id_revision) as id_revision, r.id_producto, r.talla,
           min(r.cantidad_revertida)::bigint as cantidad
    from public.anulacion_factura_detalle_revision r
    where r.id_revision > v_ultima_revision
      and r.xmin::text::bigint = mod(txid_current(), 4294967296::bigint)
      and r.id_solicitud = p_id_solicitud and r.id_factura = v_factura
    group by r.id_producto, r.talla
    having count(*) = 1
  loop
    select count(*), min(id), min(variacion) into v_numero, v_cambio, v_variacion
    from public.conciliacion_cambio_observado
    where transaccion = txid_current() and id > v_ultimo_cambio
      and id_sucursal = v_sucursal and id_producto = v_item.id_producto
      and talla = v_item.talla and componente = 'STOCK' and id_colaborador is null;
    if v_numero = 1 and v_variacion = -v_item.cantidad then
      insert into public.conciliacion_anulacion_efecto
        (id_cambio, id_revision, id_sucursal, id_producto, talla, cantidad)
      values (v_cambio, v_item.id_revision, v_sucursal, v_item.id_producto, v_item.talla, v_item.cantidad);
    end if;
  end loop;
  return v_respuesta;
end;
$function$;
revoke all on function public.resolver_anulacion_factura_atomica(integer, text, text, uuid)
  from public, anon, authenticated;
grant execute on function public.resolver_anulacion_factura_atomica(integer, text, text, uuid) to service_role;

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
from public.conciliacion_traspaso_efecto t
union all
select a.id_cambio, a.id_sucursal, a.id_producto, a.talla, null::integer,
       'STOCK'::text, -a.cantidad, 'ANULACION'::text
from public.conciliacion_anulacion_efecto a;

commit;
