-- Experimental: no aplicar sin probar en Testeo. Requiere la guardia y
-- 2026_conciliacion_facturas.sql; no clasifica todavía los demás movimientos.
begin;

create table public.conciliacion_entrega_efecto (
  id_cambio bigint primary key references public.conciliacion_cambio_observado(id),
  id_entrega integer not null references public.entrega_insumo(id_entrega),
  id_sucursal integer not null,
  id_producto integer not null,
  talla text not null,
  id_colaborador integer not null,
  componente text not null check (componente in ('STOCK', 'DOTACION')),
  cantidad bigint not null check (cantidad > 0),
  unique (id_entrega, id_producto, talla, componente)
);
alter table public.conciliacion_entrega_efecto enable row level security;
revoke all on public.conciliacion_entrega_efecto from public, anon, authenticated, service_role;
grant select on public.conciliacion_entrega_efecto to service_role;

alter function public.registrar_entrega_masiva_trazable_atomica(integer, jsonb, uuid, integer, text)
  rename to registrar_entrega_masiva_sin_clasificacion;

create function public.registrar_entrega_masiva_trazable_atomica(
  p_id_colaborador integer, p_items jsonb, p_id_usuario_despacha uuid,
  p_id_sucursal integer, p_motivo text
)
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public
as $function$
declare
  v_ultimo bigint;
  v_respuesta jsonb;
  v_entrega integer;
  v_item record;
  v_stock bigint;
  v_dotacion bigint;
  v_cantidad_stock bigint;
  v_cantidad_dotacion bigint;
  v_variacion_stock bigint;
  v_variacion_dotacion bigint;
  v_controlada boolean;
begin
  select count(*) = 3 and exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = 'public.conciliacion_registrar_cambio_observado()'::regprocedure
      and p.prosecdef
      and md5(replace(p.prosrc, E'\r\n', E'\n')) = 'a2696ca917aef9ef433353f326b5f404'
  ) into v_controlada
  from pg_catalog.pg_proc p
  where not p.prosecdef
    and (p.oid, md5(replace(p.prosrc, E'\r\n', E'\n'))) in (
      ('public.registrar_entrega_masiva_sin_clasificacion(integer,jsonb,uuid,integer,text)'::regprocedure,
       '46d097b8bce37c164b7e1e04a313d0ee'),
      ('public.registrar_entrega_masiva_atomica(integer,jsonb,uuid,integer)'::regprocedure,
       '94557e54f0967ebf2dfd9228a75cfe02'),
      ('public.validar_colaborador_activo_para_dotacion()'::regprocedure,
       'bf915302218a56998756d241a523788d')
    );
  select coalesce(max(id), 0) into v_ultimo from public.conciliacion_cambio_observado
  where transaccion = txid_current();
  v_respuesta := public.registrar_entrega_masiva_sin_clasificacion(
    p_id_colaborador, p_items, p_id_usuario_despacha, p_id_sucursal, p_motivo
  );
  if v_controlada is distinct from true or v_respuesta ->> 'status' is distinct from 'success' then
    return v_respuesta;
  end if;
  v_entrega := (v_respuesta ->> 'id_entrega')::integer;
  for v_item in
    select d.id_producto, d.talla, sum(d.cantidad)::bigint as cantidad
    from public.detalle_entrega d
    join public.entrega_insumo e on e.id_entrega = d.id_entrega
    where e.id_entrega = v_entrega and e.id_sucursal = p_id_sucursal
      and e.id_colaborador = p_id_colaborador
    group by d.id_producto, d.talla
  loop
    select count(*), min(id), min(variacion)
    into v_cantidad_stock, v_stock, v_variacion_stock
    from public.conciliacion_cambio_observado
    where transaccion = txid_current() and id > v_ultimo
      and id_sucursal = p_id_sucursal and id_producto = v_item.id_producto
      and talla = v_item.talla and componente = 'STOCK' and id_colaborador is null;
    select count(*), min(id), min(variacion)
    into v_cantidad_dotacion, v_dotacion, v_variacion_dotacion
    from public.conciliacion_cambio_observado
    where transaccion = txid_current() and id > v_ultimo
      and id_sucursal = p_id_sucursal and id_producto = v_item.id_producto
      and talla = v_item.talla and componente = 'DOTACION' and id_colaborador = p_id_colaborador;
    if v_cantidad_stock = 1 and v_variacion_stock = -v_item.cantidad
       and v_cantidad_dotacion = 1 and v_variacion_dotacion = v_item.cantidad then
      insert into public.conciliacion_entrega_efecto
        (id_cambio, id_entrega, id_sucursal, id_producto, talla, id_colaborador, componente, cantidad)
      values
        (v_stock, v_entrega, p_id_sucursal, v_item.id_producto, v_item.talla, p_id_colaborador, 'STOCK', v_item.cantidad),
        (v_dotacion, v_entrega, p_id_sucursal, v_item.id_producto, v_item.talla, p_id_colaborador, 'DOTACION', v_item.cantidad);
    end if;
  end loop;
  return v_respuesta;
