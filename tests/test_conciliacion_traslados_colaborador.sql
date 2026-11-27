-- Solo Testeo; requiere las etapas de conciliación y trazabilidad de traslados.
begin;
do $test$
declare
  v_admin uuid;
  v_destino integer;
  v_producto integer;
  v_sin_corte integer;
  v_cero integer;
  v_igual integer;
  v_diferente integer;
  v_sin_registro integer;
  v_conteo_viejo bigint;
  v_conteo_origen bigint;
  v_conteo_destino bigint;
  v_conteo_sin_origen bigint;
  v_cero_origen bigint;
  v_cero_destino bigint;
  v_conteo bigint;
  v_sucursal integer;
  v_etapa integer;
  v_colaborador integer;
  v_detalle jsonb;
  v_solicitud bigint;
  v_respuesta jsonb;
  v_argumentos jsonb;
  v_estado jsonb;
  v_clave uuid := gen_random_uuid();
  v_diagnostico jsonb;
begin
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  select id_suc into v_destino from public.sucursal_usuaria where estado and id_suc <> 11 limit 1;
  if v_admin is null or v_destino is null then
    raise exception 'Se requieren un administrador y otra sucursal activa.';
  end if;
  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('CONCILIACION-TRASLADO-CORTE', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_producto;
  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('CONCILIACION-TRASLADO-SIN-CORTE', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_sin_corte;
  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('CONCILIACION-TRASLADO-CERO', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_cero;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'UNICA', 5), (v_destino, v_producto, 'UNICA', 0);
  insert into public.colaborador (rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal)
  values ('CC-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 15),
          'Igual', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11)
  returning id_colaborador into v_igual;
  insert into public.colaborador (rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal)
  values ('CC-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 15),
          'Diferente', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11)
  returning id_colaborador into v_diferente;
  insert into public.colaborador (rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal)
  values ('CC-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 15),
          'SinRegistro', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11)
  returning id_colaborador into v_sin_registro;
  insert into public.colaborador_stock_dotacion (id_colaborador, id_producto, talla, cantidad_en_uso)
  values (v_igual, v_producto, 'UNICA', 3), (v_diferente, v_producto, 'UNICA', 2),
         (v_igual, v_sin_corte, 'UNICA', 1);

  foreach v_sucursal in array array[11, 11, v_destino] loop
    v_conteo := (public.iniciar_conteo_inicial(gen_random_uuid(), v_sucursal, v_producto, 'UNICA', v_admin) ->> 'id')::bigint;
    select coalesce(jsonb_agg(jsonb_build_object(
      'id_colaborador', (c ->> 'id')::integer,
      'cantidad', case (c ->> 'id')::integer
        when v_igual then 3 when v_diferente then 1 when v_sin_registro then 1 else 0 end
    )), '[]'::jsonb) into v_detalle
    from public.conteo_inicial_conciliacion i, jsonb_array_elements(i.instantanea -> 'colaboradores') c
    where i.id = v_conteo;
    perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_admin,
      case when v_sucursal = 11 then 5 else 0 end, v_detalle);
    perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 'APROBADO', null);
    if v_sucursal = v_destino then
      v_conteo_destino := v_conteo;
    elsif v_conteo_viejo is null then
      v_conteo_viejo := v_conteo;
    else
      v_conteo_origen := v_conteo;
    end if;
  end loop;
  for v_etapa in 1..2 loop
    v_colaborador := case when v_etapa = 1 then v_diferente else v_sin_registro end;
    v_solicitud := (public.crear_solicitud_transferencia_colaborador_atomica(v_colaborador, 11, v_destino, 'Prueba', v_admin) ->> 'id_solicitud')::bigint;
    perform public.resolver_transferencia_atomica('colaborador', v_solicitud, 'APROBADA', 'Prueba', v_admin);
    if public.consultar_guardia_conciliacion(v_conteo_origen) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS'
       or public.consultar_guardia_conciliacion(v_conteo_destino) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'El traslado con diferencia física fue considerado verificable en la etapa %.', v_etapa;
    end if;
    foreach v_sucursal in array array[11, v_destino] loop
      v_conteo := (public.iniciar_conteo_inicial(gen_random_uuid(), v_sucursal, v_producto, 'UNICA', v_admin) ->> 'id')::bigint;
      select coalesce(jsonb_agg(jsonb_build_object(
        'id_colaborador', (c ->> 'id')::integer,
        'cantidad', case (c ->> 'id')::integer
          when v_igual then 3 when v_diferente then 2 when v_sin_registro then 1 else 0 end
      )), '[]'::jsonb) into v_detalle
      from public.conteo_inicial_conciliacion i, jsonb_array_elements(i.instantanea -> 'colaboradores') c
      where i.id = v_conteo;
      perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_admin,
        case when v_sucursal = 11 then 5 else 0 end, v_detalle);
      perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 'APROBADO', null);
      if v_sucursal = 11 then v_conteo_origen := v_conteo;
      else v_conteo_destino := v_conteo; end if;
    end loop;
  end loop;

  foreach v_sucursal in array array[11, v_destino] loop
    v_conteo := (public.iniciar_conteo_inicial(gen_random_uuid(), v_sucursal, v_cero, 'UNICA', v_admin) ->> 'id')::bigint;
    select coalesce(jsonb_agg(jsonb_build_object('id_colaborador', (c ->> 'id')::integer, 'cantidad', 0)), '[]'::jsonb)
    into v_detalle from public.conteo_inicial_conciliacion i, jsonb_array_elements(i.instantanea -> 'colaboradores') c
    where i.id = v_conteo;
    perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 0, v_detalle);
    perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 'APROBADO', null);
    if v_sucursal = 11 then v_cero_origen := v_conteo;
    else v_cero_destino := v_conteo; end if;
  end loop;
  v_conteo_sin_origen := (public.iniciar_conteo_inicial(gen_random_uuid(), v_destino, v_sin_corte, 'UNICA', v_admin) ->> 'id')::bigint;
  select coalesce(jsonb_agg(jsonb_build_object('id_colaborador', (c ->> 'id')::integer, 'cantidad', 0)), '[]'::jsonb)
  into v_detalle from public.conteo_inicial_conciliacion i, jsonb_array_elements(i.instantanea -> 'colaboradores') c
  where i.id = v_conteo_sin_origen;
  perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo_sin_origen, v_admin, 0, v_detalle);
  perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo_sin_origen, v_admin, 'APROBADO', null);

  v_solicitud := (public.crear_solicitud_transferencia_stock_atomica(11, v_destino, v_producto, 'UNICA', 1, 'Prueba', v_admin) ->> 'id_solicitud')::bigint;
  perform public.resolver_transferencia_atomica('stock', v_solicitud, 'APROBADA', 'Prueba', v_admin);
  v_solicitud := (public.crear_solicitud_transferencia_colaborador_atomica(v_igual, 11, v_destino, 'Prueba', v_admin) ->> 'id_solicitud')::bigint;
  v_argumentos := jsonb_build_object(
    'p_tipo', 'colaborador', 'p_id_solicitud', v_solicitud, 'p_estado', 'APROBADA',
    'p_observacion_resolucion', 'Prueba', 'p_id_usuario', v_admin
  );
  perform pg_catalog.set_config('role', 'service_role', true);
  v_respuesta := public.ejecutar_operacion_idempotente(v_clave, v_admin, 'resolver_transferencia', repeat('a', 64), v_argumentos);
  if public.ejecutar_operacion_idempotente(v_clave, v_admin, 'resolver_transferencia', repeat('a', 64), v_argumentos)
     is distinct from v_respuesta then
    raise exception 'El reintento de traslado no fue idempotente.';
  end if;
  perform pg_catalog.set_config('role', 'none', true);
  v_estado := public.consultar_guardia_conciliacion(v_conteo_origen);
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS' then
    select jsonb_build_object(
      'funciones', (
        select jsonb_agg(jsonb_build_object(
          'nombre', f.nombre, 'cuerpo_esperado', p.oid is not null and md5(replace(p.prosrc, E'\r\n', E'\n')) = f.huella,
          'modo_esperado', p.oid is not null and p.prosecdef = f.definer
        ))
        from (values
          ('envoltorio', 'public.resolver_transferencia_sin_corte_traslado(text,bigint,text,text,uuid)', '7066c7d7090ec4d45d945d957e4ee501', true),
          ('transferencia', 'public.resolver_transferencia_sin_clasificacion(text,bigint,text,text,uuid)', 'cb7003c7ad7ebe7c441d5f93a4920ddc', false),
          ('trazabilidad', 'public.registrar_dotacion_trasladada()', 'e561986a8c7e939320f13b9c01bc509e', false),
          ('consulta', 'public.consultar_guardia_conciliacion(bigint)', '1e806a8f6289406287866bc80f0c650c', false),
          ('guardia', 'public.conciliacion_registrar_cambio_observado()', 'a2696ca917aef9ef433353f326b5f404', true)
        ) f(nombre, firma, huella, definer)
        left join pg_catalog.pg_proc p on p.oid = to_regprocedure(f.firma)
      ),
      'efectos', (select count(*) from public.conciliacion_traslado_corte where id_conteo in (v_conteo_origen, v_conteo_destino))
    ) into v_diagnostico;
    raise exception 'No se clasificó el traslado con dotación coincidente: %, diagnóstico: %', v_estado, v_diagnostico;
  end if;
  if (select (d ->> 'teorica')::bigint from jsonb_array_elements(v_estado -> 'dotacion') d
      where (d ->> 'id_colaborador')::integer = v_igual) is distinct from 0 then
    raise exception 'Dotación teórica incorrecta en origen: %', v_estado;
  end if;
  v_estado := public.consultar_guardia_conciliacion(v_conteo_destino);
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (select (d ->> 'teorica')::bigint from jsonb_array_elements(v_estado -> 'dotacion') d
         where (d ->> 'id_colaborador')::integer = v_igual) is distinct from 3 then
    raise exception 'Dotación teórica incorrecta en destino: %', v_estado;
  end if;
  if public.consultar_guardia_conciliacion(v_conteo_viejo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS'
     or public.consultar_guardia_conciliacion(v_conteo_sin_origen) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
    raise exception 'Se consideró verificable un corte antiguo o sin corte de origen.';
  end if;
  if public.consultar_guardia_conciliacion(v_cero_origen) ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or public.consultar_guardia_conciliacion(v_cero_destino) ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS' then
    raise exception 'No se clasificó el traslado sin dotación física ni registrada.';
  end if;
  begin
    v_solicitud := (public.crear_solicitud_transferencia_stock_atomica(11, v_destino, v_producto, 'UNICA', 1, 'Prueba', v_admin) ->> 'id_solicitud')::bigint;
    perform public.resolver_transferencia_atomica('stock', v_solicitud, 'APROBADA', 'Prueba', v_admin);
    v_estado := public.consultar_guardia_conciliacion(v_conteo_origen);
    if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
       or (v_estado ->> 'stock_teorico')::bigint is distinct from 3 then
      raise exception 'La transferencia de stock dejó de clasificarse: %', v_estado;
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir transferencia de stock';
  exception when sqlstate 'P0099' then null;
  end;
  if has_table_privilege('service_role', 'public.conciliacion_traslado_corte', 'INSERT')
     or has_function_privilege('authenticated', 'public.resolver_transferencia_atomica(text,bigint,text,text,uuid)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.resolver_transferencia_sin_corte_traslado(text,bigint,text,text,uuid)', 'EXECUTE') then
    raise exception 'Los permisos de traslado son demasiado amplios.';
  end if;
end;
$test$;
rollback;
