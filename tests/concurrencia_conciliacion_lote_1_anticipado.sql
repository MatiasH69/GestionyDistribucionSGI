-- Sesion 1: iniciar y ejecutar la aprobacion en otra pestaña durante los primeros 15 segundos.
begin;
set local statement_timeout = '90s';
do $test$
declare
  v_producto integer;
  v_admin uuid;
  v_sucursal_destino integer;
  v_origen bigint;
  v_destino bigint;
  v_transaccion bigint;
  v_corte public.conciliacion_corte_guardia%rowtype;
  v_resultado jsonb;
  v_estado jsonb;
  v_inicio timestamptz;
begin
  select d.id_producto, s.id_sucursal_destino into strict v_producto, v_sucursal_destino
  from public.colaborador c
  join public.colaborador_stock_dotacion d on d.id_colaborador = c.id_colaborador
  join public.transferencia_colaborador_solicitud s on s.id_colaborador = c.id_colaborador
  where c.rut = 'QA-CONC-CORTE-TRASLADO' and d.talla = 'UNICA'
    and s.motivo = 'QA-CONC-CORTE-TRASLADO' and s.estado = 'PENDIENTE';
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  if v_admin is null then raise exception 'No hay una cuenta admin activa.'; end if;
  select id into strict v_origen from public.conteo_inicial_conciliacion
  where clave_inicio = '35a64c6f-cbcb-4b1f-bbbb-8de57be11d31'::uuid and estado = 'PENDIENTE';
  select id into strict v_destino from public.conteo_inicial_conciliacion
  where clave_inicio = '35a64c6f-cbcb-4b1f-bbbb-8de57be11d32'::uuid and estado = 'APROBADO';
  v_transaccion := txid_current();
  perform pg_sleep(15);
  v_inicio := clock_timestamp();
  v_resultado := public.crear_lotes_transferencia_atomico(
    11, jsonb_build_array(v_sucursal_destino), v_admin, 'Prueba',
    jsonb_build_array(jsonb_build_object('id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 1))
  );
  if v_resultado ->> 'status' is distinct from 'success'
     or clock_timestamp() - v_inicio < interval '1 second' then
    raise exception 'El lote no espero el corte o no fue creado: %', v_resultado;
  end if;
  select * into strict v_corte from public.conciliacion_corte_guardia where id_conteo = v_origen;
  v_estado := public.consultar_guardia_conciliacion(v_origen);
  if v_transaccion >= v_corte.transaccion
     or txid_visible_in_snapshot(v_transaccion, v_corte.instantanea_transacciones)
     or v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 9
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 9
     or (select count(*) from public.conciliacion_traspaso_efecto
         where clase = 'LOTE_ENVIO' and id_producto = v_producto) <> 1
     or public.consultar_guardia_conciliacion(v_destino) ->> 'estado' is distinct from 'SIN_CAMBIOS' then
    raise exception 'El envio concurrente no se clasifico correctamente: %', v_estado;
  end if;
end;
$test$;
rollback;
select 'Envio de lote concurrente clasificado y revertido' as resultado;
