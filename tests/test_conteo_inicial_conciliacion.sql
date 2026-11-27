-- Solo Testeo; requiere 2026_conteo_inicial_conciliacion.sql. Todos los datos se revierten.
begin;
do $test$
declare
  v_usuario uuid;
  v_admin uuid;
  v_producto integer;
  v_stock integer;
  v_colaborador integer;
  v_conteo bigint;
  v_otro bigint;
  v_inicio uuid := gen_random_uuid();
  v_envio uuid := gen_random_uuid();
  v_resolucion uuid := gen_random_uuid();
  v_detalle jsonb;
  v_resultado jsonb;
  v_denegado boolean := false;
  v_incompleto boolean := false;
  v_desactualizado boolean := false;
  v_aprobacion_obsoleta boolean := false;
begin
  select id_usuario into v_usuario from public.sucursal_usuaria
  where id_suc = 11 and rol = 'usuario' and estado and id_usuario is not null;
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  if v_usuario is null or v_admin is null then
    raise exception 'Se requieren la cuenta de sucursal 11 y una cuenta admin activa.';
  end if;
  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('CONTEO-INICIAL-PRUEBA', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_producto;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'UNICA', 10) returning id_stock into v_stock;
  insert into public.colaborador (
    rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal
  ) values (
    'P-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 16),
    'Conteo', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11
  ) returning id_colaborador into v_colaborador;
  insert into public.colaborador_stock_dotacion (id_colaborador, id_producto, talla, cantidad_en_uso)
  values (v_colaborador, v_producto, 'UNICA', 3);

  v_resultado := public.iniciar_conteo_inicial(v_inicio, 11, v_producto, 'UNICA', v_usuario);
  v_conteo := (v_resultado ->> 'id')::bigint;
  if public.iniciar_conteo_inicial(v_inicio, 11, v_producto, 'UNICA', v_usuario) <> v_resultado then
    raise exception 'El inicio no fue idempotente.';
  end if;
  if not exists (
    select 1 from public.conteo_inicial_conciliacion i,
      jsonb_array_elements(i.instantanea -> 'colaboradores') c
    where i.id = v_conteo and (c ->> 'id')::integer = v_colaborador
      and c ->> 'nombre' = 'Conteo' and c ->> 'apellido' = 'Temporal'
  ) then
    raise exception 'La instantánea no conserva el nombre del colaborador.';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id_colaborador', (c ->> 'id')::integer,
    'cantidad', case when (c ->> 'id')::integer = v_colaborador then 2 else 0 end
  )), '[]'::jsonb) into v_detalle
  from public.conteo_inicial_conciliacion i,
       jsonb_array_elements(i.instantanea -> 'colaboradores') c
  where i.id = v_conteo;
  begin
    perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_usuario, 9, '[]'::jsonb);
  exception when sqlstate 'P0001' then v_incompleto := true;
  end;
  if not v_incompleto then raise exception 'Se aceptó un conteo incompleto.'; end if;
  perform public.enviar_conteo_inicial(v_envio, v_conteo, v_usuario, 9, v_detalle);
  perform public.enviar_conteo_inicial(v_envio, v_conteo, v_usuario, 9, v_detalle);
  begin
    perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_usuario, 'APROBADO', null);
  exception when insufficient_privilege then v_denegado := true;
  end;
  if not v_denegado then raise exception 'Una cuenta de sucursal pudo aprobar el conteo.'; end if;
  perform public.resolver_conteo_inicial(v_resolucion, v_conteo, v_admin, 'APROBADO', 'Prueba');
  perform public.resolver_conteo_inicial(v_resolucion, v_conteo, v_admin, 'APROBADO', 'Prueba');
  if not exists (
    select 1 from public.conteo_inicial_conciliacion
    where id = v_conteo and estado = 'APROBADO' and stock_contado = 9
  ) or (select cantidad_disponible from public.inventario_stock where id_stock = v_stock) <> 10
    or (select cantidad_en_uso from public.colaborador_stock_dotacion
        where id_colaborador = v_colaborador and id_producto = v_producto) <> 3 then
    raise exception 'La aprobación no conservó la diferencia sin modificar inventario o dotación.';
  end if;

  v_resultado := public.iniciar_conteo_inicial(gen_random_uuid(), 11, v_producto, 'UNICA', v_usuario);
  v_otro := (v_resultado ->> 'id')::bigint;
  update public.inventario_stock set cantidad_disponible = 11 where id_stock = v_stock;
  begin
    perform public.enviar_conteo_inicial(gen_random_uuid(), v_otro, v_usuario, 11, v_detalle);
  exception when sqlstate 'P0001' then v_desactualizado := true;
  end;
  if not v_desactualizado then raise exception 'Se aceptó un conteo con stock desactualizado.'; end if;
  perform public.resolver_conteo_inicial(gen_random_uuid(), v_otro, v_usuario, 'CANCELADO', null);

  v_resultado := public.iniciar_conteo_inicial(gen_random_uuid(), 11, v_producto, 'UNICA', v_usuario);
  v_otro := (v_resultado ->> 'id')::bigint;
  perform public.enviar_conteo_inicial(gen_random_uuid(), v_otro, v_usuario, 11, v_detalle);
  update public.colaborador_stock_dotacion set cantidad_en_uso = 4
  where id_colaborador = v_colaborador and id_producto = v_producto;
  begin
    perform public.resolver_conteo_inicial(gen_random_uuid(), v_otro, v_admin, 'APROBADO', null);
  exception when sqlstate 'P0001' then v_aprobacion_obsoleta := true;
  end;
  if not v_aprobacion_obsoleta then raise exception 'Se aprobó un conteo con dotación desactualizada.'; end if;
  perform public.resolver_conteo_inicial(gen_random_uuid(), v_otro, v_admin, 'RECHAZADO', 'Prueba');
end;
$test$;
rollback;
