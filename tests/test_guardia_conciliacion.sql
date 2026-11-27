-- Solo Testeo; requiere 2026_guardia_conciliacion.sql. Todos los cambios se revierten.
begin;
do $test$
declare
  v_usuario uuid;
  v_admin uuid;
  v_destino integer;
  v_producto integer;
  v_stock integer;
  v_colaborador integer;
  v_conteo bigint;
  v_anterior bigint;
  v_nuevo_conteo bigint;
  v_ajuste bigint;
  v_detalle jsonb;
  v_estado jsonb;
begin
  select id_usuario into v_usuario from public.sucursal_usuaria
  where id_suc = 11 and rol = 'usuario' and estado and id_usuario is not null;
  select id_usuario, id_suc into v_admin, v_destino from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null and id_suc <> 11 limit 1;
  if v_usuario is null or v_admin is null then
    raise exception 'Se requieren la cuenta de sucursal 11 y una cuenta admin en otra sede.';
  end if;
  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('GUARDIA-CONCILIACION-PRUEBA', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_producto;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'UNICA', 10) returning id_stock into v_stock;
  insert into public.colaborador (
    rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal
  ) values (
    'G-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 16),
    'Guardia', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11
  ) returning id_colaborador into v_colaborador;
  insert into public.colaborador_stock_dotacion (id_colaborador, id_producto, talla, cantidad_en_uso)
  values (v_colaborador, v_producto, 'UNICA', 3);

  v_conteo := (public.iniciar_conteo_inicial(gen_random_uuid(), 11, v_producto, 'UNICA', v_usuario) ->> 'id')::bigint;
  if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'NO_APROBADO' then
    raise exception 'Un borrador fue considerado verificable.';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id_colaborador', (c ->> 'id')::integer,
    'cantidad', case when (c ->> 'id')::integer = v_colaborador then 2 else 0 end
  )), '[]'::jsonb) into v_detalle
  from public.conteo_inicial_conciliacion i,
       jsonb_array_elements(i.instantanea -> 'colaboradores') c
  where i.id = v_conteo;
  perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_usuario, 9, v_detalle);
  perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 'APROBADO', null);
  v_estado := public.consultar_guardia_conciliacion(v_conteo);
  if v_estado ->> 'estado' is distinct from 'SIN_CAMBIOS'
     or (v_estado ->> 'stock_inicial')::integer is distinct from 9
     or v_estado -> 'dotacion_inicial' is distinct from
       (select dotacion_contada from public.conteo_inicial_conciliacion where id = v_conteo) then
    raise exception 'El corte sin cambios no devolvió los valores físicos.';
  end if;

  insert into public.conteo_inicial_conciliacion (
    clave_inicio, id_sucursal, id_producto, talla, id_usuario_inicia, instantanea, estado,
    clave_envio, id_usuario_envia, stock_contado, dotacion_contada, fecha_envio,
    clave_resolucion, id_usuario_resuelve, fecha_resolucion
  )
  select gen_random_uuid(), id_sucursal, id_producto, talla, id_usuario_inicia, instantanea, estado,
    gen_random_uuid(), id_usuario_envia, stock_contado, dotacion_contada, fecha_envio,
    gen_random_uuid(), id_usuario_resuelve, fecha_resolucion
  from public.conteo_inicial_conciliacion where id = v_conteo
  returning id into v_anterior;
  if public.consultar_guardia_conciliacion(v_anterior) ->> 'estado' is distinct from 'SIN_COBERTURA' then
    raise exception 'Un conteo sin frontera de cobertura fue considerado verificable.';
  end if;

  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'OTRA', 1);
  if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'SIN_CAMBIOS' then
    raise exception 'Un cambio de otra talla afectó el corte.';
  end if;

  begin
    update public.conciliacion_corte_guardia
    set instantanea_transacciones = format('%s:%s:', transaccion + 1, transaccion + 1)::txid_snapshot
    where id_conteo = v_conteo;
    if not (select txid_visible_in_snapshot(transaccion, instantanea_transacciones)
            from public.conciliacion_corte_guardia where id_conteo = v_conteo) then
      raise exception 'No se preparó la instantánea con la transacción propia visible.';
    end if;
    update public.inventario_stock set cantidad_disponible = 9 where id_stock = v_stock;
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'No se detectó un cambio posterior en la transacción propia visible.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir prueba de transacción propia visible';
  exception when sqlstate 'P0099' then null;
  end;

  begin
    update public.inventario_stock set cantidad_disponible = 9 where id_stock = v_stock;
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'No se detectó el cambio de stock.';
    end if;
    update public.inventario_stock set cantidad_disponible = 10 where id_stock = v_stock;
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'Se perdió un cambio de stock revertido.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir prueba de stock';
  exception when sqlstate 'P0099' then null;
  end;
  if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'SIN_CAMBIOS' then
    raise exception 'Una transacción revertida dejó cambios observados.';
  end if;

  begin
    update public.colaborador_stock_dotacion set cantidad_en_uso = 2
    where id_colaborador = v_colaborador and id_producto = v_producto and talla = 'UNICA';
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'No se detectó el cambio de dotación.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir prueba de dotación';
  exception when sqlstate 'P0099' then null;
  end;

  begin
    update public.colaborador set id_sucursal = v_destino where id_colaborador = v_colaborador;
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS'
       or not exists (
         select 1 from public.conciliacion_cambio_observado
         where transaccion = txid_current() and id_sucursal = v_destino
           and id_producto = v_producto and talla = 'UNICA' and componente = 'DOTACION'
           and id_colaborador = v_colaborador and variacion = 3
       ) then
      raise exception 'No se detectó la dotación trasladada en ambas sucursales.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir prueba de traslado';
  exception when sqlstate 'P0099' then null;
  end;

  begin
    v_ajuste := (public.solicitar_ajuste_inventario(
      gen_random_uuid(), v_stock, 11, v_usuario, 10,
      (select version_conteo from public.inventario_stock where id_stock = v_stock),
      9, 'Conteo ficticio'
    ) ->> 'id_solicitud')::bigint;
    perform public.resolver_ajuste_inventario(gen_random_uuid(), v_ajuste, v_admin, 'APROBADA', 'Prueba');
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'Un ajuste posterior no invalidó el corte anterior.';
    end if;
    v_nuevo_conteo := (public.iniciar_conteo_inicial(
      gen_random_uuid(), 11, v_producto, 'UNICA', v_usuario
    ) ->> 'id')::bigint;
    perform public.enviar_conteo_inicial(gen_random_uuid(), v_nuevo_conteo, v_usuario, 9, v_detalle);
    perform public.resolver_conteo_inicial(gen_random_uuid(), v_nuevo_conteo, v_admin, 'APROBADO', null);
    if public.consultar_guardia_conciliacion(v_nuevo_conteo) ->> 'estado' is distinct from 'SIN_CAMBIOS'
       or (public.consultar_guardia_conciliacion(v_nuevo_conteo) ->> 'stock_inicial')::integer is distinct from 9 then
      raise exception 'El nuevo conteo aprobado no estableció un corte posterior al ajuste.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir prueba de ajuste';
  exception when sqlstate 'P0099' then null;
  end;

  begin
    update public.conteo_inicial_conciliacion set stock_contado = 8 where id = v_conteo;
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CONTEO_MODIFICADO' then
      raise exception 'Un corte modificado fue considerado verificable.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir prueba de corte';
  exception when sqlstate 'P0099' then null;
  end;

  if has_table_privilege('authenticated', 'public.conciliacion_cambio_observado', 'SELECT')
     or has_table_privilege('service_role', 'public.conciliacion_cambio_observado', 'INSERT')
     or has_table_privilege('service_role', 'public.conciliacion_corte_guardia', 'UPDATE') then
    raise exception 'Los permisos de la guardia son demasiado amplios.';
  end if;
end;
$test$;
rollback;
