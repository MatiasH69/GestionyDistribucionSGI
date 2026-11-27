-- Solo Testeo sin actividad. Requiere la guardia instalada temporalmente.
begin;
do $test$
declare
  v_usuario uuid;
  v_admin uuid;
  v_producto integer;
  v_colaborador integer;
  v_conteo bigint;
  v_talla text;
  v_detalle jsonb;
  v_clave uuid;
begin
  if to_regclass('public.conciliacion_corte_guardia') is null
     or to_regclass('public.conciliacion_cambio_observado') is null then
    raise exception 'La guardia temporal no está instalada.';
  end if;
  if (select capturar_entregas from public.configuracion_correo where id = 1) is distinct from false
     or (select capturar from public.notificaciones_configuracion where id = 1) is distinct from false then
    raise exception 'La captura de entregas y las notificaciones deben estar desactivadas.';
  end if;
  if exists (select 1 from public.producto_catalogo where nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026')
     or exists (select 1 from public.colaborador where rut = 'QA-GUARDIA-2026')
     or exists (select 1 from public.inventario_stock where talla in ('QA-GUARDIA-A-2026', 'QA-GUARDIA-B-2026'))
     or exists (select 1 from public.conteo_inicial_conciliacion
                where clave_inicio in ('84a135c2-a261-4efb-8191-9afeb6fbf732'::uuid,
                                       'c809fa9d-4c64-4f98-b819-c99827fc96bb'::uuid)) then
    raise exception 'Ya existen datos con el identificador de esta prueba.';
  end if;
  select id_usuario into v_usuario from public.sucursal_usuaria
  where id_suc = 11 and rol = 'usuario' and estado and id_usuario is not null;
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  if v_usuario is null or v_admin is null then
    raise exception 'Se requieren la cuenta de sucursal 11 y una cuenta admin activa.';
  end if;

  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
  values ('QA-GUARDIA-CONCURRENCIA-2026', 'Prueba', 'Accesorio', 'UNICA', 0)
  returning id_producto into v_producto;
  insert into public.colaborador (
    rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal
  ) values (
    'QA-GUARDIA-2026', 'QA Guardia', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11
  ) returning id_colaborador into v_colaborador;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'QA-GUARDIA-A-2026', 10),
         (11, v_producto, 'QA-GUARDIA-B-2026', 10);
  insert into public.colaborador_stock_dotacion (id_colaborador, id_producto, talla, cantidad_en_uso)
  values (v_colaborador, v_producto, 'QA-GUARDIA-A-2026', 3);

  foreach v_talla in array array['QA-GUARDIA-A-2026', 'QA-GUARDIA-B-2026'] loop
    v_clave := case when v_talla = 'QA-GUARDIA-A-2026'
      then '84a135c2-a261-4efb-8191-9afeb6fbf732'::uuid
      else 'c809fa9d-4c64-4f98-b819-c99827fc96bb'::uuid end;
    v_conteo := (public.iniciar_conteo_inicial(v_clave, 11, v_producto, v_talla, v_usuario) ->> 'id')::bigint;
    select coalesce(jsonb_agg(jsonb_build_object(
      'id_colaborador', (c ->> 'id')::integer,
      'cantidad', case when (c ->> 'id')::integer = v_colaborador and v_talla = 'QA-GUARDIA-A-2026'
                       then 3 else 0 end
    )), '[]'::jsonb) into v_detalle
    from public.conteo_inicial_conciliacion i,
         jsonb_array_elements(i.instantanea -> 'colaboradores') c
    where i.id = v_conteo;
    perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_usuario, 10, v_detalle);
  end loop;
end;
$test$;
commit;
select 'Fixtures de guardia preparados' as resultado;
