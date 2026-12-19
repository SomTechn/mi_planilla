-- v81 (19-dic-2026). Pagos aparte: pagar a un empleado fuera de las fechas de salario y comisiones
-- (horas extra del banco de horas u otros conceptos), con su propio comprobante (PA-AAAAMM-NNN).
-- Usa la misma tabla de los pagos de combustible y depreciación (pl_pagos_extra), con tipo 'aparte'.
-- Las horas extra pagadas aparte quedan como "pagadas" en el banco y NO entran a ninguna planilla.

-- 1) nuevo tipo de pago aparte
alter table public.pl_pagos_extra drop constraint pl_pagos_extra_tipo_check;
alter table public.pl_pagos_extra add constraint pl_pagos_extra_tipo_check check (tipo = any (array['combustible'::text, 'depreciacion'::text, 'aparte'::text]));

-- 2) horas extra pagadas con un comprobante aparte
alter table public.pl_horas_extra add column if not exists pago_extra_id uuid references public.pl_pagos_extra(id);
create index if not exists pl_horas_extra_pago_extra_idx on public.pl_horas_extra (pago_extra_id) where pago_extra_id is not null;

-- 3) numeración: PA-AAAAMM-NNN
create or replace function public.pl__numero_extra(p_tipo text, p_fecha date)
 returns text
 language sql
 security definer
 set search_path to 'public'
as $function$
  select (case p_tipo when 'combustible' then 'COMB-' when 'aparte' then 'PA-' else 'DEP-' end) || to_char(p_fecha, 'YYYYMM') || '-' ||
         lpad((count(*) + 1)::text, 3, '0')
    from pl_pagos_extra where tipo = p_tipo and to_char(fecha_pago, 'YYYYMM') = to_char(p_fecha, 'YYYYMM')
$function$;

-- 4) crear un pago aparte
-- p_horas: ids de horas extra aprobadas que están en el banco (destino 'compensar') del mismo empleado
-- p_lineas: [{"concepto": "Bono", "monto": 500, "detalle": "..."}] (montos positivos, con centavos)
create or replace function public.pl_crear_pago_aparte(p_emp uuid, p_fecha_pago date, p_metodo text, p_titulo text,
  p_horas uuid[] default '{}', p_lineas jsonb default '[]'::jsonb, p_nota text default null)
 returns uuid
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare e pl_empleados; h pl_horas_extra; x jsonb; v_id uuid; v_num text; b jsonb;
  hora numeric; fh numeric := coalesce(pl_par('factor_he')::numeric, 1.25);
  t_h numeric := 0; m_h numeric := 0; det_h text; d_ini date; d_fin date; n_h int := 0;
  lineas jsonb := '[]'::jsonb; total numeric := 0; v_monto numeric; v_hoy text := to_char(pl__hoy(), 'DD/MM/YYYY');
  v_titulo text := coalesce(nullif(trim(p_titulo), ''), 'Pago aparte');
begin
  if not pl_es_admin() then raise exception 'Solo administradores de planilla'; end if;
  select * into e from pl_empleados where id = p_emp and empresa_id = pl_empresa_actual();
  if e.id is null then raise exception 'Empleado no encontrado'; end if;
  if p_fecha_pago is null then raise exception 'Escribe la fecha de pago'; end if;
  if coalesce(p_metodo, '') not in ('EFECTIVO', 'TRANSFERENCIA') then raise exception 'Elige la forma de pago'; end if;

  -- horas extra del banco
  if coalesce(array_length(p_horas, 1), 0) > 0 then
    if not e.recibe_salario or coalesce(e.salario_mensual, 0) <= 0 then raise exception '% no tiene salario mensual; no se le pueden calcular horas extra', e.nombre; end if;
    hora := e.salario_mensual / 240.0;
    for h in select * from pl_horas_extra where id = any(p_horas) order by fecha for update loop
      if h.empleado_id <> e.id then raise exception 'Hay horas extra de otro empleado'; end if;
      if h.tipo <> 'extra' or h.estado <> 'aprobada' then raise exception 'Solo se pueden pagar horas extra aprobadas'; end if;
      if h.destino is distinct from 'compensar' or h.pago_extra_id is not null then raise exception 'Las horas del % ya están en pago', to_char(h.fecha, 'DD/MM'); end if;
      t_h := t_h + h.horas; n_h := n_h + 1;
      d_ini := least(coalesce(d_ini, h.fecha), h.fecha); d_fin := greatest(coalesce(d_fin, h.fecha), h.fecha);
      det_h := concat_ws(' · ', det_h, to_char(h.fecha, 'DD/MM') || ': ' || pl__hhmm(h.horas));
    end loop;
    if n_h <> array_length(p_horas, 1) then raise exception 'No se encontraron algunas de esas horas extra'; end if;
    m_h := round(t_h * hora * fh, 2);
    lineas := lineas || jsonb_build_object('concepto', 'Horas extra', 'tiempo', t_h, 'tarifa', round(hora * fh, 2), 'monto', m_h, 'detalle', det_h);
    total := total + m_h;
  end if;

  -- otros conceptos
  for x in select * from jsonb_array_elements(coalesce(p_lineas, '[]'::jsonb)) loop
    v_monto := round(coalesce(nullif(x->>'monto', '')::numeric, 0), 2);
    if coalesce(trim(x->>'concepto'), '') = '' then raise exception 'Escribe el concepto de cada línea'; end if;
    if v_monto <= 0 then raise exception 'El monto de "%" debe ser mayor que cero', trim(x->>'concepto'); end if;
    lineas := lineas || jsonb_build_object('concepto', trim(x->>'concepto'), 'monto', v_monto, 'detalle', nullif(trim(x->>'detalle'), ''));
    total := total + v_monto;
  end loop;
  if total <= 0 then raise exception 'Agrega horas extra o al menos una línea con monto'; end if;

  v_num := pl__numero_extra('aparte', p_fecha_pago);
  insert into pl_pagos_extra(tipo, empleado_id, numero, periodo, desde, hasta, fecha_pago, monto, metodo, detalle, datos)
  values ('aparte', e.id, v_num, to_char(p_fecha_pago, 'YYYY-MM'), coalesce(d_ini, p_fecha_pago), coalesce(d_fin, p_fecha_pago), p_fecha_pago, total, p_metodo,
    v_titulo || case when t_h > 0 then ' · ' || pl__hhmm(t_h) || ' h' else '' end,
    jsonb_build_object('titulo', v_titulo, 'nombre', e.nombre, 'cargo', e.cargo, 'identidad', e.identidad, 'banco', e.banco, 'cuenta', e.cuenta,
      'metodo_pago', e.metodo_pago, 'lineas', lineas, 'nota', nullif(trim(p_nota), ''), 'horas', t_h))
  returning id into v_id;

  if n_h > 0 then
    update pl_horas_extra set destino = 'pagar', periodo_id = null, pago_extra_id = v_id,
           respuesta = concat_ws(' · ', nullif(trim(respuesta), ''), 'Pagada aparte con ' || v_num || ' el ' || v_hoy)
     where id = any(p_horas);
    -- no puede dejar el banco en negativo
    b := pl_banco_horas(e.id);
    if (b->>'disponible')::numeric < 0 then
      raise exception 'No alcanza el banco de horas de %: le quedarían % h. Ya usó o pidió descanso con parte de esas horas.',
        e.nombre, trim_scale(round((b->>'disponible')::numeric, 2));
    end if;
  end if;
  return v_id;
