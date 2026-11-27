-- Solo Testeo sin actividad. Requiere la conciliacion instalada temporalmente.
begin;
do $test$
declare
  v_admin uuid;
  v_usuario uuid;
  v_destino integer;
  v_producto integer;
  v_colaborador integer;
  v_sucursal integer;
  v_conteo bigint;
  v_detalle jsonb;
begin
  if (select capturar_entregas from public.configuracion_correo where id = 1) is distinct from false
     or (select capturar from public.notificaciones_configuracion where id = 1) is distinct from false then
    raise exception 'La captura de entregas y las notificaciones deben estar desactivadas.';
  end if;
  if exists (select 1 from public.colaborador where rut = 'QA-CONC-CORTE-TRASLADO')
     or exists (select 1 from public.conteo_inicial_conciliacion
                where clave_inicio in ('35a64c6f-cbcb-4b1f-bbbb-8de57be11d31'::uuid,
                                       '35a64c6f-cbcb-4b1f-bbbb-8de57be11d32'::uuid)) then
    raise exception 'Ya existen datos con identificadores de esta prueba.';
  end if;
  select id_producto into strict v_producto from public.producto_catalogo
  where nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026' and categoria = 'Prueba'
    and talla = 'UNICA' and activo = false;
  if exists (select 1 from public.inventario_stock where id_producto = v_producto)
     or exists (select 1 from public.colaborador_stock_dotacion where id_producto = v_producto)
     or exists (select 1 from public.conteo_inicial_conciliacion where id_producto = v_producto)
     or exists (select 1 from public.detalle_factura where id_producto = v_producto)
     or exists (select 1 from public.conciliacion_cambio_observado)
     or exists (select 1 from public.conciliacion_corte_guardia) then
    raise exception 'El producto o la guardia contienen datos inesperados.';
  end if;
  select id_usuario into v_usuario from public.sucursal_usuaria
  where id_suc = 11 and rol = 'usuario' and estado and id_usuario is not null limit 1;
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  select id_suc into v_destino from public.sucursal_usuaria
  where estado and id_suc <> 11 limit 1;
  if v_usuario is null or v_admin is null or v_destino is null then
    raise exception 'Se requieren usuario de sucursal 11, administrador y otra sucursal activa.';
  end if;
  update public.producto_catalogo set activo = true where id_producto = v_producto;
  insert into public.colaborador
    (rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal)
  values ('QA-CONC-CORTE-TRASLADO', 'QA Corte', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11)
  returning id_colaborador into v_colaborador;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'UNICA', 10), (v_destino, v_producto, 'UNICA', 0);
  insert into public.colaborador_stock_dotacion (id_colaborador, id_producto, talla, cantidad_en_uso)
  values (v_colaborador, v_producto, 'UNICA', 3);
  perform public.crear_solicitud_transferencia_colaborador_atomica(
    v_colaborador, 11, v_destino, 'QA-CONC-CORTE-TRASLADO', v_usuario
  );
  foreach v_sucursal in array array[11, v_destino] loop
    v_conteo := (public.iniciar_conteo_inicial(
      case when v_sucursal = 11 then '35a64c6f-cbcb-4b1f-bbbb-8de57be11d31'::uuid
           else '35a64c6f-cbcb-4b1f-bbbb-8de57be11d32'::uuid end,
      v_sucursal, v_producto, 'UNICA', v_admin
    ) ->> 'id')::bigint;
    select coalesce(jsonb_agg(jsonb_build_object(
      'id_colaborador', (c ->> 'id')::integer,
      'cantidad', case when (c ->> 'id')::integer = v_colaborador then 3 else 0 end
    )), '[]'::jsonb) into v_detalle
    from public.conteo_inicial_conciliacion i, jsonb_array_elements(i.instantanea -> 'colaboradores') c
    where i.id = v_conteo;
    perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_admin,
      case when v_sucursal = 11 then 10 else 0 end, v_detalle);
    if v_sucursal = v_destino then
      perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 'APROBADO', null);
    end if;
  end loop;
end;
$test$;
commit;
select 'Fixtures de traslado preparados' as resultado;
