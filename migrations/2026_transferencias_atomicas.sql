-- Keeps transfer request resolution, batch creation, and batch resolution
-- atomic with their inventory, employee, and movement-history changes.
-- Apply only to the isolated test project first.

create or replace function public.crear_solicitud_transferencia_stock_atomica(
  p_id_sucursal_origen integer,
  p_id_sucursal_destino integer,
  p_id_producto integer,
  p_talla text,
  p_cantidad integer,
  p_motivo text,
  p_id_usuario uuid
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_stock_count integer;
  v_stock_id integer;
  v_disponible integer;
  v_id_solicitud bigint;
begin
  if p_id_sucursal_origen is null or p_id_sucursal_destino is null
     or p_id_sucursal_origen = p_id_sucursal_destino
     or p_id_producto is null or p_id_producto <= 0
     or p_cantidad is null or p_cantidad <= 0
     or p_talla is null or pg_catalog.btrim(p_talla) = ''
     or p_id_usuario is null then
    raise exception using errcode = 'P0001', message = 'Datos inválidos para solicitar la transferencia de stock.';
  end if;

  if not exists (
    select 1
    from public.sucursal_usuaria as account
    where account.id_usuario = p_id_usuario
      and account.estado
      and (account.id_suc = p_id_sucursal_origen or account.rol = 'admin')
  ) then
    raise exception using errcode = 'P0001', message = 'El usuario no tiene acceso a la sucursal de origen.';
  end if;

  if not exists (
    select 1 from public.sucursal_usuaria
    where id_suc = p_id_sucursal_destino and estado
  ) then
    raise exception using errcode = 'P0001', message = 'La sucursal de destino no existe o está deshabilitada.';
  end if;

  if not exists (
    select 1 from public.sucursal_usuaria
    where id_suc = p_id_sucursal_origen and estado
  ) then
    raise exception using errcode = 'P0001', message = 'La sucursal de origen no existe o está deshabilitada.';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      pg_catalog.format('stock:%s:%s:%s', p_id_sucursal_origen, p_id_producto, p_talla),
      0
    )
  );

  select count(*)
  into v_stock_count
  from public.inventario_stock as stock
  where stock.id_sucursal = p_id_sucursal_origen
    and stock.id_producto = p_id_producto
    and stock.talla = p_talla;

  if v_stock_count = 0 then
    raise exception using errcode = 'P0001', message = 'No existe stock en origen para el producto y talla solicitados.';
  elsif v_stock_count > 1 then
    raise exception using errcode = 'P0001', message = 'Hay registros de stock duplicados en la sucursal de origen.';
  end if;

  select stock.id_stock, stock.cantidad_disponible
  into v_stock_id, v_disponible
  from public.inventario_stock as stock
  where stock.id_sucursal = p_id_sucursal_origen
    and stock.id_producto = p_id_producto
    and stock.talla = p_talla
  for update;

  if v_disponible < p_cantidad then
    raise exception using errcode = 'P0001', message = 'Stock insuficiente en origen para transferir.';
  end if;

  insert into public.transferencia_stock_solicitud (
    id_sucursal_origen, id_sucursal_destino, id_producto, talla, cantidad,
    motivo, id_usuario_solicita, estado
  )
  values (
    p_id_sucursal_origen, p_id_sucursal_destino, p_id_producto, p_talla, p_cantidad,
    p_motivo, p_id_usuario, 'PENDIENTE'
  )
  returning id_solicitud into v_id_solicitud;

  return pg_catalog.jsonb_build_object('status', 'success', 'id_solicitud', v_id_solicitud);
end;
$function$;

