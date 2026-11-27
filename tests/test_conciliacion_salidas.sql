-- Solo Testeo; requiere las etapas de guardia, facturas, entregas y salidas.
begin;
do $test$
declare
  v_usuario uuid;
  v_admin uuid;
  v_producto integer;
  v_colaborador integer;
  v_conteo bigint;
  v_detalle jsonb;
  v_estado jsonb;
  v_dotacion jsonb;
  v_clave uuid := gen_random_uuid();
  v_argumentos jsonb;
  v_respuesta jsonb;
  v_diagnostico jsonb;
begin
  select id_usuario into v_usuario from public.sucursal_usuaria
  where id_suc = 11 and rol = 'usuario' and estado and id_usuario is not null;
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  if v_usuario is null or v_admin is null then
    raise exception 'Se requieren la cuenta de sucursal 11 y una cuenta admin activa.';
  end if;
  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('CONCILIACION-SALIDA-PRUEBA', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_producto;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'UNICA', 10);
  insert into public.colaborador (
    rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal
  ) values (
    'CS-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 15),
    'Salida', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11
  ) returning id_colaborador into v_colaborador;
  insert into public.colaborador_stock_dotacion (id_colaborador, id_producto, talla, cantidad_en_uso)
  values (v_colaborador, v_producto, 'UNICA', 3);

  v_conteo := (public.iniciar_conteo_inicial(gen_random_uuid(), 11, v_producto, 'UNICA', v_usuario) ->> 'id')::bigint;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id_colaborador', (c ->> 'id')::integer,
    'cantidad', case when (c ->> 'id')::integer = v_colaborador then 2 else 0 end
  )), '[]'::jsonb) into v_detalle
  from public.conteo_inicial_conciliacion i, jsonb_array_elements(i.instantanea -> 'colaboradores') c
  where i.id = v_conteo;
  perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_usuario, 9, v_detalle);
  perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 'APROBADO', null);

  v_argumentos := jsonb_build_object(
    'p_origen', 'inventario', 'p_id_colaborador', null, 'p_id_usuario', v_usuario,
    'p_id_producto', v_producto, 'p_talla', 'UNICA', 'p_cantidad', 2,
    'p_id_sucursal', 11, 'p_tipo_salida', 'Merma por desgaste'
  );
  begin
    execute 'alter function public.registrar_stock_out_atomico(text, integer, uuid, integer, text, integer, integer, text) security definer';
    perform public.ejecutar_operacion_idempotente(gen_random_uuid(), v_usuario, 'salida', repeat('a', 64), v_argumentos);
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'Se clasificó una versión no reconocida de la salida.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir versión no reconocida';
  exception when sqlstate 'P0099' then null;
  end;
  perform pg_catalog.set_config('role', 'service_role', true);
  v_respuesta := public.ejecutar_operacion_idempotente(v_clave, v_usuario, 'salida', repeat('b', 64), v_argumentos);
  if public.ejecutar_operacion_idempotente(v_clave, v_usuario, 'salida', repeat('b', 64), v_argumentos)
     is distinct from v_respuesta then
    raise exception 'El reintento de salida no fue idempotente.';
  end if;
  perform pg_catalog.set_config('role', 'none', true);
  v_estado := public.consultar_guardia_conciliacion(v_conteo);
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 7
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 8 then
    select jsonb_build_object(
      'funciones', (
        select jsonb_agg(jsonb_build_object(
          'nombre', f.nombre,
          'cuerpo_esperado', p.oid is not null and md5(replace(p.prosrc, E'\r\n', E'\n')) = f.huella,
          'modo_esperado', p.oid is not null and p.prosecdef = f.definer
        ) order by f.nombre)
        from (values
          ('envoltorio_original',
           'public.registrar_salida_stock_sin_clasificacion(text,integer,uuid,integer,text,integer,integer,text)',
           '0bda7935f894ac3a760cd43037775361', false),
          ('salida_atomica', 'public.registrar_stock_out_atomico(text,integer,uuid,integer,text,integer,integer,text)',
           '5cad39e45f22614a2f7304a472963fec', false),
          ('validacion_dotacion', 'public.validar_colaborador_activo_para_dotacion()',
           'bf915302218a56998756d241a523788d', false),
          ('trazabilidad', 'public.completar_trazabilidad_salida_stock()',
           '3a41189b6e025564d9a817d141b9452a', false),
          ('guardia', 'public.conciliacion_registrar_cambio_observado()',
           'a2696ca917aef9ef433353f326b5f404', true)
        ) f(nombre, firma, huella, definer)
        left join pg_catalog.pg_proc p on p.oid = to_regprocedure(f.firma)
      ),
      'cambios', (
        select coalesce(jsonb_agg(jsonb_build_object(
          'id', m.id, 'componente', m.componente, 'variacion', m.variacion,
          'clasificado', e.id_cambio is not null
        ) order by m.id), '[]'::jsonb)
        from public.conciliacion_cambio_observado m
        left join public.conciliacion_salida_efecto e on e.id_cambio = m.id
        where m.id_producto = v_producto and m.talla = 'UNICA'
          and m.transaccion = txid_current()
      ),
      'salidas', (
        select coalesce(jsonb_agg(jsonb_build_object(
          'tipo', s.tipo_salida, 'cantidad', s.cantidad,
          'usuario_esperado', s.id_usuario = v_usuario,
          'transaccion_esperada', s.xmin::text::bigint = mod(txid_current(), 4294967296::bigint)
        )), '[]'::jsonb)
        from public.salida_stock s where s.id_producto = v_producto and s.talla = 'UNICA'
      )
    ) into v_diagnostico;
    raise exception 'La merma de inventario no se clasificó correctamente: %, diagnóstico: %', v_estado, v_diagnostico;
  end if;

  v_argumentos := jsonb_build_object(
    'p_origen', 'dotacion', 'p_id_colaborador', v_colaborador, 'p_id_usuario', v_usuario,
    'p_id_producto', v_producto, 'p_talla', 'UNICA', 'p_cantidad', 1,
    'p_id_sucursal', 11, 'p_tipo_salida', 'Devolucion conforme a Stock'
  );
  perform public.ejecutar_operacion_idempotente(gen_random_uuid(), v_usuario, 'salida', repeat('c', 64), v_argumentos);
  v_argumentos := jsonb_set(v_argumentos, '{p_tipo_salida}', '"Renuncia sin devolucion"'::jsonb);
  perform public.ejecutar_operacion_idempotente(gen_random_uuid(), v_usuario, 'salida', repeat('d', 64), v_argumentos);
  v_estado := public.consultar_guardia_conciliacion(v_conteo);
  select elemento into v_dotacion from jsonb_array_elements(v_estado -> 'dotacion') elemento
  where (elemento ->> 'id_colaborador')::integer = v_colaborador;
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 8
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 9
     or (v_estado ->> 'diferencia_stock')::bigint is distinct from 1
     or (v_dotacion ->> 'teorica')::bigint is distinct from 0
     or (v_dotacion ->> 'sistema')::bigint is distinct from 1
     or (v_dotacion ->> 'diferencia')::bigint is distinct from 1
     or (select count(*) from public.conciliacion_salida_efecto where id_producto = v_producto) <> 4 then
    raise exception 'Saldos de mermas y devolución incorrectos: %', v_estado;
  end if;

  begin
    update public.inventario_stock set cantidad_disponible = cantidad_disponible + 1
    where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
    update public.inventario_stock set cantidad_disponible = cantidad_disponible - 1
    where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'Los cambios manuales fueron considerados verificables.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir cambios manuales';
  exception when sqlstate 'P0099' then null;
  end;
  perform public.ejecutar_operacion_idempotente(gen_random_uuid(), v_usuario, 'salida', repeat('e', 64), v_argumentos);
  if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'SALDO_TEORICO_NEGATIVO' then
    raise exception 'La dotación física teórica negativa fue considerada verificable.';
  end if;
  if has_table_privilege('service_role', 'public.conciliacion_salida_efecto', 'INSERT')
     or has_function_privilege('authenticated', 'public.registrar_salida_stock_trazable_atomico(text,integer,uuid,integer,text,integer,integer,text)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.registrar_salida_stock_sin_clasificacion(text,integer,uuid,integer,text,integer,integer,text)', 'EXECUTE') then
    raise exception 'Los permisos de clasificación son demasiado amplios.';
  end if;
end;
$test$;
rollback;
