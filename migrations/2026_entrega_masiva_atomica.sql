-- Registers a whole uniform delivery in one PostgreSQL transaction.
-- Apply only after confirming the target Supabase project and schema.

create or replace function public.registrar_entrega_masiva_atomica(
  p_id_colaborador integer,
  p_items jsonb,
  p_id_usuario_despacha uuid,
  p_id_sucursal integer
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_item record;
  v_stock_id integer;
  v_stock_count integer;
  v_stock_available integer;
  v_dotacion_count integer;
  v_id_entrega integer;
begin
  if p_id_colaborador is null or p_id_usuario_despacha is null or p_id_sucursal is null then
    raise exception using errcode = 'P0001', message = 'Faltan datos obligatorios para registrar la entrega.';
  end if;

  if jsonb_typeof(p_items) is distinct from 'array' then
    raise exception using errcode = 'P0001', message = 'La lista de prendas debe ser un arreglo.';
  end if;

  if jsonb_array_length(p_items) = 0 then
    raise exception using errcode = 'P0001', message = 'La lista de prendas no puede estar vacía.';
  end if;

  if exists (
    select 1
    from jsonb_array_elements(p_items) as entry(value)
    where jsonb_typeof(entry.value) is distinct from 'object'
  ) then
    raise exception using errcode = 'P0001', message = 'Cada prenda debe tener datos válidos.';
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
    raise exception using errcode = 'P0001', message = 'Cada prenda debe tener producto, talla y cantidad positiva.';
  end if;

  if not exists (
    select 1
    from public.sucursal_usuaria as account
    where account.id_usuario = p_id_usuario_despacha
      and account.estado
      and (account.id_suc = p_id_sucursal or account.rol = 'admin')
  ) then
    raise exception using errcode = 'P0001', message = 'El usuario no tiene acceso a esta sucursal.';
  end if;

  if not exists (
    select 1
    from public.colaborador as employee
    where employee.id_colaborador = p_id_colaborador
      and employee.id_sucursal = p_id_sucursal
  ) then
    raise exception using errcode = 'P0001', message = 'El colaborador no pertenece a esta sucursal.';
  end if;

  for v_item in
    select item.id_producto, item.talla, sum(item.cantidad)::integer as cantidad
    from jsonb_to_recordset(p_items) as item(id_producto integer, talla text, cantidad integer)
    group by item.id_producto, item.talla
    order by item.id_producto, item.talla
  loop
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

    if v_stock_count = 0 then
      raise exception using
        errcode = 'P0001',
        message = pg_catalog.format('Stock insuficiente para producto ID %s talla %s.', v_item.id_producto, v_item.talla);
    elsif v_stock_count > 1 then
      raise exception using
        errcode = 'P0001',
        message = pg_catalog.format('Hay registros de stock duplicados para producto ID %s talla %s.', v_item.id_producto, v_item.talla);
    end if;

    select stock.id_stock, stock.cantidad_disponible
    into v_stock_id, v_stock_available
    from public.inventario_stock as stock
    where stock.id_sucursal = p_id_sucursal
      and stock.id_producto = v_item.id_producto
      and stock.talla = v_item.talla
    for update;

    if v_stock_available < v_item.cantidad then
      raise exception using
        errcode = 'P0001',
        message = pg_catalog.format('Stock insuficiente para producto ID %s talla %s.', v_item.id_producto, v_item.talla);
    end if;

    select count(*) into v_dotacion_count
    from public.colaborador_stock_dotacion as allocation
    where allocation.id_colaborador = p_id_colaborador
      and allocation.id_producto = v_item.id_producto
      and allocation.talla = v_item.talla;

    if v_dotacion_count > 1 then
      raise exception using
        errcode = 'P0001',
        message = pg_catalog.format('Hay registros de dotación duplicados para producto ID %s talla %s.', v_item.id_producto, v_item.talla);
    elsif v_dotacion_count = 1 then
      perform 1
      from public.colaborador_stock_dotacion as allocation
      where allocation.id_colaborador = p_id_colaborador
        and allocation.id_producto = v_item.id_producto
        and allocation.talla = v_item.talla
      for update;
    end if;
  end loop;

  insert into public.entrega_insumo (
    id_colaborador,
    id_sucursal,
    id_usuario_despacha,
    firma_digital_url
  )
  values (
    p_id_colaborador,
    p_id_sucursal,
    p_id_usuario_despacha,
    'N/A'
  )
  returning id_entrega into v_id_entrega;

  for v_item in
    select item.id_producto, item.talla, sum(item.cantidad)::integer as cantidad
    from jsonb_to_recordset(p_items) as item(id_producto integer, talla text, cantidad integer)
    group by item.id_producto, item.talla
    order by item.id_producto, item.talla
  loop
    update public.inventario_stock as stock
    set cantidad_disponible = stock.cantidad_disponible - v_item.cantidad
    where stock.id_sucursal = p_id_sucursal
      and stock.id_producto = v_item.id_producto
      and stock.talla = v_item.talla
      and stock.cantidad_disponible >= v_item.cantidad
    returning stock.id_stock into v_stock_id;

    if not found then
      raise exception using
        errcode = 'P0001',
        message = pg_catalog.format('Stock insuficiente para producto ID %s talla %s.', v_item.id_producto, v_item.talla);
    end if;

    insert into public.detalle_entrega (id_entrega, id_producto, talla, cantidad)
    values (v_id_entrega, v_item.id_producto, v_item.talla, v_item.cantidad);

    select count(*) into v_dotacion_count
    from public.colaborador_stock_dotacion as allocation
    where allocation.id_colaborador = p_id_colaborador
      and allocation.id_producto = v_item.id_producto
      and allocation.talla = v_item.talla;

    if v_dotacion_count = 1 then
      update public.colaborador_stock_dotacion as allocation
      set cantidad_en_uso = allocation.cantidad_en_uso + v_item.cantidad,
          fecha_actualizacion = pg_catalog.now()
      where allocation.id_colaborador = p_id_colaborador
        and allocation.id_producto = v_item.id_producto
        and allocation.talla = v_item.talla;
    elsif v_dotacion_count = 0 then
      insert into public.colaborador_stock_dotacion (
        id_colaborador,
        id_producto,
        talla,
        cantidad_en_uso
      )
      values (
        p_id_colaborador,
        v_item.id_producto,
        v_item.talla,
        v_item.cantidad
      );
    else
      raise exception using
        errcode = 'P0001',
        message = pg_catalog.format('Hay registros de dotación duplicados para producto ID %s talla %s.', v_item.id_producto, v_item.talla);
    end if;
  end loop;

  return pg_catalog.jsonb_build_object('status', 'success', 'id_entrega', v_id_entrega);
end;
$function$;

revoke all on function public.registrar_entrega_masiva_atomica(integer, jsonb, uuid, integer) from public;
revoke all on function public.registrar_entrega_masiva_atomica(integer, jsonb, uuid, integer) from anon, authenticated;
grant execute on function public.registrar_entrega_masiva_atomica(integer, jsonb, uuid, integer) to service_role;