end $function$;

-- 5) anular: si era un pago aparte con horas extra, las horas regresan al banco
create or replace function public.pl_anular_pago_extra(p_id uuid, p_motivo text)
 returns void
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_num text;
begin
  if not pl_es_admin() then raise exception 'Solo administradores de planilla'; end if;
  if coalesce(trim(p_motivo),'') = '' then raise exception 'Escribe el motivo de la anulación'; end if;
  update pl_pagos_extra set anulado = true, motivo_anulacion = p_motivo, anulado_por = auth.uid(), anulado_en = now() where id = p_id and not anulado
  returning numero into v_num;
  if not found then raise exception 'Pago no encontrado o ya anulado'; end if;
  update pl_horas_extra set destino = 'compensar', periodo_id = null, pago_extra_id = null,
         respuesta = concat_ws(' · ', nullif(trim(respuesta), ''), 'Regresada al banco: se anuló ' || v_num || ' el ' || to_char(pl__hoy(), 'DD/MM/YYYY'))
   where pago_extra_id = p_id;
end $function$;

-- 6) una planilla nueva no toma horas que ya se pagaron aparte
create or replace function public.pl_tg_periodo_asignar()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
begin
  update pl_adelantos set periodo_id = new.id
   where periodo_id is null and estado = 'aprobado' and tipo = new.tipo
     and fecha >= new.fecha_inicio
     and fecha <= (case when new.tipo = 'salario' then new.fecha_fin else coalesce(new.fecha_pago, new.fecha_fin) end);
  if new.tipo = 'salario' then
    update pl_horas_extra set periodo_id = new.id
     where periodo_id is null and tipo = 'extra' and estado = 'aprobada' and destino = 'pagar' and pago_extra_id is null and fecha <= new.fecha_fin;
  end if;
  return new;
end $function$;

-- 7) "Regresar al banco" no aplica a horas pagadas aparte (se regresan anulando el comprobante)
do $do$
declare d text := pg_get_functiondef('public.pl_horas_extra_pago(uuid[], boolean, uuid)'::regprocedure);
  viejo text := $v$      if h.destino is distinct from 'pagar' then raise exception 'Las horas del % no están en pago', to_char(h.fecha, 'DD/MM'); end if;$v$;
  nuevo text := $n$      if h.destino is distinct from 'pagar' then raise exception 'Las horas del % no están en pago', to_char(h.fecha, 'DD/MM'); end if;
      if h.pago_extra_id is not null then raise exception 'Las horas del % se pagaron con un comprobante aparte; anula ese comprobante para regresarlas al banco', to_char(h.fecha, 'DD/MM'); end if;$n$;
begin
  if position(viejo in d) = 0 then raise exception 'pl_horas_extra_pago cambió; revisar la migración'; end if;
  execute replace(d, viejo, nuevo);
end $do$;

-- 8) aviso al empleado: "Tu pago de horas extra está listo" (usa el título del pago aparte)
do $do$
declare d text := pg_get_functiondef('private.pl_push_tg()'::regprocedure);
  viejo text := $v$case j->>'tipo' when 'depreciacion' then 'depreciación' else j->>'tipo' end$v$;
  nuevo text := $n$case j->>'tipo' when 'depreciacion' then 'depreciación' when 'aparte' then lower(coalesce(j->'datos'->>'titulo', 'pago aparte')) else j->>'tipo' end$n$;
begin
  if position(viejo in d) = 0 then raise exception 'pl_push_tg cambió; revisar la migración'; end if;
  execute replace(d, viejo, nuevo);
end $do$;

-- permisos y dueño como las demás funciones de planilla
grant create on schema public to pl_definer;
alter function public.pl_crear_pago_aparte(uuid, date, text, text, uuid[], jsonb, text) owner to pl_definer;
revoke create on schema public from pl_definer;
revoke execute on function public.pl_crear_pago_aparte(uuid, date, text, text, uuid[], jsonb, text) from public, anon;
grant execute on function public.pl_crear_pago_aparte(uuid, date, text, text, uuid[], jsonb, text) to authenticated;
