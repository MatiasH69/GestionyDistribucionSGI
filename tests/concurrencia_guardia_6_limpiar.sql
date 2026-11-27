-- Solo Testeo, cuando todas las sesiones de la prueba hayan terminado.
-- Si hay actividad ajena, falla sin borrar nada: revisar antes de continuar.
begin;
set local lock_timeout = '10s';
lock table public.inventario_stock, public.colaborador, public.colaborador_stock_dotacion,
  public.conteo_inicial_conciliacion, public.conciliacion_cambio_observado,
  public.conciliacion_corte_guardia in access exclusive mode;
do $test$
declare
  v_producto integer;
  v_colaborador integer;
begin
  if (select count(*) from public.producto_catalogo
      where nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026') > 1
     or (select count(*) from public.colaborador where rut = 'QA-GUARDIA-2026') > 1 then
    raise exception 'Hay identificadores duplicados; no se realizó la limpieza.';
  end if;
  select id_producto into v_producto from public.producto_catalogo
  where nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026';
  select id_colaborador into v_colaborador from public.colaborador
  where rut = 'QA-GUARDIA-2026' and nombre = 'QA Guardia' and apellido = 'Temporal';
  if exists (select 1 from public.colaborador where rut = 'QA-GUARDIA-2026')
     and v_colaborador is null then
    raise exception 'El colaborador no coincide con el fixture; no se realizó la limpieza.';
  end if;
  if v_producto is not null or v_colaborador is not null then
    if v_producto is null or v_colaborador is null
       or (select count(*) from public.conteo_inicial_conciliacion
           where id_producto = v_producto and id_sucursal = 11
             and ((talla = 'QA-GUARDIA-A-2026' and clave_inicio = '84a135c2-a261-4efb-8191-9afeb6fbf732'::uuid)
               or (talla = 'QA-GUARDIA-B-2026' and clave_inicio = 'c809fa9d-4c64-4f98-b819-c99827fc96bb'::uuid))) <> 2
       or (select count(*) from public.conteo_inicial_conciliacion where id_producto = v_producto) <> 2 then
      raise exception 'Faltan las marcas de los fixtures; no se realizó la limpieza.';
    end if;
  end if;
  if exists (select 1 from public.conciliacion_cambio_observado
             where id_producto is distinct from v_producto or id_producto is null)
     or exists (
       select 1 from public.conciliacion_corte_guardia g
       join public.conteo_inicial_conciliacion c on c.id = g.id_conteo
       where c.id_producto is distinct from v_producto
     ) then
    raise exception 'La guardia contiene actividad ajena; no se realizó la limpieza.';
  end if;
  if exists (select 1 from public.inventario_stock where id_producto = v_producto
             and (id_sucursal <> 11 or talla not in ('QA-GUARDIA-A-2026', 'QA-GUARDIA-B-2026')))
     or exists (select 1 from public.conteo_inicial_conciliacion where id_producto = v_producto
                and (id_sucursal <> 11 or talla not in ('QA-GUARDIA-A-2026', 'QA-GUARDIA-B-2026')))
     or exists (select 1 from public.colaborador_stock_dotacion
                where (id_producto = v_producto or id_colaborador = v_colaborador)
                  and (id_producto is distinct from v_producto or id_colaborador is distinct from v_colaborador
                       or talla is distinct from 'QA-GUARDIA-A-2026')) then
    raise exception 'Los fixtures tienen datos inesperados; no se realizó la limpieza.';
  end if;

  delete from public.conciliacion_corte_guardia
  where id_conteo in (select id from public.conteo_inicial_conciliacion where id_producto = v_producto);
  delete from public.conteo_inicial_conciliacion where id_producto = v_producto;
  update public.colaborador_stock_dotacion set cantidad_en_uso = 0
  where id_colaborador = v_colaborador and id_producto = v_producto and talla = 'QA-GUARDIA-A-2026';
  delete from public.colaborador_stock_dotacion
  where id_colaborador = v_colaborador and id_producto = v_producto and talla = 'QA-GUARDIA-A-2026';
  delete from public.inventario_stock where id_producto = v_producto and id_sucursal = 11
    and talla in ('QA-GUARDIA-A-2026', 'QA-GUARDIA-B-2026');
  delete from public.colaborador where id_colaborador = v_colaborador;
  update public.producto_catalogo set activo = false where id_producto = v_producto;
end;
$test$;
drop trigger conciliacion_observar_stock on public.inventario_stock;
drop trigger conciliacion_observar_dotacion on public.colaborador_stock_dotacion;
drop trigger conciliacion_observar_traslado on public.colaborador;
drop trigger conciliacion_observar_colaborador_eliminado on public.colaborador;
drop trigger conciliacion_observar_stock_truncado on public.inventario_stock;
drop trigger conciliacion_observar_dotacion_truncada on public.colaborador_stock_dotacion;
drop trigger conciliacion_observar_colaboradores_truncados on public.colaborador;
drop trigger conciliacion_registrar_corte_guardia on public.conteo_inicial_conciliacion;
drop function public.consultar_guardia_conciliacion(bigint);
drop function public.conciliacion_registrar_corte_guardia();
drop function public.conciliacion_registrar_cambio_observado();
drop table public.conciliacion_corte_guardia;
drop table public.conciliacion_cambio_observado;
commit;
select 'Guardia y fixtures operativos retirados; producto ficticio inactivo' as resultado;
