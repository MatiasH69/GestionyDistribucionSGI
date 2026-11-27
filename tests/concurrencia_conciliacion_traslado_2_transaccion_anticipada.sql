-- Sesion 1: iniciar y ejecutar el archivo 3 en otra pestaña durante los primeros 15 segundos.
begin;
set local statement_timeout = '90s';
do $test$
declare
  v_admin uuid;
  v_solicitud bigint;
  v_origen bigint;
  v_destino bigint;
  v_transaccion bigint;
  v_corte public.conciliacion_corte_guardia%rowtype;
  v_resultado jsonb;
  v_inicio timestamptz;
begin
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  select s.id_solicitud into strict v_solicitud
  from public.transferencia_colaborador_solicitud s
  join public.colaborador c on c.id_colaborador = s.id_colaborador
  where c.rut = 'QA-CONC-CORTE-TRASLADO' and s.motivo = 'QA-CONC-CORTE-TRASLADO'
    and s.estado = 'PENDIENTE';
  select id into strict v_origen from public.conteo_inicial_conciliacion
  where clave_inicio = '35a64c6f-cbcb-4b1f-bbbb-8de57be11d31'::uuid and estado = 'PENDIENTE';
  select id into strict v_destino from public.conteo_inicial_conciliacion
  where clave_inicio = '35a64c6f-cbcb-4b1f-bbbb-8de57be11d32'::uuid and estado = 'APROBADO';
  v_transaccion := txid_current();
  perform pg_sleep(15);
  v_inicio := clock_timestamp();
  v_resultado := public.resolver_transferencia_atomica('colaborador', v_solicitud, 'APROBADA', 'Prueba', v_admin);
  if v_resultado ->> 'status' is distinct from 'success'
     or clock_timestamp() - v_inicio < interval '1 second' then
    raise exception 'El traslado no espero el corte o no fue aprobado: %', v_resultado;
  end if;
  select * into strict v_corte from public.conciliacion_corte_guardia where id_conteo = v_origen;
  if v_transaccion >= v_corte.transaccion
     or txid_visible_in_snapshot(v_transaccion, v_corte.instantanea_transacciones)
     or public.consultar_guardia_conciliacion(v_origen) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS'
     or public.consultar_guardia_conciliacion(v_destino) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
    raise exception 'El traslado concurrente no quedo conservadoramente sin clasificar.';
  end if;
end;
$test$;
rollback;
select 'Traslado concurrente sin clasificar y revertido' as resultado;
