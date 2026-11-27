-- Processes a stock write-off or employee-uniform return in one transaction.
-- Apply only to the isolated test project first.

create or replace function public.registrar_stock_out_atomico(
  p_origen text,
  p_id_colaborador integer,
  p_id_usuario uuid,
  p_id_producto integer,
  p_talla text,
  p_cantidad integer,
  p_id_sucursal integer,
  p_tipo_salida text
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_stock_count integer;
  v_stock_id integer;
  v_stock_available integer;
  v_allocation_count integer;
  v_allocation_id integer;
  v_allocation_quantity integer;
begin
  if p_origen is null or p_origen not in ('inventario', 'dotacion')
     or p_tipo_salida is null
     or p_id_usuario is null
     or p_id_producto is null or p_id_producto <= 0
     or p_talla is null or btrim(p_talla) = ''
     or p_cantidad is null or p_cantidad <= 0
     or p_id_sucursal is null or p_id_sucursal <= 0 then
    raise exception using errcode = 'P0001', message = 'Los datos de salida de stock no son válidos.';
  end if;

  if (p_origen = 'inventario' and p_tipo_salida not in ('Merma por desgaste', 'Extravio'))
     or (p_origen = 'dotacion' and (
       p_tipo_salida not in ('Devolucion conforme a Stock', 'Renuncia sin devolucion')
       or p_id_colaborador is null
       or p_id_colaborador <= 0
     )) then
    raise exception using errcode = 'P0001', message = 'El motivo no corresponde al origen de la salida.';
  end if;

  if not exists (
    select 1
    from public.sucursal_usuaria as account
    where account.id_usuario = p_id_usuario
      and account.estado
      and (account.id_suc = p_id_sucursal or account.rol = 'admin')
  ) then
    raise exception using errcode = 'P0001', message = 'El usuario no tiene acceso a esta sucursal.';
  end if;

  if p_origen = 'dotacion' and not exists (
    select 1
    from public.colaborador as employee
    where employee.id_colaborador = p_id_colaborador
      and employee.id_sucursal = p_id_sucursal
  ) then
    raise exception using errcode = 'P0001', message = 'El colaborador no pertenece a esta sucursal.';
  end if;

  perform pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      pg_catalog.format('stock:%s:%s:%s', p_id_sucursal, p_id_producto, p_talla),
      0
    )
  );

  select count(*) into v_stock_count
  from public.inventario_stock as stock
  where stock.id_sucursal = p_id_sucursal
    and stock.id_producto = p_id_producto
    and stock.talla = p_talla;

  if v_stock_count > 1 then
    raise exception using
      errcode = 'P0001',
      message = pg_catalog.format('Hay registros de stock duplicados para producto ID %s talla %s.', p_id_producto, p_talla);
  elsif v_stock_count = 1 then
    select stock.id_stock, stock.cantidad_disponible
    into v_stock_id, v_stock_available
    from public.inventario_stock as stock
    where stock.id_sucursal = p_id_sucursal
      and stock.id_producto = p_id_producto
      and stock.talla = p_talla
    for update;
  end if;

  if p_origen = 'inventario' then
    if v_stock_count = 0 or v_stock_available < p_cantidad then
      raise exception using errcode = 'P0001', message = 'Stock insuficiente en inventario físico.';
    end if;

    update public.inventario_stock as stock
    set cantidad_disponible = stock.cantidad_disponible - p_cantidad,
        cantidad_merma = stock.cantidad_merma + p_cantidad
    where stock.id_stock = v_stock_id
      and stock.cantidad_disponible >= p_cantidad;

    if not found then
      raise exception using errcode = 'P0001', message = 'Stock insuficiente en inventario físico.';
    end if;

    insert into public.salida_stock (
      id_sucursal_origen,
      tipo_salida,
      id_producto,
      talla,
      cantidad
    )
    values (
      p_id_sucursal,
      p_tipo_salida,
      p_id_producto,
      p_talla,
      p_cantidad
    );
  else
    select count(*) into v_allocation_count
    from public.colaborador_stock_dotacion as allocation
    where allocation.id_colaborador = p_id_colaborador
      and allocation.id_producto = p_id_producto
      and allocation.talla = p_talla;

    if v_allocation_count = 0 then
      raise exception using errcode = 'P0001', message = 'El colaborador no tiene esa prenda en su dotación.';
    elsif v_allocation_count > 1 then
      raise exception using
        errcode = 'P0001',
        message = pg_catalog.format('Hay registros de dotación duplicados para producto ID %s talla %s.', p_id_producto, p_talla);
    end if;

    select allocation.id_colaborador_stock, allocation.cantidad_en_uso
    into v_allocation_id, v_allocation_quantity
    from public.colaborador_stock_dotacion as allocation
    where allocation.id_colaborador = p_id_colaborador
      and allocation.id_producto = p_id_producto
      and allocation.talla = p_talla
    for update;

    if v_allocation_quantity < p_cantidad then
      raise exception using errcode = 'P0001', message = 'El colaborador no tiene esa cantidad en uso.';
    end if;

    update public.colaborador_stock_dotacion as allocation
    set cantidad_en_uso = allocation.cantidad_en_uso - p_cantidad,
        fecha_actualizacion = pg_catalog.now()
    where allocation.id_colaborador_stock = v_allocation_id
      and allocation.cantidad_en_uso >= p_cantidad;

    if not found then
      raise exception using errcode = 'P0001', message = 'El colaborador no tiene esa cantidad en uso.';
    end if;

    if p_tipo_salida = 'Devolucion conforme a Stock' then
      if v_stock_count = 1 then
        update public.inventario_stock as stock
        set cantidad_disponible = stock.cantidad_disponible + p_cantidad
        where stock.id_stock = v_stock_id;
      else
        insert into public.inventario_stock (
          id_sucursal,
          id_producto,
          talla,
          cantidad_disponible,
          cantidad_merma
        )
        values (
          p_id_sucursal,
          p_id_producto,
          p_talla,
          p_cantidad,
          0
        );
      end if;
    else
      if v_stock_count = 1 then
        update public.inventario_stock as stock
        set cantidad_merma = stock.cantidad_merma + p_cantidad
        where stock.id_stock = v_stock_id;
      else
        insert into public.inventario_stock (
          id_sucursal,
          id_producto,
          talla,
          cantidad_disponible,
          cantidad_merma
        )
        values (
          p_id_sucursal,
          p_id_producto,
          p_talla,
          0,
          p_cantidad
        );
      end if;

      insert into public.salida_stock (
        id_sucursal_origen,
        tipo_salida,
        id_producto,
        talla,
        cantidad
      )
      values (
        p_id_sucursal,
        p_tipo_salida,
        p_id_producto,
        p_talla,
        p_cantidad
      );
    end if;
  end if;

  return pg_catalog.jsonb_build_object('status', 'success');
end;
$function$;

revoke all on function public.registrar_stock_out_atomico(text, integer, uuid, integer, text, integer, integer, text) from public;
revoke all on function public.registrar_stock_out_atomico(text, integer, uuid, integer, text, integer, integer, text) from anon, authenticated;
grant execute on function public.registrar_stock_out_atomico(text, integer, uuid, integer, text, integer, integer, text) to service_role;
