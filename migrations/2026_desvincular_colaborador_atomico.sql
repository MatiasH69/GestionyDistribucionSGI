-- Processes an employee's remaining uniform allocation and deactivates that
-- employee in one transaction, preserving delivery history.
-- Apply only to the isolated test project first.

create or replace function public.desvincular_colaborador_atomico(
  p_id_colaborador integer,
  p_id_usuario uuid,
  p_accion_dotacion text
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_id_sucursal integer;
  v_id_sucursal_inicial integer;
  v_colaborador_activo boolean;
  v_dotacion_activa integer;
  v_item record;
  v_stock_count integer;
  v_stock_id integer;
  v_stock_lock bigint;
  v_locked_stock_locks bigint[] := array[]::bigint[];
begin
  if p_id_colaborador is null or p_id_colaborador <= 0 or p_id_usuario is null then
    raise exception using errcode = 'P0001', message = 'Faltan datos obligatorios para eliminar al colaborador.';
  end if;

  if p_accion_dotacion is not null and p_accion_dotacion not in ('merma', 'stock') then
    raise exception using errcode = 'P0001', message = 'Acción de dotación inválida.';
  end if;

  select employee.id_sucursal, employee.activo
  into v_id_sucursal, v_colaborador_activo
  from public.colaborador as employee
  where employee.id_colaborador = p_id_colaborador;

  if not found then
    raise exception using errcode = 'P0001', message = 'Colaborador no encontrado.';
  end if;

  if not v_colaborador_activo then
    raise exception using errcode = 'P0001', message = 'El colaborador ya está desvinculado.';
  end if;

  if not exists (
    select 1
    from public.sucursal_usuaria as account
    where account.id_usuario = p_id_usuario
      and account.estado
      and (account.id_suc = v_id_sucursal or account.rol = 'admin')
  ) then
    raise exception using errcode = 'P0001', message = 'El usuario no tiene acceso a esta sucursal.';
  end if;

  v_id_sucursal_inicial := v_id_sucursal;

  if p_accion_dotacion is not null then
    for v_item in
      select distinct allocation.id_producto, allocation.talla
      from public.colaborador_stock_dotacion as allocation
      where allocation.id_colaborador = p_id_colaborador
        and allocation.cantidad_en_uso > 0
      order by allocation.id_producto, allocation.talla
    loop
      v_stock_lock := pg_catalog.hashtextextended(
        pg_catalog.format('stock:%s:%s:%s', v_id_sucursal, v_item.id_producto, v_item.talla),
        0
      );
      perform pg_advisory_xact_lock(v_stock_lock);
      v_locked_stock_locks := pg_catalog.array_append(v_locked_stock_locks, v_stock_lock);
    end loop;
  end if;

  select employee.id_sucursal, employee.activo
  into v_id_sucursal, v_colaborador_activo
  from public.colaborador as employee
  where employee.id_colaborador = p_id_colaborador
  for no key update;

  if not found then
    raise exception using errcode = 'P0001', message = 'Colaborador no encontrado.';
  end if;

  if not v_colaborador_activo then
    raise exception using errcode = 'P0001', message = 'El colaborador ya está desvinculado.';
  end if;

  if p_accion_dotacion is not null and v_id_sucursal <> v_id_sucursal_inicial then
    raise exception using
      errcode = 'P0001',
      message = 'La sucursal del colaborador cambió durante la operación. Vuelve a intentarlo.';
  end if;

  if not exists (
    select 1
    from public.sucursal_usuaria as account
    where account.id_usuario = p_id_usuario
      and account.estado
      and (account.id_suc = v_id_sucursal or account.rol = 'admin')
  ) then
    raise exception using errcode = 'P0001', message = 'El usuario no tiene acceso a esta sucursal.';
  end if;

  select count(*)
  into v_dotacion_activa
  from public.colaborador_stock_dotacion as allocation
  where allocation.id_colaborador = p_id_colaborador
    and allocation.cantidad_en_uso > 0;

  if v_dotacion_activa > 0 and p_accion_dotacion is null then
    return pg_catalog.jsonb_build_object(
      'status', 'warning',
      'message', 'El colaborador tiene dotación activa. Requiere decisión.'
    );
  end if;

  if v_dotacion_activa > 0 then
    if exists (
      select 1
      from (
        select distinct allocation.id_producto, allocation.talla
        from public.colaborador_stock_dotacion as allocation
        where allocation.id_colaborador = p_id_colaborador
          and allocation.cantidad_en_uso > 0
      ) as active_allocation
      where not (
        pg_catalog.hashtextextended(
          pg_catalog.format(
            'stock:%s:%s:%s',
            v_id_sucursal,
            active_allocation.id_producto,
            active_allocation.talla
          ),
          0
        ) = any(v_locked_stock_locks)
      )
    ) then
      raise exception using
        errcode = 'P0001',
        message = 'La dotación cambió durante la operación. Vuelve a intentarlo.';
    end if;

    for v_item in
      select allocation.id_colaborador_stock,
             allocation.id_producto,
             allocation.talla,
             allocation.cantidad_en_uso
      from public.colaborador_stock_dotacion as allocation
      where allocation.id_colaborador = p_id_colaborador
        and allocation.cantidad_en_uso > 0
      order by allocation.id_producto, allocation.talla, allocation.id_colaborador_stock
      for update
    loop
      select count(*)
      into v_stock_count
      from public.inventario_stock as stock
      where stock.id_sucursal = v_id_sucursal
        and stock.id_producto = v_item.id_producto
        and stock.talla = v_item.talla;

      if v_stock_count > 1 then
        raise exception using
          errcode = 'P0001',
          message = pg_catalog.format(
            'Hay registros de stock duplicados para producto ID %s talla %s.',
            v_item.id_producto,
            v_item.talla
          );
      end if;

      if v_stock_count = 1 then
        select stock.id_stock
        into v_stock_id
        from public.inventario_stock as stock
        where stock.id_sucursal = v_id_sucursal
          and stock.id_producto = v_item.id_producto
          and stock.talla = v_item.talla
        for update;

        if p_accion_dotacion = 'merma' then
          update public.inventario_stock as stock
          set cantidad_merma = stock.cantidad_merma + v_item.cantidad_en_uso
          where stock.id_stock = v_stock_id;
        else
          update public.inventario_stock as stock
          set cantidad_disponible = stock.cantidad_disponible + v_item.cantidad_en_uso
          where stock.id_stock = v_stock_id;
        end if;
      else
        insert into public.inventario_stock (
          id_sucursal,
          id_producto,
          talla,
          cantidad_disponible,
          cantidad_merma
        )
        values (
          v_id_sucursal,
          v_item.id_producto,
          v_item.talla,
          case when p_accion_dotacion = 'stock' then v_item.cantidad_en_uso else 0 end,
          case when p_accion_dotacion = 'merma' then v_item.cantidad_en_uso else 0 end
        );
      end if;

      if p_accion_dotacion = 'merma' then
        insert into public.salida_stock (
          id_sucursal_origen,
          tipo_salida,
          id_producto,
          talla,
          cantidad
        )
        values (
          v_id_sucursal,
          'Renuncia sin devolucion',
          v_item.id_producto,
          v_item.talla,
          v_item.cantidad_en_uso
        );
      end if;
    end loop;
  end if;

  delete from public.colaborador_stock_dotacion as allocation
  where allocation.id_colaborador = p_id_colaborador;

  update public.colaborador as employee
  set activo = false
  where employee.id_colaborador = p_id_colaborador
    and employee.activo;

  if not found then
    raise exception using errcode = 'P0001', message = 'No se pudo desvincular al colaborador.';
  end if;

  return pg_catalog.jsonb_build_object('status', 'success');
end;
$function$;

revoke all on function public.desvincular_colaborador_atomico(integer, uuid, text) from public;
revoke all on function public.desvincular_colaborador_atomico(integer, uuid, text) from anon, authenticated;
grant execute on function public.desvincular_colaborador_atomico(integer, uuid, text) to service_role;

create or replace function public.validar_colaborador_activo_para_dotacion()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_colaborador_activo boolean;
begin
  select employee.activo
  into v_colaborador_activo
  from public.colaborador as employee
  where employee.id_colaborador = new.id_colaborador
  for no key update;

  if not found or not coalesce(v_colaborador_activo, false) then
    raise exception using
      errcode = 'P0001',
      message = 'No se puede asignar dotación a un colaborador desvinculado o inexistente.';
  end if;

  return new;
end;
$function$;

drop trigger if exists validar_colaborador_activo_para_dotacion
  on public.colaborador_stock_dotacion;

create trigger validar_colaborador_activo_para_dotacion
before insert or update on public.colaborador_stock_dotacion
for each row
execute function public.validar_colaborador_activo_para_dotacion();
