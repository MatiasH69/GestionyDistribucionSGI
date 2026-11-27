-- Solo Testeo. Iniciar y, mientras espera, ejecutar el archivo 3 en otra pestaña.
do $test$
declare
  v_colaborador integer;
  v_solicitud bigint;
  v_admin uuid;
begin
  select c.id_colaborador, s.id_solicitud, a.id_usuario
  into strict v_colaborador, v_solicitud, v_admin
  from public.colaborador c
  join public.transferencia_colaborador_solicitud s on s.id_colaborador = c.id_colaborador
  join public.sucursal_usuaria a on a.id_suc = s.id_sucursal_destino
  where c.rut = 'QA-CONC-TRAZA-2026' and c.id_sucursal = 11
    and s.motivo = 'QA-CONC-TRAZA-2026' and s.estado = 'PENDIENTE'
    and a.rol = 'admin' and a.estado;
  perform 1 from public.colaborador where id_colaborador = v_colaborador for no key update;
  perform pg_sleep(30);
  perform public.resolver_transferencia_atomica('colaborador', v_solicitud, 'APROBADA', 'Prueba', v_admin);
end;
$test$;
select 'Traslado de prueba confirmado' as resultado;
