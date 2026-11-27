-- Solo Testeo; requiere las etapas de guardia, facturas, entregas, salidas y traspasos.
begin;
do $test$
declare
  v_admin uuid;
  v_destino integer;
  v_producto integer;
  v_colaborador integer;
  v_conteo_origen bigint;
  v_conteo_destino bigint;
  v_conteo bigint;
  v_detalle jsonb;
  v_solicitud bigint;
  v_lote bigint;
  v_estado jsonb;
  v_respuesta jsonb;
  v_argumentos jsonb;
  v_clave uuid := gen_random_uuid();
  v_diagnostico jsonb;
begin
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  select id_suc into v_destino from public.sucursal_usuaria
  where estado and id_suc <> 11 limit 1;
  if v_admin is null or v_destino is null then
    raise exception 'Se requieren un administrador activo y otra sucursal activa.';
  end if;
  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('CONCILIACION-TRASPASO-PRUEBA', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_producto;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'UNICA', 10), (v_destino, v_producto, 'UNICA', 2);
  insert into public.colaborador (
    rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal
  ) values (
    'CT-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 15),
    'Traslado', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11
  ) returning id_colaborador into v_colaborador;

  foreach v_conteo in array array[11, v_destino]::bigint[] loop
    v_conteo := (public.iniciar_conteo_inicial(gen_random_uuid(), v_conteo::integer, v_producto, 'UNICA', v_admin) ->> 'id')::bigint;
    select coalesce(jsonb_agg(jsonb_build_object(
      'id_colaborador', (c ->> 'id')::integer,
      'cantidad', case when (c ->> 'id')::integer = v_colaborador then 1 else 0 end
    )), '[]'::jsonb)
    into v_detalle
    from public.conteo_inicial_conciliacion i, jsonb_array_elements(i.instantanea -> 'colaboradores') c
    where i.id = v_conteo;
    if (select id_sucursal from public.conteo_inicial_conciliacion where id = v_conteo) = 11 then
      v_conteo_origen := v_conteo;
      perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 9, v_detalle);
    else
      v_conteo_destino := v_conteo;
      perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 2, v_detalle);
    end if;
    perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 'APROBADO', null);
  end loop;

  v_solicitud := (public.crear_solicitud_transferencia_stock_atomica(
    11, v_destino, v_producto, 'UNICA', 2, 'Prueba', v_admin
  ) ->> 'id_solicitud')::bigint;
  begin
    execute 'alter function public.resolver_transferencia_sin_clasificacion(text,bigint,text,text,uuid) security definer';
    perform public.resolver_transferencia_atomica('stock', v_solicitud, 'APROBADA', 'Prueba', v_admin);
    if public.consultar_guardia_conciliacion(v_conteo_origen) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS'
       or public.consultar_guardia_conciliacion(v_conteo_destino) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'Se clasificó una versión no reconocida de la transferencia.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir versión no reconocida';
  exception when sqlstate 'P0099' then null;
  end;
  v_argumentos := jsonb_build_object(
    'p_tipo', 'stock', 'p_id_solicitud', v_solicitud, 'p_estado', 'APROBADA',
    'p_observacion_resolucion', 'Prueba', 'p_id_usuario', v_admin
  );
  perform pg_catalog.set_config('role', 'service_role', true);
  v_respuesta := public.ejecutar_operacion_idempotente(v_clave, v_admin, 'resolver_transferencia', repeat('a', 64), v_argumentos);
  if public.ejecutar_operacion_idempotente(v_clave, v_admin, 'resolver_transferencia', repeat('a', 64), v_argumentos)
     is distinct from v_respuesta then
    raise exception 'El reintento de la transferencia no fue idempotente.';
  end if;
  perform pg_catalog.set_config('role', 'none', true);
  if (select count(*) from public.conciliacion_traspaso_efecto where clase = 'SOLICITUD' and id_producto = v_producto) <> 2 then
    select jsonb_build_object(
      'funciones', (
        select jsonb_agg(jsonb_build_object(
          'nombre', f.nombre, 'cuerpo_esperado', p.oid is not null and md5(replace(p.prosrc, E'\r\n', E'\n')) = f.huella,
          'modo_esperado', p.oid is not null and p.prosecdef = f.definer
        ))
        from (values
          ('transferencia', 'public.resolver_transferencia_sin_clasificacion(text,bigint,text,text,uuid)', 'cb7003c7ad7ebe7c441d5f93a4920ddc', false),
          ('guardia', 'public.conciliacion_registrar_cambio_observado()', 'a2696ca917aef9ef433353f326b5f404', true)
        ) f(nombre, firma, huella, definer)
        left join pg_catalog.pg_proc p on p.oid = to_regprocedure(f.firma)
      ),
      'cambios', (
        select coalesce(jsonb_agg(jsonb_build_object(
          'sucursal', c.id_sucursal, 'variacion', c.variacion, 'clasificado', e.id_cambio is not null
        ) order by c.id), '[]'::jsonb)
        from public.conciliacion_cambio_observado c
        left join public.conciliacion_traspaso_efecto e on e.id_cambio = c.id
        where c.id_producto = v_producto and c.id > (
          select ultimo_cambio from public.conciliacion_corte_guardia where id_conteo = v_conteo_destino
        )
      )
    ) into v_diagnostico;
    raise exception 'La transferencia no tiene sus dos efectos clasificados: %', v_diagnostico;
  end if;
  v_estado := public.consultar_guardia_conciliacion(v_conteo_origen);
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 7
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 8 then
    raise exception 'Saldo incorrecto en origen: %', v_estado;
  end if;
  v_estado := public.consultar_guardia_conciliacion(v_conteo_destino);
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 4
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 4 then
    raise exception 'Saldo incorrecto en destino: %', v_estado;
  end if;

  perform pg_catalog.set_config('role', 'service_role', true);
  v_respuesta := public.crear_lotes_transferencia_atomico(
    11, jsonb_build_array(v_destino), v_admin, 'Prueba',
    jsonb_build_array(
      jsonb_build_object('id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 2),
      jsonb_build_object('id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 1)
    )
  );
  v_lote := (v_respuesta -> 'ids_lote' ->> 0)::bigint;
  perform pg_catalog.set_config('role', 'none', true);
  v_estado := public.consultar_guardia_conciliacion(v_conteo_origen);
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 4
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 5
     or (select count(*) from public.conciliacion_traspaso_efecto where clase = 'LOTE_ENVIO' and id_producto = v_producto) <> 1 then
    raise exception 'Envío del lote incorrecto: %, versión esperada: %', v_estado,
      (select not p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = '8e5d81f87791f07e1b59cafbb4f74204'
       from pg_catalog.pg_proc p where p.oid = 'public.crear_lotes_sin_clasificacion(integer,jsonb,uuid,text,jsonb)'::regprocedure);
  end if;
  v_estado := public.consultar_guardia_conciliacion(v_conteo_destino);
  if (v_estado ->> 'stock_teorico')::bigint is distinct from 4 then
    raise exception 'El lote en tránsito afectó el destino: %', v_estado;
  end if;
  perform pg_catalog.set_config('role', 'service_role', true);
  perform public.resolver_lote_transferencia_atomico(v_lote, 'RECIBIDO', v_admin, null);
  v_respuesta := public.crear_lotes_transferencia_atomico(
    11, jsonb_build_array(v_destino), v_admin, 'Prueba',
    jsonb_build_array(jsonb_build_object('id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 1))
  );
  v_lote := (v_respuesta -> 'ids_lote' ->> 0)::bigint;
  perform public.resolver_lote_transferencia_atomico(v_lote, 'RECHAZADO', v_admin, 'Prueba');
  perform pg_catalog.set_config('role', 'none', true);
  v_estado := public.consultar_guardia_conciliacion(v_conteo_origen);
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 4
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 5 then
    raise exception 'Saldo incorrecto tras rechazo: %', v_estado;
  end if;
  v_estado := public.consultar_guardia_conciliacion(v_conteo_destino);
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 7
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 7
     or (select count(*) from public.conciliacion_traspaso_efecto where clase = 'LOTE_RECIBIDO' and id_producto = v_producto) <> 1
     or (select count(*) from public.conciliacion_traspaso_efecto where clase = 'LOTE_RECHAZADO' and id_producto = v_producto) <> 1 then
    raise exception 'Saldo incorrecto tras recepción: %, versión esperada: %', v_estado,
      (select not p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = '5a101af5fe5b598d18e19821497ab262'
       from pg_catalog.pg_proc p where p.oid = 'public.resolver_lote_sin_clasificacion(bigint,text,uuid,text)'::regprocedure);
  end if;
  begin
    v_solicitud := (public.crear_solicitud_transferencia_colaborador_atomica(
      v_colaborador, 11, v_destino, 'Prueba', v_admin
    ) ->> 'id_solicitud')::bigint;
    perform public.resolver_transferencia_atomica('colaborador', v_solicitud, 'APROBADA', 'Prueba', v_admin);
    if public.consultar_guardia_conciliacion(v_conteo_origen) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS'
       or public.consultar_guardia_conciliacion(v_conteo_destino) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'El traslado con prendas físicas sin registro fue considerado verificable.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir traslado de colaborador';
  exception when sqlstate 'P0099' then null;
  end;
  begin
    update public.inventario_stock set cantidad_disponible = cantidad_disponible + 1
    where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
    update public.inventario_stock set cantidad_disponible = cantidad_disponible - 1
    where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
    if public.consultar_guardia_conciliacion(v_conteo_origen) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'Se clasificaron cambios manuales compensados.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir cambios manuales';
  exception when sqlstate 'P0099' then null;
  end;
  if has_table_privilege('service_role', 'public.conciliacion_traspaso_efecto', 'INSERT')
     or has_function_privilege('service_role', 'public.conciliacion_registrar_traspaso(bigint,integer,bigint,text,bigint,text,jsonb)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.resolver_transferencia_atomica(text,bigint,text,text,uuid)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.crear_lotes_transferencia_atomico(integer,jsonb,uuid,text,jsonb)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.resolver_lote_transferencia_atomico(bigint,text,uuid,text)', 'EXECUTE') then
    raise exception 'Los permisos de clasificación son demasiado amplios.';
  end if;
end;
$test$;
rollback;