create or replace function public.crear_solicitud_transferencia_colaborador_atomica(
  p_id_colaborador integer,
  p_id_sucursal_origen integer,
  p_id_sucursal_destino integer,
  p_motivo text,
  p_id_usuario uuid
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_id_sucursal integer;
  v_activo boolean;
  v_id_solicitud bigint;
begin
  if p_id_colaborador is null or p_id_colaborador <= 0
     or p_id_sucursal_origen is null or p_id_sucursal_destino is null
     or p_id_sucursal_origen = p_id_sucursal_destino
     or p_id_usuario is null then
    raise exception using errcode = 'P0001', message = 'Datos inválidos para solicitar la transferencia del colaborador.';
  end if;

  if not exists (
    select 1
    from public.sucursal_usuaria as account
    where account.id_usuario = p_id_usuario
      and account.estado
      and (account.id_suc = p_id_sucursal_origen or account.rol = 'admin')
  ) then
    raise exception using errcode = 'P0001', message = 'El usuario no tiene acceso a la sucursal de origen.';
  end if;

  if not exists (
    select 1 from public.sucursal_usuaria
    where id_suc = p_id_sucursal_destino and estado
  ) then
    raise exception using errcode = 'P0001', message = 'La sucursal de destino no existe o está deshabilitada.';
  end if;

  if not exists (
    select 1 from public.sucursal_usuaria
    where id_suc = p_id_sucursal_origen and estado
  ) then
    raise exception using errcode = 'P0001', message = 'La sucursal de origen no existe o está deshabilitada.';
  end if;

  select employee.id_sucursal, employee.activo
  into v_id_sucursal, v_activo
  from public.colaborador as employee
  where employee.id_colaborador = p_id_colaborador
  for no key update;

  if not found or not coalesce(v_activo, false) then
    raise exception using errcode = 'P0001', message = 'El colaborador no existe o está desvinculado.';
  end if;

  if v_id_sucursal <> p_id_sucursal_origen then
    raise exception using errcode = 'P0001', message = 'El colaborador ya no pertenece a la sucursal de origen.';
  end if;

  insert into public.transferencia_colaborador_solicitud (
    id_colaborador, id_sucursal_origen, id_sucursal_destino,
    motivo, id_usuario_solicita, estado
  )
  values (
    p_id_colaborador, p_id_sucursal_origen, p_id_sucursal_destino,
    p_motivo, p_id_usuario, 'PENDIENTE'
  )
  returning id_solicitud into v_id_solicitud;

  return pg_catalog.jsonb_build_object('status', 'success', 'id_solicitud', v_id_solicitud);
end;
$function$;

create or replace function public.resolver_transferencia_atomica(
  p_tipo text,
  p_id_solicitud bigint,
  p_estado text,
  p_observacion_resolucion text,
  p_id_usuario uuid
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_stock_request public.transferencia_stock_solicitud%rowtype;
  v_employee_request public.transferencia_colaborador_solicitud%rowtype;
  v_employee_branch integer;
  v_employee_active boolean;
  v_stock_count integer;
  v_stock_id integer;
  v_available integer;
  v_destination_count integer;
  v_destination_stock_id integer;
  v_branch integer;
begin
  if p_tipo is null or p_tipo not in ('stock', 'colaborador')
     or p_id_solicitud is null or p_id_solicitud <= 0
     or p_estado is null or p_estado not in ('APROBADA', 'RECHAZADA')
     or p_id_usuario is null then
    raise exception using errcode = 'P0001', message = 'Tipo, solicitud o resolución inválidos.';
  end if;

  if not exists (
    select 1 from public.sucursal_usuaria as account
    where account.id_usuario = p_id_usuario
      and account.estado
      and account.rol = 'admin'
  ) then
    raise exception using errcode = 'P0001', message = 'Solo un administrador activo puede resolver transferencias.';
  end if;

  if p_tipo = 'stock' then
    select * into v_stock_request
    from public.transferencia_stock_solicitud
    where id_solicitud = p_id_solicitud
    for update;

    if not found then
      raise exception using errcode = 'P0001', message = 'Solicitud de transferencia de stock no encontrada.';
    end if;
    if v_stock_request.estado <> 'PENDIENTE' then
      raise exception using errcode = 'P0001', message = 'La solicitud ya fue resuelta anteriormente.';
    end if;

    if p_estado = 'APROBADA' then
      if v_stock_request.id_sucursal_origen = v_stock_request.id_sucursal_destino then
        raise exception using errcode = 'P0001', message = 'El origen y destino de la transferencia deben ser distintos.';
      end if;

      for v_branch in
        select distinct branch_id
        from pg_catalog.unnest(array[
          v_stock_request.id_sucursal_origen::integer,
          v_stock_request.id_sucursal_destino::integer
        ]) as branches(branch_id)
        order by branch_id
      loop
        perform pg_catalog.pg_advisory_xact_lock(
          pg_catalog.hashtextextended(
            pg_catalog.format('stock:%s:%s:%s', v_branch, v_stock_request.id_producto, v_stock_request.talla),
            0
          )
        );
      end loop;

      select count(*) into v_stock_count
      from public.inventario_stock as stock
      where stock.id_sucursal = v_stock_request.id_sucursal_origen
        and stock.id_producto = v_stock_request.id_producto
        and stock.talla = v_stock_request.talla;

      if v_stock_count = 0 then
        raise exception using errcode = 'P0001', message = 'No existe stock en origen para completar la transferencia.';
      elsif v_stock_count > 1 then
        raise exception using errcode = 'P0001', message = 'Hay registros de stock duplicados en origen.';
      end if;

      select stock.id_stock, stock.cantidad_disponible
      into v_stock_id, v_available
      from public.inventario_stock as stock
      where stock.id_sucursal = v_stock_request.id_sucursal_origen
        and stock.id_producto = v_stock_request.id_producto
        and stock.talla = v_stock_request.talla
      for update;

      if v_available < v_stock_request.cantidad then
        raise exception using errcode = 'P0001', message = 'Stock insuficiente en origen para aprobar la transferencia.';
      end if;

      select count(*) into v_destination_count
      from public.inventario_stock as stock
      where stock.id_sucursal = v_stock_request.id_sucursal_destino
        and stock.id_producto = v_stock_request.id_producto
        and stock.talla = v_stock_request.talla;

      if v_destination_count > 1 then
        raise exception using errcode = 'P0001', message = 'Hay registros de stock duplicados en destino.';
      end if;

      update public.inventario_stock
      set cantidad_disponible = cantidad_disponible - v_stock_request.cantidad
      where id_stock = v_stock_id;

      if v_destination_count = 1 then
        select stock.id_stock into v_destination_stock_id
        from public.inventario_stock as stock
        where stock.id_sucursal = v_stock_request.id_sucursal_destino
          and stock.id_producto = v_stock_request.id_producto
          and stock.talla = v_stock_request.talla
        for update;

        update public.inventario_stock
        set cantidad_disponible = cantidad_disponible + v_stock_request.cantidad
        where id_stock = v_destination_stock_id;
      else
        insert into public.inventario_stock (
          id_sucursal, id_producto, talla, cantidad_disponible
        )
        values (
          v_stock_request.id_sucursal_destino,
          v_stock_request.id_producto,
          v_stock_request.talla,
          v_stock_request.cantidad
        );
      end if;

      insert into public.transferencia_producto (
        id_producto, id_sucursal_origen, id_sucursal_destino, cantidad
      )
      values (
        v_stock_request.id_producto,
        v_stock_request.id_sucursal_origen,
        v_stock_request.id_sucursal_destino,
        v_stock_request.cantidad
      );
    end if;

    update public.transferencia_stock_solicitud
    set estado = p_estado,
        observacion_resolucion = p_observacion_resolucion,
        id_usuario_resuelve = p_id_usuario,
        fecha_resolucion = pg_catalog.now()
    where id_solicitud = p_id_solicitud;
  else
    select * into v_employee_request
    from public.transferencia_colaborador_solicitud
    where id_solicitud = p_id_solicitud
    for update;

    if not found then
      raise exception using errcode = 'P0001', message = 'Solicitud de transferencia de colaborador no encontrada.';
    end if;
    if v_employee_request.estado <> 'PENDIENTE' then
      raise exception using errcode = 'P0001', message = 'La solicitud ya fue resuelta anteriormente.';
    end if;

    if p_estado = 'APROBADA' then
      if v_employee_request.id_sucursal_origen = v_employee_request.id_sucursal_destino then
        raise exception using errcode = 'P0001', message = 'El origen y destino de la transferencia deben ser distintos.';
      end if;

      select employee.id_sucursal, employee.activo
      into v_employee_branch, v_employee_active
      from public.colaborador as employee
      where employee.id_colaborador = v_employee_request.id_colaborador
      for no key update;

      if not found or not coalesce(v_employee_active, false) then
        raise exception using errcode = 'P0001', message = 'El colaborador no existe o está desvinculado.';
      end if;
      if v_employee_branch <> v_employee_request.id_sucursal_origen then
        raise exception using errcode = 'P0001', message = 'El colaborador ya no pertenece a la sucursal de origen.';
      end if;

      update public.colaborador
      set id_sucursal = v_employee_request.id_sucursal_destino
      where id_colaborador = v_employee_request.id_colaborador;

      insert into public.colaborador_movimiento (
        id_colaborador, id_sucursal_origen, id_sucursal_destino, motivo, id_usuario_autoriza
      )
      values (
        v_employee_request.id_colaborador,
        v_employee_request.id_sucursal_origen,
        v_employee_request.id_sucursal_destino,
        v_employee_request.motivo,
        p_id_usuario
      );
    end if;

    update public.transferencia_colaborador_solicitud
    set estado = p_estado,
        observacion_resolucion = p_observacion_resolucion,
        id_usuario_resuelve = p_id_usuario,
        fecha_resolucion = pg_catalog.now()
    where id_solicitud = p_id_solicitud;
  end if;

  return pg_catalog.jsonb_build_object('status', 'success');
end;
$function$;

create or replace function public.crear_lotes_transferencia_atomico(
  p_id_sucursal_origen integer,
  p_ids_sucursales_destino jsonb,
  p_id_usuario_envia uuid,
  p_motivo text,
  p_items jsonb
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_item record;
  v_destino integer;
  v_num_destinos integer;
  v_num_destinos_distintos integer;
  v_id_lote bigint;
  v_stock_count integer;
  v_stock_id integer;
  v_disponible integer;
  v_ids_lote bigint[] := array[]::bigint[];
begin
  if p_id_sucursal_origen is null or p_id_sucursal_origen <= 0
     or p_id_usuario_envia is null
     or p_ids_sucursales_destino is null
     or p_items is null then
    raise exception using errcode = 'P0001', message = 'El lote requiere origen, destinos, usuario e ítems.';
  end if;

  if pg_catalog.jsonb_typeof(p_ids_sucursales_destino) <> 'array'
     or pg_catalog.jsonb_typeof(p_items) <> 'array' then
    raise exception using errcode = 'P0001', message = 'Destinos e ítems deben ser listas.';
  end if;

  if pg_catalog.jsonb_array_length(p_ids_sucursales_destino) = 0
     or pg_catalog.jsonb_array_length(p_items) = 0 then
    raise exception using errcode = 'P0001', message = 'El lote requiere al menos un destino y un ítem.';
  end if;
  if not exists (
    select 1 from public.sucursal_usuaria as account
    where account.id_usuario = p_id_usuario_envia
      and account.estado
      and account.rol = 'admin'
  ) then
    raise exception using errcode = 'P0001', message = 'Solo un administrador activo puede crear lotes de transferencia.';
  end if;

  if not exists (
    select 1 from public.sucursal_usuaria
    where id_suc = p_id_sucursal_origen and estado
  ) then
    raise exception using errcode = 'P0001', message = 'La sucursal de origen no existe o está deshabilitada.';
  end if;

  if exists (
    select 1
    from pg_catalog.jsonb_array_elements(p_ids_sucursales_destino) as destination(value)
    where pg_catalog.jsonb_typeof(destination.value) <> 'number'
       or (case
             when pg_catalog.jsonb_typeof(destination.value) = 'number'
               then destination.value::text::numeric
           end) <> pg_catalog.trunc(
             case
               when pg_catalog.jsonb_typeof(destination.value) = 'number'
                 then destination.value::text::numeric
             end
           )
       or (case
             when pg_catalog.jsonb_typeof(destination.value) = 'number'
               then destination.value::text::numeric
           end) < 1
       or (case
             when pg_catalog.jsonb_typeof(destination.value) = 'number'
               then destination.value::text::numeric
           end) > 2147483647
  ) then
    raise exception using errcode = 'P0001', message = 'Hay sucursales de destino inválidas.';
  end if;

  select count(*), count(distinct destination.value::integer)
  into v_num_destinos, v_num_destinos_distintos
  from pg_catalog.jsonb_array_elements_text(p_ids_sucursales_destino) as destination(value);

  if v_num_destinos <> v_num_destinos_distintos then
    raise exception using errcode = 'P0001', message = 'No se permiten sucursales de destino repetidas.';
  end if;

  if exists (
    select 1
    from pg_catalog.jsonb_array_elements_text(p_ids_sucursales_destino) as destination(value)
    where destination.value::integer = p_id_sucursal_origen
       or not exists (
         select 1 from public.sucursal_usuaria as branch
         where branch.id_suc = destination.value::integer and branch.estado
       )
  ) then
    raise exception using errcode = 'P0001', message = 'El destino debe ser una sucursal activa distinta del origen.';
  end if;

  if exists (
    select 1
    from pg_catalog.jsonb_to_recordset(p_items) as item(id_producto integer, talla text, cantidad integer)
    where item.id_producto is null or item.id_producto <= 0
       or item.talla is null or pg_catalog.btrim(item.talla) = ''
       or item.cantidad is null or item.cantidad <= 0
  ) then
    raise exception using errcode = 'P0001', message = 'Hay productos, tallas o cantidades inválidas en el lote.';
  end if;

  for v_item in
    select item.id_producto, item.talla
    from pg_catalog.jsonb_to_recordset(p_items) as item(id_producto integer, talla text, cantidad integer)
    group by item.id_producto, item.talla
    order by item.id_producto, item.talla
  loop
    perform pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(
        pg_catalog.format('stock:%s:%s:%s', p_id_sucursal_origen, v_item.id_producto, v_item.talla),
        0
      )
    );
  end loop;

  for v_item in
    select item.id_producto, item.talla, sum(item.cantidad::bigint) * v_num_destinos as cantidad_requerida
    from pg_catalog.jsonb_to_recordset(p_items) as item(id_producto integer, talla text, cantidad integer)
    group by item.id_producto, item.talla
    order by item.id_producto, item.talla
  loop
    if v_item.cantidad_requerida > 2147483647 then
      raise exception using errcode = 'P0001', message = 'La cantidad total a transferir excede el límite permitido.';
    end if;

    select count(*) into v_stock_count
    from public.inventario_stock as stock
    where stock.id_sucursal = p_id_sucursal_origen
      and stock.id_producto = v_item.id_producto
      and stock.talla = v_item.talla;

    if v_stock_count = 0 then
      raise exception using errcode = 'P0001', message = pg_catalog.format(
        'No existe stock en origen para producto ID %s talla %s.',
        v_item.id_producto,
        v_item.talla
      );
    elsif v_stock_count > 1 then
      raise exception using errcode = 'P0001', message = pg_catalog.format(
        'Hay registros de stock duplicados para producto ID %s talla %s.',
        v_item.id_producto,
        v_item.talla
      );
    end if;

    select stock.id_stock, stock.cantidad_disponible
    into v_stock_id, v_disponible
    from public.inventario_stock as stock
    where stock.id_sucursal = p_id_sucursal_origen
      and stock.id_producto = v_item.id_producto
      and stock.talla = v_item.talla
    for update;

    if v_disponible < v_item.cantidad_requerida then
      raise exception using errcode = 'P0001', message = pg_catalog.format(
        'Stock insuficiente para producto ID %s talla %s: se requieren %s y hay %s.',
        v_item.id_producto,
        v_item.talla,
        v_item.cantidad_requerida,
        v_disponible
      );
    end if;
  end loop;

  for v_destino in
    select destination.value::integer
    from pg_catalog.jsonb_array_elements_text(p_ids_sucursales_destino) as destination(value)
    order by destination.value::integer
  loop
    insert into public.transferencia_lote (
      id_sucursal_origen, id_sucursal_destino, id_usuario_envia, motivo, estado
    )
    values (
      p_id_sucursal_origen, v_destino, p_id_usuario_envia, p_motivo, 'EN_TRANSITO'
    )
    returning id_lote into v_id_lote;

    v_ids_lote := pg_catalog.array_append(v_ids_lote, v_id_lote);

    insert into public.transferencia_lote_detalle (id_lote, id_producto, talla, cantidad)
    select v_id_lote, item.id_producto, item.talla, item.cantidad
    from pg_catalog.jsonb_to_recordset(p_items) as item(id_producto integer, talla text, cantidad integer);
  end loop;

  for v_item in
    select item.id_producto, item.talla, sum(item.cantidad::bigint) * v_num_destinos as cantidad_requerida
    from pg_catalog.jsonb_to_recordset(p_items) as item(id_producto integer, talla text, cantidad integer)
    group by item.id_producto, item.talla
    order by item.id_producto, item.talla
  loop
    update public.inventario_stock
    set cantidad_disponible = cantidad_disponible - v_item.cantidad_requerida::integer
    where id_sucursal = p_id_sucursal_origen
      and id_producto = v_item.id_producto
      and talla = v_item.talla;
  end loop;

  return pg_catalog.jsonb_build_object(
    'status', 'success',
    'lotes_creados', pg_catalog.cardinality(v_ids_lote),
    'ids_lote', pg_catalog.to_jsonb(v_ids_lote)
  );
end;
$function$;

create or replace function public.resolver_lote_transferencia_atomico(
  p_id_lote bigint,
  p_estado text,
  p_id_usuario uuid,
  p_observacion_resolucion text
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_lote public.transferencia_lote%rowtype;
  v_item record;
  v_id_sucursal_stock integer;
  v_stock_count integer;
  v_stock_id integer;
  v_disponible integer;
  v_delta integer;
begin
  if p_id_lote is null or p_id_lote <= 0
     or p_estado is null or p_estado not in ('RECIBIDO', 'RECHAZADO')
     or p_id_usuario is null then
    raise exception using errcode = 'P0001', message = 'Lote o resolución inválidos.';
  end if;

  select * into v_lote
  from public.transferencia_lote
  where id_lote = p_id_lote
  for update;

  if not found then
    raise exception using errcode = 'P0001', message = 'El lote especificado no existe.';
  end if;

  if v_lote.estado <> 'EN_TRANSITO' then
    raise exception using errcode = 'P0001', message = 'Este lote ya fue resuelto anteriormente.';
  end if;

  if not exists (
    select 1
    from public.sucursal_usuaria as account
    where account.id_usuario = p_id_usuario
      and account.estado
      and (account.rol = 'admin' or account.id_suc = v_lote.id_sucursal_destino)
  ) then
    raise exception using errcode = 'P0001', message = 'El usuario no tiene acceso a la sucursal de destino.';
  end if;

  if p_estado = 'RECHAZADO'
     and (p_observacion_resolucion is null or pg_catalog.btrim(p_observacion_resolucion) = '') then
    raise exception using errcode = 'P0001', message = 'Debes indicar una observación para rechazar el lote.';
  end if;

  v_id_sucursal_stock := case
    when p_estado = 'RECIBIDO' then v_lote.id_sucursal_destino::integer
    else v_lote.id_sucursal_origen::integer
  end;

  if not exists (
    select 1 from public.transferencia_lote_detalle
    where id_lote = p_id_lote
  ) then
    raise exception using errcode = 'P0001', message = 'El lote no contiene ítems para resolver.';
  end if;

  for v_item in
    select detail.id_producto, detail.talla
    from public.transferencia_lote_detalle as detail
    where detail.id_lote = p_id_lote
    group by detail.id_producto, detail.talla
    order by detail.id_producto, detail.talla
  loop
    perform pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(
        pg_catalog.format('stock:%s:%s:%s', v_id_sucursal_stock, v_item.id_producto, v_item.talla),
        0
      )
    );
  end loop;

  for v_item in
    select detail.id_producto,
           detail.talla,
           sum(detail.cantidad::bigint) as cantidad
    from public.transferencia_lote_detalle as detail
    where detail.id_lote = p_id_lote
    group by detail.id_producto, detail.talla
    order by detail.id_producto, detail.talla
  loop
    if v_item.cantidad > 2147483647 then
      raise exception using errcode = 'P0001', message = 'La cantidad del lote excede el límite permitido.';
    end if;

    select count(*) into v_stock_count
    from public.inventario_stock as stock
    where stock.id_sucursal = v_id_sucursal_stock
      and stock.id_producto = v_item.id_producto
      and stock.talla = v_item.talla;

    if v_stock_count > 1 then
      raise exception using errcode = 'P0001', message = pg_catalog.format(
        'Hay registros de stock duplicados para producto ID %s talla %s.',
        v_item.id_producto,
        v_item.talla
      );
    end if;

    if v_stock_count = 1 then
      select stock.id_stock, stock.cantidad_disponible
      into v_stock_id, v_disponible
      from public.inventario_stock as stock
      where stock.id_sucursal = v_id_sucursal_stock
        and stock.id_producto = v_item.id_producto
        and stock.talla = v_item.talla
      for update;

      v_delta := v_item.cantidad::integer;
      update public.inventario_stock
      set cantidad_disponible = v_disponible + v_delta
      where id_stock = v_stock_id;
    else
      insert into public.inventario_stock (
        id_sucursal, id_producto, talla, cantidad_disponible
      )
      values (
        v_id_sucursal_stock,
        v_item.id_producto,
        v_item.talla,
        v_item.cantidad::integer
      );
    end if;
  end loop;

  update public.transferencia_lote
  set estado = p_estado,
      fecha_resolucion = pg_catalog.now(),
      id_usuario_recibe = p_id_usuario,
      observacion_resolucion = p_observacion_resolucion
  where id_lote = p_id_lote;

  return pg_catalog.jsonb_build_object('status', 'success');
end;
$function$;

revoke all on function public.crear_solicitud_transferencia_stock_atomica(integer, integer, integer, text, integer, text, uuid) from public, anon, authenticated;
revoke all on function public.crear_solicitud_transferencia_colaborador_atomica(integer, integer, integer, text, uuid) from public, anon, authenticated;
revoke all on function public.resolver_transferencia_atomica(text, bigint, text, text, uuid) from public, anon, authenticated;
revoke all on function public.crear_lotes_transferencia_atomico(integer, jsonb, uuid, text, jsonb) from public, anon, authenticated;
revoke all on function public.resolver_lote_transferencia_atomico(bigint, text, uuid, text) from public, anon, authenticated;

grant execute on function public.crear_solicitud_transferencia_stock_atomica(integer, integer, integer, text, integer, text, uuid) to service_role;
grant execute on function public.crear_solicitud_transferencia_colaborador_atomica(integer, integer, integer, text, uuid) to service_role;
grant execute on function public.resolver_transferencia_atomica(text, bigint, text, text, uuid) to service_role;
grant execute on function public.crear_lotes_transferencia_atomico(integer, jsonb, uuid, text, jsonb) to service_role;
grant execute on function public.resolver_lote_transferencia_atomico(bigint, text, uuid, text) to service_role;
