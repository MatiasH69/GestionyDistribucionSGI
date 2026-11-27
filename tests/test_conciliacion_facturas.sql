-- Solo Testeo; requiere las migraciones de guardia y clasificación. Todo se revierte.
begin;
do $test$
declare
  v_usuario uuid;
  v_admin uuid;
  v_producto integer;
  v_otro_producto integer;
  v_conteo bigint;
  v_otro_conteo bigint;
  v_detalle jsonb;
  v_clave uuid := gen_random_uuid();
  v_huella text := repeat('a', 64);
  v_sha text := repeat('b', 64);
  v_ruta text;
  v_folio integer;
  v_datos jsonb;
  v_resultado jsonb;
  v_estado jsonb;
  v_factura integer;
  v_diagnostico jsonb;
begin
  select id_usuario into v_usuario from public.sucursal_usuaria
  where id_suc = 11 and rol = 'usuario' and estado and id_usuario is not null;
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  if v_usuario is null or v_admin is null then
    raise exception 'Se requieren la cuenta de sucursal 11 y una cuenta admin activa.';
  end if;
  loop
    v_folio := 1700000000 + floor(random() * 100000000)::integer;
    exit when not exists (select 1 from public.factura_ingreso where correlativo_factura = v_folio);
  end loop;
  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('CONCILIACION-FACTURA-PRUEBA', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_producto;
  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('CONCILIACION-FACTURA-SIN-STOCK', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_otro_producto;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'UNICA', 10);
  v_conteo := (public.iniciar_conteo_inicial(gen_random_uuid(), 11, v_producto, 'UNICA', v_usuario) ->> 'id')::bigint;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id_colaborador', (c ->> 'id')::integer, 'cantidad', 0
  )), '[]'::jsonb) into v_detalle
  from public.conteo_inicial_conciliacion i,
       jsonb_array_elements(i.instantanea -> 'colaboradores') c where i.id = v_conteo;
  perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_usuario, 9, v_detalle);
  perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 'APROBADO', null);
  v_otro_conteo := (public.iniciar_conteo_inicial(gen_random_uuid(), 11, v_otro_producto, 'UNICA', v_usuario) ->> 'id')::bigint;
  perform public.enviar_conteo_inicial(gen_random_uuid(), v_otro_conteo, v_usuario, 0, v_detalle);
  perform public.resolver_conteo_inicial(gen_random_uuid(), v_otro_conteo, v_admin, 'APROBADO', null);

  v_ruta := format('%s/%s/%s.pdf', v_usuario, v_clave, v_sha);
  v_datos := jsonb_build_object(
    'correlativo_factura', v_folio, 'rut_proveedor', '12.345.678-5',
    'nombre_proveedor', 'Proveedor ficticio', 'id_sucursal', 11,
    'fecha_emision', '2026-01-01', 'total_impreso', 900,
    'comprobante_path', v_ruta, 'comprobante_tipo', 'application/pdf', 'comprobante_sha256', v_sha,
    'items', jsonb_build_array(
      jsonb_build_object('id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 2, 'precio_unitario', 100),
      jsonb_build_object('id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 3, 'precio_unitario', 100),
      jsonb_build_object('id_producto', v_otro_producto, 'talla', 'UNICA', 'cantidad', 4, 'precio_unitario', 100)
    )
  );
  perform public.reservar_comprobante_factura(v_clave, v_usuario, 11, v_huella, v_ruta);
  insert into storage.objects (bucket_id, name) values ('facturas-comprobantes', v_ruta);
  begin
    perform pg_catalog.set_config('role', 'service_role', true);
    perform public.registrar_factura_completa_sin_clasificacion(v_clave, v_usuario, v_huella, v_datos);
    perform pg_catalog.set_config('role', 'none', true);
    v_estado := public.consultar_guardia_conciliacion(v_conteo);
    if v_estado ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      select jsonb_build_object(
        'corte_tx', g.transaccion, 'ultimo', g.ultimo_cambio,
        'cambios', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', m.id, 'tx', m.transaccion, 'variacion', m.variacion,
            'visible_en_corte', txid_visible_in_snapshot(m.transaccion, g.instantanea_transacciones)
          ))
          from public.conciliacion_cambio_observado m
          where m.id_producto = v_producto and m.talla = 'UNICA'
        ), '[]'::jsonb)
      ) into v_diagnostico
      from public.conciliacion_corte_guardia g
      where g.id_conteo = v_conteo;
      raise exception 'Estado inesperado sin clasificación: %, diagnóstico: %', v_estado, v_diagnostico;
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir factura sin clasificación';
  exception when sqlstate 'P0099' then null;
  end;
  begin
    execute 'alter function public.registrar_factura_completa_sin_clasificacion(uuid, uuid, text, jsonb) security definer';
    perform public.registrar_factura_completa_idempotente(v_clave, v_usuario, v_huella, v_datos);
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'Se clasificó una versión no reconocida del registro de facturas.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir versión no reconocida';
  exception when sqlstate 'P0099' then null;
  end;
  begin
    update public.inventario_stock set cantidad_disponible = cantidad_disponible + 1
    where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
    update public.inventario_stock set cantidad_disponible = cantidad_disponible - 1
    where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
    perform public.registrar_factura_completa_idempotente(v_clave, v_usuario, v_huella, v_datos);
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'La factura ocultó cambios manuales anteriores en la misma transacción.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir factura y cambios manuales';
  exception when sqlstate 'P0099' then null;
  end;
  begin
    perform public.registrar_factura_completa_idempotente(v_clave, v_usuario, v_huella, v_datos);
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS' then
      raise exception 'La factura no se clasificó dentro de la transacción.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir factura de prueba';
  exception when sqlstate 'P0099' then null;
  end;
  if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'SIN_CAMBIOS'
     or exists (select 1 from public.conciliacion_factura_efecto
                where id_producto in (v_producto, v_otro_producto)) then
    raise exception 'Una factura revertida dejó efectos clasificados.';
  end if;
  perform pg_catalog.set_config('role', 'service_role', true);
  v_resultado := public.registrar_factura_completa_idempotente(v_clave, v_usuario, v_huella, v_datos);
  perform pg_catalog.set_config('role', 'none', true);
  if public.registrar_factura_completa_idempotente(v_clave, v_usuario, v_huella, v_datos) is distinct from v_resultado then
    raise exception 'El reintento de factura no fue idempotente.';
  end if;
  v_factura := (v_resultado ->> 'id_factura')::integer;
  if (select count(*) from public.conciliacion_factura_efecto where id_factura = v_factura) <> 2 then
    raise exception 'La factura no tiene un efecto clasificado por prenda.';
  end if;
  v_estado := public.consultar_guardia_conciliacion(v_conteo);
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_inicial')::bigint is distinct from 9
     or (v_estado ->> 'variacion_facturas')::bigint is distinct from 5
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 14
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 15
     or (v_estado ->> 'diferencia_stock')::bigint is distinct from 1 then
    raise exception 'El saldo después de la factura es incorrecto: %', v_estado;
  end if;
  v_estado := public.consultar_guardia_conciliacion(v_otro_conteo);
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 4
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 4
     or (v_estado ->> 'diferencia_stock')::bigint is distinct from 0 then
    raise exception 'No se clasificó la creación de stock de la factura: %', v_estado;
  end if;
  begin
    update public.inventario_stock set cantidad_disponible = cantidad_disponible + 1
    where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
    update public.inventario_stock set cantidad_disponible = cantidad_disponible - 1
    where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'Un cambio manual revertido en la misma transacción fue considerado verificable.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir cambios manuales';
  exception when sqlstate 'P0099' then null;
  end;
  if has_table_privilege('service_role', 'public.conciliacion_factura_efecto', 'INSERT')
     or has_function_privilege('authenticated', 'public.registrar_factura_completa_idempotente(uuid,uuid,text,jsonb)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.registrar_factura_completa_sin_clasificacion(uuid,uuid,text,jsonb)', 'EXECUTE') then
    raise exception 'Los permisos de la clasificación son demasiado amplios.';
  end if;
end;
$test$;
rollback;
