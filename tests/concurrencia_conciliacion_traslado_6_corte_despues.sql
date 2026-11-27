-- Sesion 2: iniciar durante la espera del archivo 5.
begin;
set local statement_timeout = '90s';
do $test$
declare
  v_conteo bigint;
  v_admin uuid;
  v_inicio timestamptz;
begin
  select id into strict v_conteo from public.conteo_inicial_conciliacion
  where clave_inicio = '35a64c6f-cbcb-4b1f-bbbb-8de57be11d31'::uuid and estado = 'PENDIENTE';
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  if v_admin is null then raise exception 'No hay una cuenta admin activa.'; end if;
  v_inicio := clock_timestamp();
  perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 'APROBADO', null);
  if clock_timestamp() - v_inicio < interval '1 second'
     or public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'SIN_CAMBIOS' then
    raise exception 'El corte no espero la reversion del traslado o no devolvio SIN_CAMBIOS.';
  end if;
end;
$test$;
commit;
select 'Corte aprobado tras revertir el traslado' as resultado;
