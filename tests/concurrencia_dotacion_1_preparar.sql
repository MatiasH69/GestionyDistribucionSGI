-- Solo Testeo. Crea fixtures temporales persistentes para dos conexiones.
-- Ejecutar después la prueba A y B y, aun si fallan, la limpieza.
begin;
do $test$
declare
  v_usuario uuid;
  v_admin uuid;
  v_destino integer;
  v_producto integer;
  v_colaborador integer;
begin
  if (select capturar_entregas from public.configuracion_correo where id = 1) is distinct from false
     or (select capturar from public.notificaciones_configuracion where id = 1) is distinct from false then
    raise exception 'La captura de entregas y las notificaciones internas deben estar desactivadas.';
  end if;
  if exists (select 1 from public.colaborador where rut = 'QA-CONC-TRAZA-2026')
     or exists (select 1 from public.inventario_stock where talla = 'QA-CONC-TRAZA-2026') then
    raise exception 'Ya existe una prueba con este identificador; no crear duplicados.';
  end if;
  select id_usuario into v_usuario from public.sucursal_usuaria
  where id_suc = 11 and rol = 'usuario' and estado and id_usuario is not null;
  select id_usuario, id_suc into v_admin, v_destino from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null and id_suc <> 11 limit 1;
  select id_producto into v_producto from public.producto_catalogo where activo order by id_producto limit 1;
  if v_usuario is null or v_admin is null or v_producto is null then
    raise exception 'Se requieren la cuenta de sucursal 11, un admin en otra sede y un producto activo.';
  end if;
  insert into public.colaborador (
    rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal
  ) values (
    'QA-CONC-TRAZA-2026', 'QA Concurrencia', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, 11
  ) returning id_colaborador into v_colaborador;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
  values (11, v_producto, 'QA-CONC-TRAZA-2026', 2);
  insert into public.colaborador_stock_dotacion (id_colaborador, id_producto, talla, cantidad_en_uso)
  values (v_colaborador, v_producto, 'QA-CONC-TRAZA-2026', 3);
  perform public.crear_solicitud_transferencia_colaborador_atomica(
    v_colaborador, 11, v_destino, 'QA-CONC-TRAZA-2026', v_usuario
  );
end;
$test$;
commit;
