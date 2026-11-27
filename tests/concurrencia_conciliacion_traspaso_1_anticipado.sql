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
  v_solicitud bigint;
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
  v_solicitud := (public.crear_solicitud_transferencia_stock_atomica(
    11, v_sucursal_destino, v_producto, 'UNICA', 1, 'Prueba', v_admin
  ) ->> 'id_solicitud')::bigint;
  v_resultado := public.resolver_transferencia_atomica('stock', v_solicitud, 'APROBADA', 'Prueba', v_admin);
  if v_resultado ->> 'status' is distinct from 'success'
     or clock_timestamp() - v_inicio < interval '1 second' then
    raise exception 'La transferencia no espero el corte o no fue aprobada: %', v_resultado;
  end if;
  select * into strict v_corte from public.conciliacion_corte_guardia where id_conteo = v_origen;
  v_estado := public.consultar_guardia_conciliacion(v_origen);
  if v_transaccion >= v_corte.transaccion
     or txid_visible_in_snapshot(v_transaccion, v_corte.instantanea_transacciones)
     or v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 9
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 9
     or (select count(*) from public.conciliacion_traspaso_efecto
         where clase = 'SOLICITUD' and id_producto = v_producto) <> 2 then
    raise exception 'La transferencia concurrente no se clasifico correctamente en origen: %', v_estado;
  end if;
  v_estado := public.consultar_guardia_conciliacion(v_destino);
  if v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 1
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 1 then
    raise exception 'La transferencia concurrente no se clasifico correctamente en destino: %', v_estado;
  end if;
end;
$test$;
rollback;
select 'Transferencia concurrente clasificada y revertida' as resultado;
