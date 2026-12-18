-- Décimo tercer y cuarto mes: monto con centavos y sin detalle del cálculo en el comprobante.
CREATE OR REPLACE FUNCTION public.pl_generar_decimo(p_periodo uuid, p_tipo text, p_corte date DEFAULT NULL::date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare per pl_periodos; r record; ini date; corte date; v_desde date; v_dias int; n int := 0; concepto text;
begin
  if not pl_es_admin() then raise exception 'Solo administradores de planilla'; end if;
  select * into per from pl_periodos where id = p_periodo;
  if per.tipo <> 'salario' or per.estado <> 'abierta' then raise exception 'Use una planilla de salario abierta'; end if;
  if p_tipo = '13' then
    corte := coalesce(p_corte, make_date(extract(year from per.fecha_fin)::int, 12, 31));
    ini := make_date(extract(year from corte)::int, 1, 1);
    concepto := 'Décimo tercer mes';
  elsif p_tipo = '14' then
    corte := coalesce(p_corte, make_date(extract(year from per.fecha_fin)::int, 6, 30));
    ini := case when extract(month from corte) >= 7 then make_date(extract(year from corte)::int, 7, 1)
                else make_date(extract(year from corte)::int - 1, 7, 1) end;
    concepto := 'Décimo cuarto mes';
  else raise exception 'Tipo inválido'; end if;
  for r in select e.* from pl_empleados e where e.empresa_id = per.empresa_id and e.activo and e.recibe_salario and e.salario_mensual > 0 loop
    v_desde := greatest(ini, coalesce(r.fecha_ingreso, ini));
    v_dias := least(360, corte - v_desde + 1);
    continue when v_dias <= 0;
    perform pl__set_mov(p_periodo, r.id, 'ingreso', concepto, round(r.salario_mensual * v_dias / 360.0, 2), null);
    n := n + 1;
  end loop;
  return n;
end $function$;
