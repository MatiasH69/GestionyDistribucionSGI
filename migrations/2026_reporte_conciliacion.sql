-- Aplicar únicamente en Testeo después de las migraciones de movimientos y ajustes.
-- El reporte no calcula un saldo teórico: no existe una base inicial validada.

create function public.reporte_conciliacion_inventario(
  p_id_sucursal integer,
  p_offset integer,
  p_limit integer
)
returns table (
  id_sucursal integer,
  nombre_sucursal text,
  id_producto integer,
  nombre_producto text,
  talla text,
  stock_disponible bigint,
  registros_stock bigint,
  dotacion_en_uso bigint,
  movimientos jsonb
)
language sql
stable
security invoker
set search_path = pg_catalog, public
as $function$
with stock as (
  select s.id_sucursal, s.id_producto, s.talla::text as talla,
         sum(s.cantidad_disponible)::bigint as cantidad, count(*) as registros
  from public.inventario_stock s
  where p_id_sucursal is null or s.id_sucursal = p_id_sucursal
  group by s.id_sucursal, s.id_producto, s.talla
),
dotacion as (
  select c.id_sucursal, d.id_producto, d.talla::text as talla,
         sum(d.cantidad_en_uso)::bigint as cantidad
  from public.colaborador_stock_dotacion d
  join public.colaborador c on c.id_colaborador = d.id_colaborador
  where p_id_sucursal is null or c.id_sucursal = p_id_sucursal
  group by c.id_sucursal, d.id_producto, d.talla
),
eventos as (
  select f.id_sucursal, d.id_producto, d.talla::text as talla,
         'Facturas registradas'::text as tipo, d.cantidad::bigint as cantidad
  from public.detalle_factura d
  join public.factura_ingreso f on f.id_factura = d.id_factura
  union all
  select a.id_sucursal, r.id_producto, r.talla::text,
         'Anulaciones aplicadas', r.cantidad_revertida::bigint
  from public.anulacion_factura_detalle_revision r
  join public.anulacion_factura_solicitud a on a.id_solicitud = r.id_solicitud
  union all
  select e.id_sucursal, d.id_producto, d.talla::text,
         'Entregas registradas', d.cantidad::bigint
  from public.detalle_entrega d
  join public.entrega_insumo e on e.id_entrega = d.id_entrega
  union all
  select s.id_sucursal_origen, s.id_producto, s.talla::text,
         'Salidas: ' || s.tipo_salida, s.cantidad::bigint
  from public.salida_stock s
  union all
  select t.id_sucursal_origen::integer, t.id_producto::integer, t.talla::text,
         'Transferencias aprobadas: origen', t.cantidad::bigint
  from public.transferencia_stock_solicitud t where t.estado = 'APROBADA'
  union all
  select t.id_sucursal_destino::integer, t.id_producto::integer, t.talla::text,
         'Transferencias aprobadas: destino', t.cantidad::bigint
  from public.transferencia_stock_solicitud t where t.estado = 'APROBADA'
  union all
  select l.id_sucursal_origen::integer, d.id_producto, d.talla::text,
         'Lotes enviados', d.cantidad::bigint
  from public.transferencia_lote_detalle d
  join public.transferencia_lote l on l.id_lote = d.id_lote
  union all
  select l.id_sucursal_destino::integer, d.id_producto, d.talla::text,
         'Lotes recibidos', d.cantidad::bigint
  from public.transferencia_lote_detalle d
  join public.transferencia_lote l on l.id_lote = d.id_lote
  where l.estado = 'RECIBIDO'
  union all
  select l.id_sucursal_origen::integer, d.id_producto, d.talla::text,
         'Lotes rechazados y devueltos', d.cantidad::bigint
  from public.transferencia_lote_detalle d
  join public.transferencia_lote l on l.id_lote = d.id_lote
  where l.estado = 'RECHAZADO'
  union all
  select a.id_sucursal, s.id_producto, s.talla::text,
         'Ajustes aprobados (variación)', a.cantidad_contada::bigint - a.cantidad_sistema::bigint
  from public.solicitud_ajuste_inventario a
  join public.inventario_stock s on s.id_stock = a.id_stock
  where a.estado = 'APROBADA'
),
movimientos_por_tipo as (
  select e.id_sucursal, e.id_producto, e.talla, e.tipo, sum(e.cantidad)::bigint as cantidad
  from eventos e
  where p_id_sucursal is null or e.id_sucursal = p_id_sucursal
  group by e.id_sucursal, e.id_producto, e.talla, e.tipo
),
movimientos as (
  select m.id_sucursal, m.id_producto, m.talla,
         jsonb_object_agg(m.tipo, m.cantidad order by m.tipo) as detalle
  from movimientos_por_tipo m
  group by m.id_sucursal, m.id_producto, m.talla
),
claves as (
  select s.id_sucursal, s.id_producto, s.talla from stock s
  union
  select d.id_sucursal, d.id_producto, d.talla from dotacion d
  union
  select m.id_sucursal, m.id_producto, m.talla from movimientos m
)
select k.id_sucursal, suc.nombre_suc::text, k.id_producto, p.nombre_item::text, k.talla,
       coalesce(s.cantidad, 0), coalesce(s.registros, 0), coalesce(d.cantidad, 0),
       coalesce(m.detalle, '{}'::jsonb)
from claves k
join public.sucursal_usuaria suc on suc.id_suc = k.id_sucursal
join public.producto_catalogo p on p.id_producto = k.id_producto
left join stock s on (s.id_sucursal, s.id_producto, s.talla) = (k.id_sucursal, k.id_producto, k.talla)
left join dotacion d on (d.id_sucursal, d.id_producto, d.talla) = (k.id_sucursal, k.id_producto, k.talla)
left join movimientos m on (m.id_sucursal, m.id_producto, m.talla) = (k.id_sucursal, k.id_producto, k.talla)
order by k.id_sucursal, k.id_producto, k.talla
offset p_offset limit p_limit;
$function$;

revoke all on function public.reporte_conciliacion_inventario(integer, integer, integer)
  from public, anon, authenticated;
grant execute on function public.reporte_conciliacion_inventario(integer, integer, integer)
  to service_role;
