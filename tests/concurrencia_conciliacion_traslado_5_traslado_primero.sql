-- Sesion 1: iniciar; luego de 5 segundos ejecutar el archivo 6 en otra pestaña.
begin;
set local statement_timeout = '90s';
do $test$
declare
  v_admin uuid;
  v_solicitud bigint;
  v_destino bigint;
  v_resultado jsonb;
begin
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  select s.id_solicitud into strict v_solicitud
  from public.transferencia_colaborador_solicitud s
  join public.colaborador c on c.id_colaborador = s.id_colaborador
  where c.rut = 'QA-CONC-CORTE-TRASLADO' and s.motivo = 'QA-CONC-CORTE-TRASLADO'
    and s.estado = 'PENDIENTE';
  select id into strict v_destino from public.conteo_inicial_conciliacion
  where clave_inicio = '35a64c6f-cbcb-4b1f-bbbb-8de57be11d32'::uuid and estado = 'APROBADO';
  v_resultado := public.resolver_transferencia_atomica('colaborador', v_solicitud, 'APROBADA', 'Prueba', v_admin);
  if v_resultado ->> 'status' is distinct from 'success'
     or public.consultar_guardia_conciliacion(v_destino) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS' then
    raise exception 'El traslado previo al corte no quedo sin clasificar: %', v_resultado;
  end if;
  perform pg_sleep(30);
end;
$test$;
rollback;
select 'Traslado previo al corte revertido' as resultado;
