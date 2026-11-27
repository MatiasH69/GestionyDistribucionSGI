-- Solo Testeo; requiere las etapas de conciliación hasta anulaciones.
begin;
do $test$
declare
  v_admin uuid;
  v_producto integer;
  v_sin_stock integer;
  v_factura integer;
  v_folio integer;
  v_conteo bigint;
  v_otro_conteo bigint;
  v_detalle jsonb;
  v_solicitud integer;
  v_argumentos jsonb;
  v_respuesta jsonb;
  v_estado jsonb;
  v_clave uuid := gen_random_uuid();
  v_diagnostico jsonb;
begin
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  if v_admin is null then raise exception 'Se requiere un administrador activo.'; end if;
  loop
    v_folio := 1700000000 + floor(random() * 100000000)::integer;
    exit when not exists (select 1 from public.factura_ingreso where correlativo_factura = v_folio);
  end loop;
  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('CONCILIACION-ANULACION-PRUEBA', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_producto;
  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('CONCILIACION-ANULACION-INSUFICIENTE', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_sin_stock;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'UNICA', 10), (11, v_sin_stock, 'UNICA', 2);
  insert into public.factura_ingreso (correlativo_factura, rut_proveedor, nombre_proveedor, id_sucursal, id_usuario_registra)
  values (v_folio, '12.345.678-5', 'Proveedor ficticio', 11, v_admin)
  returning id_factura into v_factura;
  insert into public.detalle_factura (id_factura, id_producto, talla, cantidad)
  values (v_factura, v_producto, 'UNICA', 2), (v_factura, v_producto, 'UNICA', 3),
         (v_factura, v_sin_stock, 'UNICA', 4);
  v_conteo := (public.iniciar_conteo_inicial(gen_random_uuid(), 11, v_producto, 'UNICA', v_admin) ->> 'id')::bigint;
  select coalesce(jsonb_agg(jsonb_build_object('id_colaborador', (c ->> 'id')::integer, 'cantidad', 0)), '[]'::jsonb)
  into v_detalle from public.conteo_inicial_conciliacion i, jsonb_array_elements(i.instantanea -> 'colaboradores') c
  where i.id = v_conteo;
  perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 9, v_detalle);
  perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 'APROBADO', null);
  v_otro_conteo := (public.iniciar_conteo_inicial(gen_random_uuid(), 11, v_sin_stock, 'UNICA', v_admin) ->> 'id')::bigint;
  perform public.enviar_conteo_inicial(gen_random_uuid(), v_otro_conteo, v_admin, 2, v_detalle);
  perform public.resolver_conteo_inicial(gen_random_uuid(), v_otro_conteo, v_admin, 'APROBADO', null);
  v_solicitud := (public.solicitar_anulacion_factura_atomica(v_factura, v_admin, 'Prueba') ->> 'id_solicitud')::integer;

  begin
    perform public.resolver_anulacion_factura_atomica(v_solicitud, 'RECHAZADA', 'Prueba', v_admin);
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'SIN_CAMBIOS' then
      raise exception 'Una solicitud rechazada alteró el saldo.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir rechazo';
  exception when sqlstate 'P0099' then null;
  end;
  begin
    execute 'alter function public.resolver_anulacion_sin_clasificacion(integer,text,text,uuid) security definer';
    perform public.resolver_anulacion_factura_atomica(v_solicitud, 'APROBADA', 'Prueba', v_admin);
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'Se clasificó una versión no reconocida de la anulación.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir versión no reconocida';
  exception when sqlstate 'P0099' then null;
  end;
  v_argumentos := jsonb_build_object(
    'p_id_solicitud', v_solicitud, 'p_estado', 'APROBADA',
    'p_observacion_resolucion', 'Prueba', 'p_id_usuario_resuelve', v_admin
  );
  perform pg_catalog.set_config('role', 'service_role', true);
  v_respuesta := public.ejecutar_operacion_idempotente(v_clave, v_admin, 'resolver_anulacion', repeat('a', 64), v_argumentos);
  if public.ejecutar_operacion_idempotente(v_clave, v_admin, 'resolver_anulacion', repeat('a', 64), v_argumentos)
     is distinct from v_respuesta then
    raise exception 'El reintento de la anulación no fue idempotente.';
  end if;
  perform pg_catalog.set_config('role', 'none', true);
  if jsonb_array_length(v_respuesta -> 'warnings') <> 1
     or (select count(*) from public.conciliacion_anulacion_efecto where id_producto = v_producto) <> 1 then
    select jsonb_build_object(
      'funciones', (
        select jsonb_agg(jsonb_build_object(
          'nombre', f.nombre, 'cuerpo_esperado', p.oid is not null and md5(replace(p.prosrc, E'\r\n', E'\n')) = f.huella,
          'modo_esperado', p.oid is not null and p.prosecdef = f.definer
        ))
        from (values
          ('anulacion', 'public.resolver_anulacion_sin_clasificacion(integer,text,text,uuid)', '38bfdc08364364d04847c364394f0efd', false),
          ('guardia', 'public.conciliacion_registrar_cambio_observado()', 'a2696ca917aef9ef433353f326b5f404', true)
        ) f(nombre, firma, huella, definer)
        left join pg_catalog.pg_proc p on p.oid = to_regprocedure(f.firma)
      ),
      'revisiones', (
        select coalesce(jsonb_agg(jsonb_build_object(
          'cantidad', r.cantidad_revertida,
          'transaccion_esperada', r.xmin::text::bigint = mod(txid_current(), 4294967296::bigint)
        )), '[]'::jsonb)
        from public.anulacion_factura_detalle_revision r where r.id_solicitud = v_solicitud
      )
    ) into v_diagnostico;
    raise exception 'Efecto de anulación incorrecto: %, diagnóstico: %', v_respuesta, v_diagnostico;
  end if;
  v_estado := public.consultar_guardia_conciliacion(v_conteo);
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 4
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 5
     or (v_estado ->> 'diferencia_stock')::bigint is distinct from 1 then
    raise exception 'Saldo incorrecto tras anulación: %', v_estado;
  end if;
  if public.consultar_guardia_conciliacion(v_otro_conteo) ->> 'estado' is distinct from 'SIN_CAMBIOS'
     or (select cantidad_disponible from public.inventario_stock
         where id_sucursal = 11 and id_producto = v_sin_stock and talla = 'UNICA') <> 2
     or exists (select 1 from public.conciliacion_anulacion_efecto where id_producto = v_sin_stock) then
    raise exception 'El ítem sin stock fue descontado o clasificado.';
  end if;
  begin
    update public.inventario_stock set cantidad_disponible = cantidad_disponible + 1
    where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
    update public.inventario_stock set cantidad_disponible = cantidad_disponible - 1
    where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'Se clasificaron cambios manuales compensados.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir cambios manuales';
  exception when sqlstate 'P0099' then null;
  end;
  if has_table_privilege('service_role', 'public.conciliacion_anulacion_efecto', 'INSERT')
     or has_function_privilege('authenticated', 'public.resolver_anulacion_factura_atomica(integer,text,text,uuid)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.resolver_anulacion_sin_clasificacion(integer,text,text,uuid)', 'EXECUTE') then
    raise exception 'Los permisos de anulación son demasiado amplios.';
  end if;
end;
$test$;
rollback;
