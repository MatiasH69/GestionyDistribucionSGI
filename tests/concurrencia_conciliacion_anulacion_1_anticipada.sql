-- Sesion 1: iniciar y ejecutar la aprobacion en otra pestaña durante los primeros 15 segundos.
-- La factura, solicitud, auditoria y anulacion ficticias se revierten en la misma transaccion.
begin;
set local statement_timeout = '90s';
do $test$
declare
  v_producto integer;
  v_admin uuid;
  v_folio integer;
  v_factura integer;
  v_solicitud integer;
  v_conteo bigint;
  v_transaccion bigint;
  v_corte public.conciliacion_corte_guardia%rowtype;
  v_resultado jsonb;
  v_estado jsonb;
  v_inicio timestamptz;
begin
  select d.id_producto into strict v_producto
  from public.colaborador c
  join public.colaborador_stock_dotacion d on d.id_colaborador = c.id_colaborador
  where c.rut = 'QA-CONC-CORTE-TRASLADO' and d.talla = 'UNICA';
  select id_usuario into v_admin from public.sucursal_usuaria
  where rol = 'admin' and estado and id_usuario is not null limit 1;
  if v_admin is null then raise exception 'No hay una cuenta admin activa.'; end if;
  select id into strict v_conteo from public.conteo_inicial_conciliacion
  where clave_inicio = '35a64c6f-cbcb-4b1f-bbbb-8de57be11d31'::uuid and estado = 'PENDIENTE';
  loop
    v_folio := 1700000000 + floor(random() * 100000000)::integer;
    exit when not exists (select 1 from public.factura_ingreso where correlativo_factura = v_folio);
  end loop;
  insert into public.factura_ingreso
    (correlativo_factura, rut_proveedor, nombre_proveedor, id_sucursal, id_usuario_registra)
  values (v_folio, '12.345.678-5', 'Proveedor ficticio', 11, v_admin)
  returning id_factura into v_factura;
  insert into public.detalle_factura (id_factura, id_producto, talla, cantidad)
  values (v_factura, v_producto, 'UNICA', 1);
  v_solicitud := (public.solicitar_anulacion_factura_atomica(v_factura, v_admin, 'Prueba') ->> 'id_solicitud')::integer;
  v_transaccion := txid_current();
  perform pg_sleep(15);
  v_inicio := clock_timestamp();
  v_resultado := public.resolver_anulacion_factura_atomica(v_solicitud, 'APROBADA', 'Prueba', v_admin);
  if v_resultado ->> 'status' is distinct from 'success'
     or clock_timestamp() - v_inicio < interval '1 second' then
    raise exception 'La anulacion no espero el corte o no fue aprobada: %', v_resultado;
  end if;
  select * into strict v_corte from public.conciliacion_corte_guardia where id_conteo = v_conteo;
  v_estado := public.consultar_guardia_conciliacion(v_conteo);
  if v_transaccion >= v_corte.transaccion
     or txid_visible_in_snapshot(v_transaccion, v_corte.instantanea_transacciones)
     or v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 9
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 9
     or not exists (select 1 from public.conciliacion_anulacion_efecto e
                    join public.anulacion_factura_detalle_revision r on r.id_revision = e.id_revision
                    where r.id_solicitud = v_solicitud and e.id_producto = v_producto and e.cantidad = 1) then
    raise exception 'La anulacion concurrente no se clasifico correctamente: %', v_estado;
  end if;
end;
$test$;
rollback;
select 'Anulacion concurrente clasificada y revertida' as resultado;
