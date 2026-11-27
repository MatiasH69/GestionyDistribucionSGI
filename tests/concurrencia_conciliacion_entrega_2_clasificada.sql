-- Sesion 1: iniciar y ejecutar la aprobacion en otra pestaña durante los primeros 15 segundos.
-- Requiere la clave advisory local aplicada temporalmente y restaurada despues de la prueba.
begin;
set local statement_timeout = '90s';
do $test$
declare
  v_colaborador integer;
  v_producto integer;
  v_usuario uuid;
  v_conteo bigint;
  v_transaccion bigint;
  v_corte public.conciliacion_corte_guardia%rowtype;
  v_resultado jsonb;
  v_estado jsonb;
  v_dotacion jsonb;
  v_inicio timestamptz;
begin
  if not exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = to_regprocedure('public.registrar_entrega_masiva_atomica(integer,jsonb,uuid,integer)')
      and not p.prosecdef and md5(replace(p.prosrc, E'\r\n', E'\n')) = '94557e54f0967ebf2dfd9228a75cfe02'
  ) then raise exception 'La version de entrega no coincide con la version local.'; end if;
  select c.id_colaborador, d.id_producto into strict v_colaborador, v_producto
  from public.colaborador c
  join public.colaborador_stock_dotacion d on d.id_colaborador = c.id_colaborador
  where c.rut = 'QA-CONC-CORTE-TRASLADO' and c.id_sucursal = 11 and d.talla = 'UNICA';
  select id_usuario into v_usuario from public.sucursal_usuaria
  where id_suc = 11 and rol = 'usuario' and estado and id_usuario is not null limit 1;
  if v_usuario is null then raise exception 'No hay una cuenta activa de sucursal 11.'; end if;
  select id into strict v_conteo from public.conteo_inicial_conciliacion
  where clave_inicio = '35a64c6f-cbcb-4b1f-bbbb-8de57be11d31'::uuid and estado = 'PENDIENTE';
  v_transaccion := txid_current();
  perform pg_sleep(15);
  v_inicio := clock_timestamp();
  v_resultado := public.registrar_entrega_masiva_trazable_atomica(
    v_colaborador, jsonb_build_array(jsonb_build_object(
      'id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 1
    )), v_usuario, 11, 'Prueba de concurrencia'
  );
  if v_resultado ->> 'status' is distinct from 'success'
     or clock_timestamp() - v_inicio < interval '1 second' then
    raise exception 'La entrega no espero el corte o no fue registrada: %', v_resultado;
  end if;
  select * into strict v_corte from public.conciliacion_corte_guardia where id_conteo = v_conteo;
  v_estado := public.consultar_guardia_conciliacion(v_conteo);
  select d into v_dotacion from jsonb_array_elements(v_estado -> 'dotacion') d
  where (d ->> 'id_colaborador')::integer = v_colaborador;
  if v_transaccion >= v_corte.transaccion
     or txid_visible_in_snapshot(v_transaccion, v_corte.instantanea_transacciones)
     or v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 9
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 9
     or (v_dotacion ->> 'teorica')::bigint is distinct from 4
     or (v_dotacion ->> 'sistema')::bigint is distinct from 4
     or (select count(distinct componente) from public.conciliacion_entrega_efecto
         where id_entrega = (v_resultado ->> 'id_entrega')::integer) <> 2 then
    raise exception 'La entrega concurrente no se clasifico correctamente: %', v_estado;
  end if;
end;
$test$;
rollback;
select 'Entrega concurrente clasificada y revertida' as resultado;
