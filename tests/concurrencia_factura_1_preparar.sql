-- Solo Testeo sin actividad. Requiere guardia y clasificación temporalmente instaladas.
begin;
do $test$
declare
  v_producto integer;
  v_usuario uuid;
  v_conteo bigint;
  v_detalle jsonb;
begin
  if not exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = to_regprocedure('public.registrar_factura_completa_sin_clasificacion(uuid,uuid,text,jsonb)')
      and not p.prosecdef
      and md5(replace(p.prosrc, E'\r\n', E'\n')) = '306fdaf609a445a98adfa02ed603ca6e'
  ) then
    raise exception 'La versión del registro de facturas no coincide con la probada.';
  end if;
  if (select capturar_entregas from public.configuracion_correo where id = 1) is distinct from false
     or (select capturar from public.notificaciones_configuracion where id = 1) is distinct from false then
    raise exception 'La captura de entregas y las notificaciones deben estar desactivadas.';
  end if;
  select id_producto into strict v_producto from public.producto_catalogo
  where nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026' and categoria = 'Prueba'
    and talla = 'UNICA' and activo = false;
  if exists (select 1 from public.inventario_stock where id_producto = v_producto)
     or exists (select 1 from public.colaborador_stock_dotacion where id_producto = v_producto)
     or exists (select 1 from public.conteo_inicial_conciliacion where id_producto = v_producto)
     or exists (select 1 from public.detalle_factura where id_producto = v_producto)
     or exists (select 1 from public.api_idempotency_request
                where idempotency_key = 'aef54a3d-4046-44fe-a565-8d3e360fc153'::uuid)
     or exists (select 1 from public.factura_ingreso where correlativo_factura = 1782234901)
     or exists (select 1 from public.conteo_inicial_conciliacion
                where clave_inicio = '10605e70-e13e-456c-9575-7fd27103a014'::uuid) then
    raise exception 'Ya existen datos incompatibles con esta prueba; no se crearon fixtures.';
  end if;
  select id_usuario into v_usuario from public.sucursal_usuaria
  where id_suc = 11 and rol = 'usuario' and estado and id_usuario is not null;
  if v_usuario is null or not exists (select 1 from public.sucursal_usuaria
                                       where rol = 'admin' and estado and id_usuario is not null) then
    raise exception 'Se requieren la cuenta de sucursal 11 y una cuenta admin activa.';
  end if;
  update public.producto_catalogo set activo = true where id_producto = v_producto;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'UNICA', 10);
  v_conteo := (public.iniciar_conteo_inicial(
    '10605e70-e13e-456c-9575-7fd27103a014'::uuid, 11, v_producto, 'UNICA', v_usuario
  ) ->> 'id')::bigint;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id_colaborador', (c ->> 'id')::integer, 'cantidad', 0
  )), '[]'::jsonb) into v_detalle
  from public.conteo_inicial_conciliacion i,
       jsonb_array_elements(i.instantanea -> 'colaboradores') c where i.id = v_conteo;
  perform public.enviar_conteo_inicial(gen_random_uuid(), v_conteo, v_usuario, 9, v_detalle);
end;
$test$;
commit;
select 'Fixtures de concurrencia de factura preparados' as resultado;
