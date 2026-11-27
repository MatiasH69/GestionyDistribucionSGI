-- Solo Testeo; requiere guardia y clasificación de salidas y desvinculaciones.
begin;
do $test$
declare
  v_admin uuid;
  v_producto integer;
  v_devolucion integer;
  v_merma integer;
  v_sin_registro integer;
  v_conteo bigint;
  v_detalle jsonb;
  v_argumentos jsonb;
  v_respuesta jsonb;
  v_clave uuid := gen_random_uuid();
  v_diagnostico jsonb;
begin
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  if v_admin is null then raise exception 'Se requiere un administrador activo.'; end if;
  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('CONCILIACION-DESVINCULACION-PRUEBA', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_producto;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'UNICA', 10);
  insert into public.colaborador (rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal)
  values ('CD-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 15),
          'Devolucion', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11)
  returning id_colaborador into v_devolucion;
  insert into public.colaborador (rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal)
  values ('CD-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 15),
          'Merma', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11)
  returning id_colaborador into v_merma;
  insert into public.colaborador (rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal)
  values ('CD-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 15),
          'SinRegistro', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11)
  returning id_colaborador into v_sin_registro;
  insert into public.colaborador_stock_dotacion (id_colaborador, id_producto, talla, cantidad_en_uso)
  values (v_devolucion, v_producto, 'UNICA', 2), (v_merma, v_producto, 'UNICA', 2);
  v_conteo := (public.iniciar_conteo_inicial(gen_random_uuid(), 11, v_producto, 'UNICA', v_admin) ->> 'id')::bigint;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id_colaborador', (c ->> 'id')::integer,
    'cantidad', case (c ->> 'id')::integer
      when v_devolucion then 2 when v_merma then 1 when v_sin_registro then 1 else 0 end
  )), '[]'::jsonb) into v_detalle
  from public.conteo_inicial_conciliacion i, jsonb_array_elements(i.instantanea -> 'colaboradores') c
  where i.id = v_conteo;
  perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 10, v_detalle);
  perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 'APROBADO', null);

  begin
    perform public.desvincular_colaborador_trazable_atomico(v_sin_registro, v_admin, null);
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'La desvinculación sin dotación registrada fue considerada verificable.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir desvinculación sin registro';
  exception when sqlstate 'P0099' then null;
  end;
  begin
    delete from public.colaborador where id_colaborador = v_sin_registro;
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'La eliminación de un colaborador sin dotación registrada fue considerada verificable.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir eliminación del colaborador';
  exception when sqlstate 'P0099' then null;
  end;
  begin
    execute 'alter function public.desvincular_colaborador_atomico(integer,uuid,text) security definer';
    perform public.desvincular_colaborador_trazable_atomico(v_devolucion, v_admin, 'stock');
    if exists (select 1 from public.conciliacion_salida_efecto where id_producto = v_producto) then
      raise exception 'Se clasificó una versión no reconocida de la desvinculación.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir versión no reconocida';
  exception when sqlstate 'P0099' then null;
  end;
  v_argumentos := jsonb_build_object(
    'p_id_colaborador', v_devolucion, 'p_id_usuario', v_admin, 'p_accion_dotacion', 'stock'
  );
  perform pg_catalog.set_config('role', 'service_role', true);
  v_respuesta := public.ejecutar_operacion_idempotente(v_clave, v_admin, 'desvinculacion', repeat('a', 64), v_argumentos);
  if public.ejecutar_operacion_idempotente(v_clave, v_admin, 'desvinculacion', repeat('a', 64), v_argumentos)
     is distinct from v_respuesta then
    raise exception 'El reintento de desvinculación no fue idempotente.';
  end if;
  v_argumentos := jsonb_build_object(
    'p_id_colaborador', v_merma, 'p_id_usuario', v_admin, 'p_accion_dotacion', 'merma'
  );
  perform public.ejecutar_operacion_idempotente(gen_random_uuid(), v_admin, 'desvinculacion', repeat('b', 64), v_argumentos);
  perform pg_catalog.set_config('role', 'none', true);
  if (select count(*) from public.conciliacion_salida_efecto where id_producto = v_producto) <> 3 then
    select jsonb_build_object(
      'funciones', (
        select jsonb_agg(jsonb_build_object(
          'nombre', f.nombre, 'cuerpo_esperado', p.oid is not null and md5(replace(p.prosrc, E'\r\n', E'\n')) = f.huella,
          'modo_esperado', p.oid is not null and p.prosecdef = f.definer
        ))
        from (values
          ('envoltorio', 'public.desvincular_colaborador_sin_clasificacion(integer,uuid,text)', 'eca93bb0f4490c9708bdb3c60f594c9e', false),
          ('desvinculacion', 'public.desvincular_colaborador_atomico(integer,uuid,text)', '62c952d11325424a73715e1365a7e453', false),
          ('salida', 'public.registrar_salida_por_desvinculacion()', '4549f38b62bfad3710c5cfba43919123', false),
          ('trazabilidad', 'public.completar_trazabilidad_salida_stock()', '3a41189b6e025564d9a817d141b9452a', false),
          ('guardia', 'public.conciliacion_registrar_cambio_observado()', 'a2696ca917aef9ef433353f326b5f404', true)
        ) f(nombre, firma, huella, definer)
        left join pg_catalog.pg_proc p on p.oid = to_regprocedure(f.firma)
      ),
      'cambios', (
        select coalesce(jsonb_agg(jsonb_build_object(
          'componente', c.componente, 'variacion', c.variacion, 'clasificado', e.id_cambio is not null
        ) order by c.id), '[]'::jsonb)
        from public.conciliacion_cambio_observado c
        left join public.conciliacion_salida_efecto e on e.id_cambio = c.id
        where c.id_producto = v_producto and c.id > (
          select ultimo_cambio from public.conciliacion_corte_guardia where id_conteo = v_conteo
        )
      )
    ) into v_diagnostico;
    raise exception 'Efectos de desvinculación incorrectos: %', v_diagnostico;
  end if;
  if (select cantidad_disponible from public.inventario_stock where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA') <> 12
     or public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
    raise exception 'El stock o la guardia tras desvincular son incorrectos.';
  end if;
  if has_function_privilege('authenticated', 'public.desvincular_colaborador_trazable_atomico(integer,uuid,text)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.desvincular_colaborador_sin_clasificacion(integer,uuid,text)', 'EXECUTE') then
    raise exception 'Los permisos de desvinculación son demasiado amplios.';
  end if;
end;
$test$;
rollback;
