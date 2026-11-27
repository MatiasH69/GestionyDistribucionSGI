-- Sesión 2: ejecutar mientras espera el archivo 4.
begin;
set local statement_timeout = '90s';
do $test$
declare
  v_conteo bigint;
  v_admin uuid;
  v_inicio timestamptz;
  v_rechazado boolean := false;
begin
  select c.id into strict v_conteo from public.conteo_inicial_conciliacion c
  join public.producto_catalogo p on p.id_producto = c.id_producto
  where p.nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026'
    and c.talla = 'QA-GUARDIA-B-2026' and c.estado = 'PENDIENTE';
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  if v_admin is null then raise exception 'No hay una cuenta admin activa.'; end if;
  v_inicio := clock_timestamp();
  begin
    perform public.resolver_conteo_inicial(gen_random_uuid(), v_conteo, v_admin, 'APROBADO', null);
  exception when sqlstate 'P0001' then
    if sqlerrm <> 'El inventario o la dotación cambió desde el inicio. Realiza un nuevo conteo.' then
      raise;
    end if;
    v_rechazado := true;
  end;
  if not v_rechazado or clock_timestamp() - v_inicio < interval '1 second'
     or exists (select 1 from public.conciliacion_corte_guardia where id_conteo = v_conteo)
     or not exists (select 1 from public.conteo_inicial_conciliacion
                    where id = v_conteo and estado = 'PENDIENTE') then
    raise exception 'No se verificó la espera y el rechazo del conteo desactualizado.';
  end if;
end;
$test$;
commit;
select 'Aprobación desactualizada rechazada' as resultado;
