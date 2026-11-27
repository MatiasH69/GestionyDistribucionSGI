-- Registers an incoming invoice, its details, and stock increments
-- in one PostgreSQL transaction. Apply only to the isolated test project first.

create or replace function public.registrar_factura_ingreso_atomica(
  p_correlativo_factura integer,
  p_rut_proveedor text,
  p_nombre_proveedor text,
  p_id_sucursal integer,
  p_id_usuario_registra uuid,
  p_items jsonb
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_item record;
  v_factura_id integer;
  v_stock_count integer;
  v_stock_id integer;
begin
  if p_correlativo_factura is null or p_correlativo_factura <= 0
     or p_id_sucursal is null
     or p_id_usuario_registra is null
     or p_rut_proveedor is null or btrim(p_rut_proveedor) = ''
     or p_nombre_proveedor is null or btrim(p_nombre_proveedor) = '' then
    raise exception using errcode = 'P0001', message = 'Completa todos los datos obligatorios de la factura.';
  end if;

  if jsonb_typeof(p_items) is distinct from 'array' then
    raise exception using errcode = 'P0001', message = 'Los ítems de la factura deben ser una lista.';
  end if;

  if jsonb_array_length(p_items) = 0 then
    raise exception using errcode = 'P0001', message = 'La factura debe incluir al menos una prenda.';
  end if;

  if exists (
    select 1
    from jsonb_array_elements(p_items) as entry(value)
    where jsonb_typeof(entry.value) is distinct from 'object'
  ) then
    raise exception using errcode = 'P0001', message = 'Cada ítem de la factura debe tener datos válidos.';
  end if;

  if exists (
    select 1
    from jsonb_to_recordset(p_items) as item(id_producto integer, talla text, cantidad integer)
    where item.id_producto is null
       or item.id_producto <= 0
       or item.talla is null
       or btrim(item.talla) = ''
       or item.cantidad is null
       or item.cantidad <= 0
  ) then
    raise exception using errcode = 'P0001', message = 'Cada ítem debe tener producto, talla y cantidad positiva.';
  end if;

  if not exists (
    select 1
    from public.sucursal_usuaria as account
    where account.id_usuario = p_id_usuario_registra
      and account.estado
      and (account.id_suc = p_id_sucursal or account.rol = 'admin')
  ) then
    raise exception using errcode = 'P0001', message = 'El usuario no tiene acceso a esta sucursal.';
  end if;

  perform pg_advisory_xact_lock(
    pg_catalog.hashtextextended(pg_catalog.format('factura:%s', p_correlativo_factura), 0)
  );

  if exists (
    select 1
    from public.factura_ingreso as invoice
    where invoice.correlativo_factura = p_correlativo_factura
  ) then
    raise exception using errcode = 'P0001', message = 'El correlativo de factura ya existe.';
  end if;

  for v_item in
    select item.id_producto, item.talla
    from jsonb_to_recordset(p_items) as item(id_producto integer, talla text, cantidad integer)
    group by item.id_producto, item.talla
    order by item.id_producto, item.talla
  loop
    if not exists (
      select 1
      from public.producto_catalogo as product
      where product.id_producto = v_item.id_producto
    ) then
      raise exception using
        errcode = 'P0001',
        message = pg_catalog.format('No existe el producto ID %s.', v_item.id_producto);
    end if;

    perform pg_advisory_xact_lock(
      pg_catalog.hashtextextended(
        pg_catalog.format('stock:%s:%s:%s', p_id_sucursal, v_item.id_producto, v_item.talla),
        0
      )
    );

    select count(*) into v_stock_count
    from public.inventario_stock as stock
    where stock.id_sucursal = p_id_sucursal
      and stock.id_producto = v_item.id_producto
      and stock.talla = v_item.talla;

    if v_stock_count > 1 then
      raise exception using
        errcode = 'P0001',
        message = pg_catalog.format('Hay registros de stock duplicados para producto ID %s talla %s.', v_item.id_producto, v_item.talla);
    elsif v_stock_count = 1 then
      perform 1
      from public.inventario_stock as stock
      where stock.id_sucursal = p_id_sucursal
        and stock.id_producto = v_item.id_producto
        and stock.talla = v_item.talla
      for update;
    end if;
  end loop;

  insert into public.factura_ingreso (
    correlativo_factura,
    rut_proveedor,
    nombre_proveedor,
    id_sucursal,
    id_usuario_registra
  )
  values (
    p_correlativo_factura,
    btrim(p_rut_proveedor),
    btrim(p_nombre_proveedor),
    p_id_sucursal,
    p_id_usuario_registra
  )
  returning id_factura into v_factura_id;

  insert into public.detalle_factura (id_factura, id_producto, talla, cantidad)
  select v_factura_id, item.id_producto, item.talla, item.cantidad
  from jsonb_to_recordset(p_items) as item(id_producto integer, talla text, cantidad integer);

  for v_item in
    select item.id_producto, item.talla, sum(item.cantidad)::integer as cantidad
    from jsonb_to_recordset(p_items) as item(id_producto integer, talla text, cantidad integer)
    group by item.id_producto, item.talla
    order by item.id_producto, item.talla
  loop
    update public.inventario_stock as stock
    set cantidad_disponible = stock.cantidad_disponible + v_item.cantidad
    where stock.id_sucursal = p_id_sucursal
      and stock.id_producto = v_item.id_producto
      and stock.talla = v_item.talla
    returning stock.id_stock into v_stock_id;

    if not found then
      insert into public.inventario_stock (
        id_sucursal,
        id_producto,
        talla,
        cantidad_disponible,
        cantidad_merma
      )
      values (
        p_id_sucursal,
        v_item.id_producto,
        v_item.talla,
        v_item.cantidad,
        0
      );
    end if;
  end loop;

  return pg_catalog.jsonb_build_object('status', 'success', 'id_factura', v_factura_id);
end;
$function$;

revoke all on function public.registrar_factura_ingreso_atomica(integer, text, text, integer, uuid, jsonb) from public;
revoke all on function public.registrar_factura_ingreso_atomica(integer, text, text, integer, uuid, jsonb) from anon, authenticated;
grant execute on function public.registrar_factura_ingreso_atomica(integer, text, text, integer, uuid, jsonb) to service_role;
