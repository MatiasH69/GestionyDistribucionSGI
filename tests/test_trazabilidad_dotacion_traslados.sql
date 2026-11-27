-- Solo Testeo; requiere 2026_trazabilidad_dotacion_traslados.sql.
-- Los fixtures se revierten; las secuencias pueden avanzar.
begin;

do $test$
declare
  v_usuario uuid;
  v_admin uuid;
  v_destino integer;
  v_producto integer;
  v_colaborador integer;
  v_sin_dotacion integer;
  v_solicitud bigint;
  v_movimiento integer;
  v_vacio integer;
  v_resultado jsonb;
  v_rechazado boolean := false;
begin
  select id_usuario into v_usuario from public.sucursal_usuaria
  where id_suc = 11 and rol = 'usuario' and estado and id_usuario is not null;
  select id_usuario, id_suc into v_admin, v_destino from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null and id_suc <> 11 limit 1;
  if v_usuario is null or v_admin is null then
    raise exception 'Se requieren la cuenta de sucursal 11 y una cuenta admin activa en otra sede.';
  end if;

  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('TRASLADO-DOTACION-PRUEBA', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_producto;
  insert into public.colaborador (
    rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal
  ) values (
    'P-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 16),
    'Traslado', 'Prueba', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11
  ) returning id_colaborador into v_colaborador;
  insert into public.colaborador_stock_dotacion (id_colaborador, id_producto, talla, cantidad_en_uso)
  values (v_colaborador, v_producto, 'UNICA', 3);

  v_resultado := public.crear_solicitud_transferencia_colaborador_atomica(
    v_colaborador, 11, v_destino, 'Prueba', v_usuario
  );
  v_solicitud := (v_resultado ->> 'id_solicitud')::bigint;
  perform public.resolver_transferencia_atomica('colaborador', v_solicitud, 'APROBADA', 'Prueba', v_admin);
  select id_movimiento into v_movimiento from public.colaborador_movimiento
  where id_colaborador = v_colaborador and id_sucursal_origen = 11 and id_sucursal_destino = v_destino;
  if v_movimiento is null
     or not exists (select 1 from public.traslado_dotacion_registro where id_movimiento = v_movimiento)
     or not exists (
       select 1 from public.traslado_dotacion_detalle
       where id_movimiento = v_movimiento and id_producto = v_producto
         and talla = 'UNICA' and cantidad = 3
     ) then
    raise exception 'El traslado no registró la dotación y el movimiento de ambas sucursales.';
  end if;
  update public.colaborador_stock_dotacion set cantidad_en_uso = 2
  where id_colaborador = v_colaborador and id_producto = v_producto;
  if (select cantidad from public.traslado_dotacion_detalle
      where id_movimiento = v_movimiento and id_producto = v_producto and talla = 'UNICA') <> 3 then
    raise exception 'El detalle del traslado cambió con la dotación posterior.';
  end if;

  perform set_config('sgi.dotacion_sucursal', '11', true);
  begin
    update public.colaborador_stock_dotacion set cantidad_en_uso = 1
    where id_colaborador = v_colaborador and id_producto = v_producto;
  exception when sqlstate 'P0001' then
    v_rechazado := true;
  end;
  perform set_config('sgi.dotacion_sucursal', '', true);
  if not v_rechazado or (select cantidad_en_uso from public.colaborador_stock_dotacion
                         where id_colaborador = v_colaborador and id_producto = v_producto) <> 2 then
    raise exception 'No se rechazó el cambio de dotación con sucursal desactualizada.';
  end if;

  insert into public.colaborador (
    rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal
  ) values (
    'P-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 16),
    'Sin', 'Dotacion', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11
  ) returning id_colaborador into v_sin_dotacion;
  v_resultado := public.crear_solicitud_transferencia_colaborador_atomica(
    v_sin_dotacion, 11, v_destino, 'Prueba', v_usuario
  );
  v_solicitud := (v_resultado ->> 'id_solicitud')::bigint;
  perform public.resolver_transferencia_atomica('colaborador', v_solicitud, 'APROBADA', 'Prueba', v_admin);
  select id_movimiento into v_vacio from public.colaborador_movimiento where id_colaborador = v_sin_dotacion;
  if not exists (select 1 from public.traslado_dotacion_registro where id_movimiento = v_vacio)
     or exists (select 1 from public.traslado_dotacion_detalle where id_movimiento = v_vacio) then
    raise exception 'El traslado sin dotación no quedó distinguible de un traslado sin registro.';
  end if;
end;
$test$;

rollback;
