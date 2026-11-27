-- Solo Testeo; requiere las migraciones de guardia, facturas y entregas. Se revierte.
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
  values ('CONCILIACION-ENTREGA-PRUEBA', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_producto;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'UNICA', 10);
  insert into public.colaborador (
    rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal
  ) values (
    'CE-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 15),
    'Entrega', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11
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
    'p_id_colaborador', v_colaborador, 'p_id_usuario_despacha', v_usuario,
    'p_id_sucursal', 11, 'p_motivo', 'Prueba',
    'p_items', jsonb_build_array(jsonb_build_object('id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 2))
  );
  begin
    execute 'alter function public.registrar_entrega_masiva_atomica(integer, jsonb, uuid, integer) security definer';
    perform public.ejecutar_operacion_idempotente(gen_random_uuid(), v_usuario, 'entrega', repeat('a', 64), v_argumentos);
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'Se clasificó una versión no reconocida de la operación.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir versión no reconocida';
  exception when sqlstate 'P0099' then null;
  end;
  begin
    update public.inventario_stock set cantidad_disponible = cantidad_disponible + 1
    where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
    update public.inventario_stock set cantidad_disponible = cantidad_disponible - 1
    where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
    perform public.ejecutar_operacion_idempotente(gen_random_uuid(), v_usuario, 'entrega', repeat('a', 64), v_argumentos);
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
      raise exception 'La entrega ocultó cambios manuales en la misma transacción.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir cambios y entrega';
  exception when sqlstate 'P0099' then null;
  end;

  perform pg_catalog.set_config('role', 'service_role', true);
  v_respuesta := public.ejecutar_operacion_idempotente(v_clave, v_usuario, 'entrega', repeat('b', 64), v_argumentos);
  if public.ejecutar_operacion_idempotente(v_clave, v_usuario, 'entrega', repeat('b', 64), v_argumentos)
     is distinct from v_respuesta then
    raise exception 'El reintento de entrega no fue idempotente.';
  end if;
  perform pg_catalog.set_config('role', 'none', true);
  if (select count(*) from public.conciliacion_entrega_efecto
      where id_entrega = (v_respuesta ->> 'id_entrega')::integer) <> 2 then
    select jsonb_build_object(
      'funciones', (
        select jsonb_agg(jsonb_build_object(
          'nombre', f.nombre,
          'cuerpo_esperado', p.oid is not null
            and md5(replace(p.prosrc, E'\r\n', E'\n')) = f.huella,
          'modo_esperado', p.oid is not null and p.prosecdef = f.definer
        ) order by f.nombre)
        from (values
          ('envoltorio_original',
           'public.registrar_entrega_masiva_sin_clasificacion(integer,jsonb,uuid,integer,text)',
           '46d097b8bce37c164b7e1e04a313d0ee', false),
          ('entrega_atomica', 'public.registrar_entrega_masiva_atomica(integer,jsonb,uuid,integer)',
           '94557e54f0967ebf2dfd9228a75cfe02', false),
          ('validacion_dotacion', 'public.validar_colaborador_activo_para_dotacion()',
           'bf915302218a56998756d241a523788d', false),
          ('guardia', 'public.conciliacion_registrar_cambio_observado()',
           'a2696ca917aef9ef433353f326b5f404', true)
        ) f(nombre, firma, huella, definer)
        left join pg_catalog.pg_proc p on p.oid = to_regprocedure(f.firma)
      ),
      'ultimo_cambio_en_corte', (select ultimo_cambio from public.conciliacion_corte_guardia where id_conteo = v_conteo),
      'cambios', (
        select coalesce(jsonb_agg(jsonb_build_object(
          'id', m.id, 'componente', m.componente, 'variacion', m.variacion,
          'sucursal_esperada', m.id_sucursal = 11,
          'colaborador_esperado', m.id_colaborador = v_colaborador,
          'clasificado', e.id_cambio is not null
        ) order by m.id), '[]'::jsonb)
        from public.conciliacion_cambio_observado m
        left join public.conciliacion_entrega_efecto e on e.id_cambio = m.id
        where m.id_producto = v_producto and m.talla = 'UNICA'
          and m.transaccion = txid_current()
      )
    ) into v_diagnostico;
    raise exception 'La entrega no tiene sus dos efectos clasificados; diagnóstico: %', v_diagnostico;
  end if;
  v_estado := public.consultar_guardia_conciliacion(v_conteo);
  select elemento into v_dotacion from jsonb_array_elements(v_estado -> 'dotacion') elemento
  where (elemento ->> 'id_colaborador')::integer = v_colaborador;
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 7
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 8
     or (v_estado ->> 'diferencia_stock')::bigint is distinct from 1
     or (v_dotacion ->> 'teorica')::bigint is distinct from 4
     or (v_dotacion ->> 'sistema')::bigint is distinct from 5
     or (v_dotacion ->> 'diferencia')::bigint is distinct from 1 then
    raise exception 'Saldos de entrega incorrectos: %', v_estado;
  end if;
  begin
    perform public.registrar_entrega_masiva_trazable_atomica(
      v_colaborador, jsonb_build_array(jsonb_build_object(
        'id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 8
      )), v_usuario, 11, 'Prueba');
    if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'SALDO_TEORICO_NEGATIVO' then
      raise exception 'Un saldo físico teórico negativo fue considerado verificable.';
    end if;
    raise exception using errcode = 'P0099', message = 'Revertir entrega mayor al saldo físico';
  exception when sqlstate 'P0099' then null;
  end;
  if has_table_privilege('service_role', 'public.conciliacion_entrega_efecto', 'INSERT')
     or has_function_privilege('authenticated', 'public.registrar_entrega_masiva_trazable_atomica(integer,jsonb,uuid,integer,text)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.registrar_entrega_masiva_sin_clasificacion(integer,jsonb,uuid,integer,text)', 'EXECUTE') then
    raise exception 'Los permisos de clasificación son demasiado amplios.';
  end if;
end;
$test$;
rollback;
