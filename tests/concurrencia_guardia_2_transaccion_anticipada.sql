-- Sesión 1: ejecutar primero; iniciar el archivo 3 en otra pestaña durante los primeros 15 segundos.
begin;
set local statement_timeout = '90s';
do $test$
declare
  v_producto integer;
  v_conteo bigint;
  v_colaborador integer;
  v_transaccion bigint;
  v_inicio timestamptz;
  v_corte public.conciliacion_corte_guardia%rowtype;
begin
  select id_producto into strict v_producto from public.producto_catalogo
  where nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026';
  select id_colaborador into strict v_colaborador from public.colaborador
  where rut = 'QA-GUARDIA-2026';
  select id into strict v_conteo from public.conteo_inicial_conciliacion
  where id_producto = v_producto and talla = 'QA-GUARDIA-A-2026' and estado = 'PENDIENTE';
  v_transaccion := txid_current();
  perform pg_sleep(15);
  v_inicio := clock_timestamp();
  update public.inventario_stock set cantidad_disponible = 9
  where id_sucursal = 11 and id_producto = v_producto and talla = 'QA-GUARDIA-A-2026';
  if not found or clock_timestamp() - v_inicio < interval '1 second' then
    raise exception 'No se verificó la espera de la escritura; repetir la prueba coordinada.';
  end if;
  update public.colaborador_stock_dotacion set cantidad_en_uso = 2
  where id_colaborador = v_colaborador and id_producto = v_producto and talla = 'QA-GUARDIA-A-2026';
  if not found then raise exception 'No se encontró la dotación ficticia.'; end if;
  select * into strict v_corte from public.conciliacion_corte_guardia where id_conteo = v_conteo;
  if v_transaccion >= v_corte.transaccion
     or txid_visible_in_snapshot(v_transaccion, v_corte.instantanea_transacciones)
     or public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS'
     or (select count(distinct componente) from public.conciliacion_cambio_observado
         where transaccion = v_transaccion and id_producto = v_producto
           and talla = 'QA-GUARDIA-A-2026' and componente in ('STOCK', 'DOTACION')) <> 2 then
    raise exception 'No se detectaron ambos cambios de la transacción iniciada antes del corte.';
  end if;
end;
$test$;
commit;
select 'Escrituras posteriores al corte detectadas' as resultado;
