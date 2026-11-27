-- Solo Testeo; ejecutar después de retirar la guardia temporal.
do $test$
declare
  v_producto integer;
begin
  select id_producto into strict v_producto from public.producto_catalogo
  where nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026' and activo = false;
  if to_regclass('public.conciliacion_cambio_observado') is not null
     or to_regclass('public.conciliacion_corte_guardia') is not null
     or to_regprocedure('public.consultar_guardia_conciliacion(bigint)') is not null
     or to_regprocedure('public.conciliacion_registrar_corte_guardia()') is not null
     or to_regprocedure('public.conciliacion_registrar_cambio_observado()') is not null
     or exists (
       select 1 from pg_catalog.pg_trigger t
       where not t.tgisinternal and t.tgname in (
         'conciliacion_observar_stock', 'conciliacion_observar_dotacion', 'conciliacion_observar_traslado',
         'conciliacion_observar_colaborador_eliminado', 'conciliacion_observar_stock_truncado',
         'conciliacion_observar_dotacion_truncada', 'conciliacion_observar_colaboradores_truncados',
         'conciliacion_registrar_corte_guardia'
       )
     )
     or (select count(*) from public.producto_catalogo where nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026') <> 1
     or exists (select 1 from public.colaborador where rut = 'QA-GUARDIA-2026')
     or exists (select 1 from public.inventario_stock
                where id_producto = v_producto or talla in ('QA-GUARDIA-A-2026', 'QA-GUARDIA-B-2026'))
     or exists (select 1 from public.colaborador_stock_dotacion where id_producto = v_producto)
     or exists (select 1 from public.conteo_inicial_conciliacion
                where id_producto = v_producto
                   or clave_inicio in ('84a135c2-a261-4efb-8191-9afeb6fbf732'::uuid,
                                      'c809fa9d-4c64-4f98-b819-c99827fc96bb'::uuid)) then
    raise exception 'Persisten objetos o fixtures de la prueba de guardia.';
  end if;
end;
$test$;
select 'Limpieza de guardia temporal verificada' as resultado;
