-- Solo Testeo; requiere la guardia y las clasificaciones de facturas.
begin;
do $test$
declare
  v_admin uuid;
  v_producto integer;
  v_nuevo integer;
  v_folio integer;
  v_conteo bigint;
  v_otro_conteo bigint;
  v_detalle jsonb;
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
  values ('CONCILIACION-FACTURA-ANTERIOR', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_producto;
  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('CONCILIACION-FACTURA-ANTERIOR-NUEVO', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_nuevo;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'UNICA', 10);
  v_conteo := (public.iniciar_conteo_inicial(gen_random_uuid(), 11, v_producto, 'UNICA', v_admin) ->> 'id')::bigint;
  select coalesce(jsonb_agg(jsonb_build_object('id_colaborador', (c ->> 'id')::integer, 'cantidad', 0)), '[]'::jsonb)
  into v_detalle from public.conteo_inicial_conciliacion i, jsonb_array_elements(i.instantanea -> 'colaboradores') c
  where i.id = v_conteo;
  perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 9, v_detalle);
  perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 'APROBADO', null);
  v_otro_conteo := (public.iniciar_conteo_inicial(gen_random_uuid(), 11, v_nuevo, 'UNICA', v_admin) ->> 'id')::bigint;
  perform public.enviar_conteo_inicial(gen_random_uuid(), v_otro_conteo, v_admin, 0, v_detalle);
  perform public.resolver_conteo_inicial(gen_random_uuid(), v_otro_conteo, v_admin, 'APROBADO', null);
  v_argumentos := jsonb_build_object(
    'p_correlativo_factura', v_folio, 'p_rut_proveedor', '12.345.678-5',
    'p_nombre_proveedor', 'Proveedor ficticio', 'p_id_sucursal', 11, 'p_id_usuario_registra', v_admin,
    'p_items', jsonb_build_array(
      jsonb_build_object('id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 2),
      jsonb_build_object('id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 3),
      jsonb_build_object('id_producto', v_nuevo, 'talla', 'UNICA', 'cantidad', 4)
    )
  );
  begin
    execute 'alter function public.registrar_factura_ingreso_sin_clasificacion(integer,text,text,integer,uuid,jsonb) security definer';
    perform public.ejecutar_operacion_idempotente(gen_random_uuid(), v_admin, 'factura', repeat('a', 64), v_argumentos);
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'Se clasificó una versión no reconocida de la factura anterior.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir versión no reconocida';
  exception when sqlstate 'P0099' then null;
  end;
  perform pg_catalog.set_config('role', 'service_role', true);
  v_respuesta := public.ejecutar_operacion_idempotente(v_clave, v_admin, 'factura', repeat('b', 64), v_argumentos);
  if public.ejecutar_operacion_idempotente(v_clave, v_admin, 'factura', repeat('b', 64), v_argumentos)
     is distinct from v_respuesta then
    raise exception 'El reintento de factura no fue idempotente.';
  end if;
  perform pg_catalog.set_config('role', 'none', true);
  if (select count(*) from public.conciliacion_factura_efecto where id_factura = (v_respuesta ->> 'id_factura')::integer) <> 2 then
    select jsonb_build_object(
      'funciones', (
        select jsonb_agg(jsonb_build_object(
          'nombre', f.nombre, 'cuerpo_esperado', p.oid is not null and md5(replace(p.prosrc, E'\r\n', E'\n')) = f.huella,
          'modo_esperado', p.oid is not null and p.prosecdef = f.definer
        ))
        from (values
          ('factura_anterior', 'public.registrar_factura_ingreso_sin_clasificacion(integer,text,text,integer,uuid,jsonb)', 'fe1061e06957c87bc2c2ffbf1ba4d305', false),
          ('guardia', 'public.conciliacion_registrar_cambio_observado()', 'a2696ca917aef9ef433353f326b5f404', true)
        ) f(nombre, firma, huella, definer)
        left join pg_catalog.pg_proc p on p.oid = to_regprocedure(f.firma)
      )
    ) into v_diagnostico;
    raise exception 'La factura anterior no tiene sus dos efectos clasificados: %', v_diagnostico;
  end if;
  v_estado := public.consultar_guardia_conciliacion(v_conteo);
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 14
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 15
     or (v_estado ->> 'diferencia_stock')::bigint is distinct from 1 then
    raise exception 'Saldo incorrecto tras factura anterior: %', v_estado;
  end if;
  v_estado := public.consultar_guardia_conciliacion(v_otro_conteo);
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 4
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 4 then
    raise exception 'No se clasificó la creación de stock de la factura anterior: %', v_estado;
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
  if has_table_privilege('service_role', 'public.conciliacion_factura_efecto', 'INSERT')
     or has_function_privilege('authenticated', 'public.registrar_factura_ingreso_atomica(integer,text,text,integer,uuid,jsonb)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.registrar_factura_ingreso_sin_clasificacion(integer,text,text,integer,uuid,jsonb)', 'EXECUTE') then
    raise exception 'Los permisos de factura son demasiado amplios.';
  end if;
end;
$test$;
rollback;