end;
$function$;
revoke all on function public.registrar_entrega_masiva_trazable_atomica(integer, jsonb, uuid, integer, text)
  from public, anon, authenticated;
grant execute on function public.registrar_entrega_masiva_trazable_atomica(integer, jsonb, uuid, integer, text)
  to service_role;

create view public.conciliacion_efectos_clasificados as
select f.id_cambio, f.id_sucursal, f.id_producto, f.talla,
       null::integer as id_colaborador, 'STOCK'::text as componente,
       f.cantidad as variacion, 'FACTURA'::text as tipo
from public.conciliacion_factura_efecto f
union all
select e.id_cambio, e.id_sucursal, e.id_producto, e.talla,
       case when e.componente = 'DOTACION' then e.id_colaborador else null end,
       e.componente, case when e.componente = 'STOCK' then -e.cantidad else e.cantidad end,
       'ENTREGA'::text
from public.conciliacion_entrega_efecto e;
revoke all on public.conciliacion_efectos_clasificados from public, anon, authenticated, service_role;
grant select on public.conciliacion_efectos_clasificados to service_role;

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
    select m.*, e.cantidad as clasificaciones, e.tipo
    from corte c
    join public.conciliacion_cambio_observado m
      on (m.id_sucursal = c.id_sucursal or m.id_sucursal is null)
     and (m.id_producto = c.id_producto or m.id_producto is null)
     and (m.talla = c.talla or m.talla is null)
     and ((m.transaccion = c.transaccion and m.id > c.ultimo_cambio)
       or (m.transaccion <> c.transaccion
           and not txid_visible_in_snapshot(m.transaccion, c.instantanea_transacciones)))
    cross join lateral (
      select count(*) as cantidad, min(clasificado.tipo) as tipo
      from (
        select x.tipo from public.conciliacion_efectos_clasificados x
        where x.id_cambio = m.id and x.id_sucursal = m.id_sucursal
          and x.id_producto = m.id_producto and x.talla = m.talla
          and x.id_colaborador is not distinct from m.id_colaborador
          and x.componente = m.componente and x.variacion = m.variacion
        union all
        select 'TRASLADO'::text from public.conciliacion_traslado_corte t
        where t.id_conteo = c.id and t.id_cambio = m.id
      ) clasificado
    ) e
  ), dotacion_inicial as (
    select (d ->> 'id_colaborador')::integer as id_colaborador,
           (d ->> 'cantidad')::bigint as cantidad
    from corte c cross join lateral jsonb_array_elements(c.dotacion_contada) d
  ), dotacion_teorica as (
    select id_colaborador, sum(cantidad)::bigint as cantidad
    from (
      select id_colaborador, cantidad from dotacion_inicial
      union all
      select id_colaborador, variacion from cambios where componente = 'DOTACION'
    ) movimientos
    group by id_colaborador
  ), dotacion_sistema as (
    select d.id_colaborador, sum(d.cantidad_en_uso)::bigint as cantidad
    from corte c
    join public.colaborador col on col.id_sucursal = c.id_sucursal
    join public.colaborador_stock_dotacion d on d.id_colaborador = col.id_colaborador
      and d.id_producto = c.id_producto and d.talla = c.talla
    group by d.id_colaborador
  ), diferencias_dotacion as (
    select coalesce(t.id_colaborador, s.id_colaborador) as id_colaborador,
           coalesce(t.cantidad, 0) as teorica, coalesce(s.cantidad, 0) as sistema
    from dotacion_teorica t full join dotacion_sistema s using (id_colaborador)
  )
  select case
    when c.estado <> 'APROBADO' then jsonb_build_object('estado', 'NO_APROBADO')
    when c.id_guardia is null then jsonb_build_object('estado', 'SIN_COBERTURA')
    when c.conteo_guardado <> jsonb_build_object(
      'id_sucursal', c.id_sucursal, 'id_producto', c.id_producto, 'talla', c.talla,
      'instantanea', c.instantanea, 'stock_contado', c.stock_contado,
      'dotacion_contada', c.dotacion_contada
    ) then jsonb_build_object('estado', 'CONTEO_MODIFICADO')
    when exists (select 1 from cambios where clasificaciones <> 1) then
      jsonb_build_object('estado', 'CAMBIOS_NO_CLASIFICADOS')
    when exists (
      select 1 from (
        select sum(variacion) over (order by id rows unbounded preceding) as acumulado
        from cambios where componente = 'STOCK'
      ) movimientos where c.stock_contado::bigint + movimientos.acumulado < 0
    ) or exists (
      select 1 from (
        select id_colaborador, sum(variacion) over (
          partition by id_colaborador order by id rows unbounded preceding
        ) as acumulado
        from cambios where componente = 'DOTACION'
      ) movimientos
      where coalesce((select cantidad from dotacion_inicial d
                      where d.id_colaborador = movimientos.id_colaborador), 0)
            + movimientos.acumulado < 0
    ) then
      jsonb_build_object('estado', 'SALDO_TEORICO_NEGATIVO')
    when exists (select 1 from cambios) then jsonb_build_object(
      'estado', 'MOVIMIENTOS_CLASIFICADOS',
      'stock_inicial', c.stock_contado,
      'dotacion_inicial', c.dotacion_contada,
      'variacion_facturas', (select coalesce(sum(variacion), 0) from cambios where tipo = 'FACTURA'),
      'variacion_entregas', (select coalesce(sum(variacion), 0) from cambios
                             where tipo = 'ENTREGA' and componente = 'STOCK'),
      'stock_teorico', c.stock_contado::bigint + (select coalesce(sum(variacion), 0) from cambios
                                                  where componente = 'STOCK'),
      'stock_sistema', (select coalesce(sum(s.cantidad_disponible), 0) from public.inventario_stock s
                        where s.id_sucursal = c.id_sucursal and s.id_producto = c.id_producto and s.talla = c.talla),
      'diferencia_stock', (select coalesce(sum(s.cantidad_disponible), 0) from public.inventario_stock s
                           where s.id_sucursal = c.id_sucursal and s.id_producto = c.id_producto and s.talla = c.talla)
                           - c.stock_contado::bigint - (select coalesce(sum(variacion), 0) from cambios
                                                       where componente = 'STOCK'),
      'dotacion', (select coalesce(jsonb_agg(jsonb_build_object(
        'id_colaborador', id_colaborador, 'teorica', teorica, 'sistema', sistema,
        'diferencia', sistema - teorica
      ) order by id_colaborador), '[]'::jsonb) from diferencias_dotacion)
    )
    else jsonb_build_object(
      'estado', 'SIN_CAMBIOS', 'stock_inicial', c.stock_contado, 'dotacion_inicial', c.dotacion_contada
    )
  end into v_resultado from corte c;
  if not found then
    raise exception using errcode = 'P0002', message = 'Conteo no encontrado.';
  end if;
  return v_resultado;
end;
$function$;

commit;
