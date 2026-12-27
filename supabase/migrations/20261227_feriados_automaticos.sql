-- Feriados automáticos (v88)
-- Un feriado "libre para todos" que se agrega en Ajustes queda marcado solo como
-- R · Feriado (día libre pagado) en la asistencia de todos los empleados de las planillas
-- de salario abiertas, y en las que se generen después. Así aparece en los comprobantes.
-- No cambia montos: el día R ya se pagaba completo (8 horas).
-- Se respetan vacaciones, incapacidades, faltas, permisos, días antes del ingreso y quien
-- marcó entrada ese día (trabajó: supervisión decide si es "Feriado trabajado").

alter table public.pl_feriados add column if not exists para_todos boolean not null default true;
comment on column public.pl_feriados.para_todos is 'true: todos descansan ese día (se marca solo en la asistencia). false: cada empleado lo pide para otro día desde Mi tiempo.';

alter table public.pl_asistencia add column if not exists feriado_id uuid references public.pl_feriados(id) on delete set null;
create index if not exists pl_asistencia_feriado_id_idx on public.pl_asistencia(feriado_id) where feriado_id is not null;

-- Marca R en las filas T de planillas abiertas que caen en feriados "para todos".
-- p_feriado: solo ese feriado (null = todos los activos). p_filas: solo esas filas (null = todas).
create or replace function public.pl__aplicar_feriados(p_feriado uuid default null, p_filas uuid[] default null)
returns integer language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update pl_asistencia a
     set marca = 'R', horas = 8, minutos_tarde = 0, nota = 'Feriado: ' || f.nombre, feriado_id = f.id
    from pl_feriados f, pl_periodos p, pl_empleados e
   where f.activo and f.para_todos
     and (p_feriado is null or f.id = p_feriado)
     and (p_filas is null or a.id = any(p_filas))
     and a.fecha = f.fecha and a.empresa_id is not distinct from f.empresa_id
     and p.id = a.periodo_id and p.estado = 'abierta' and p.tipo = 'salario'
     and e.id = a.empleado_id and e.tipo_vinculo is distinct from 'colaborador'
     and a.marca = 'T' and not a.feriado
     and not exists (select 1 from pl_marcajes m where m.empleado_id = a.empleado_id and m.fecha = a.fecha and not coalesce(m.anulado, false));
  get diagnostics n = row_count;
  return n;
end $$;

-- Quita la marca automática de un feriado (vuelve a T) en planillas abiertas.
create or replace function public.pl__quitar_feriado(p_feriado uuid)
returns integer language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update pl_asistencia a set marca = 'T', horas = 8, nota = null, feriado_id = null
    from pl_periodos p
   where a.feriado_id = p_feriado and a.marca = 'R'
     and p.id = a.periodo_id and p.estado = 'abierta';
  get diagnostics n = row_count;
  update pl_asistencia a set feriado_id = null
    from pl_periodos p
   where a.feriado_id = p_feriado and p.id = a.periodo_id and p.estado = 'abierta';
  return n;
end $$;

revoke all on function public.pl__aplicar_feriados(uuid, uuid[]) from public, anon, authenticated;
revoke all on function public.pl__quitar_feriado(uuid) from public, anon, authenticated;
grant execute on function public.pl__aplicar_feriados(uuid, uuid[]) to pl_definer;  -- lo usa pl_generar_asistencia

-- Al agregar, cambiar, apagar o borrar un feriado, la asistencia de las planillas abiertas se ajusta sola.
create or replace function public.pl_tg_feriado_asistencia()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  -- Al borrar corre ANTES, porque la llave foránea deja feriado_id en null.
  if tg_op in ('UPDATE', 'DELETE') then
    perform pl__quitar_feriado(old.id);
  end if;
  if tg_op in ('INSERT', 'UPDATE') and new.activo and new.para_todos then
    perform pl__aplicar_feriados(new.id, null);
  end if;
  return case when tg_op = 'DELETE' then old else null end;
end $$;
revoke all on function public.pl_tg_feriado_asistencia() from public, anon, authenticated;

drop trigger if exists pl_feriado_asistencia on public.pl_feriados;
create trigger pl_feriado_asistencia
  after insert or update of fecha, nombre, activo, para_todos on public.pl_feriados
  for each row execute function public.pl_tg_feriado_asistencia();
drop trigger if exists pl_feriado_asistencia_borrar on public.pl_feriados;
create trigger pl_feriado_asistencia_borrar
  before delete on public.pl_feriados
  for each row execute function public.pl_tg_feriado_asistencia();

-- Generar asistencia: los días nuevos que caen en feriados "para todos" nacen como R.
create or replace function public.pl_generar_asistencia(p_periodo uuid)
 returns integer
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare per pl_periodos; n int; r pl_permisos; h pl_horas_extra; v_ids uuid[];
begin
  if not pl_es_supervisor() then raise exception 'Sin permiso de supervisor'; end if;
  select * into per from pl_periodos where id = p_periodo;
  if per.tipo <> 'salario' then return 0; end if;
  if per.estado <> 'abierta' then raise exception 'El período está cerrado'; end if;
  with ins as (
    insert into pl_asistencia (periodo_id, empleado_id, fecha, marca, horas)
    select per.id, e.id, d::date,
           case when e.fecha_ingreso is not null and d::date < e.fecha_ingreso then 'N'
                when extract(dow from d) <> 0 and exists (select 1 from pl_vacaciones v where v.empleado_id = e.id and v.tipo = 'solicitud'
                       and v.estado = 'aprobada' and d::date between v.desde and v.hasta) then 'V'
                else 'T' end,
           case when e.fecha_ingreso is not null and d::date < e.fecha_ingreso then 0 else 8 end
      from pl_empleados e, generate_series(per.fecha_inicio, per.fecha_fin, interval '1 day') d
     where e.activo and e.recibe_salario and (e.fecha_ingreso is null or e.fecha_ingreso <= per.fecha_fin)
    on conflict (periodo_id, empleado_id, fecha) do nothing
    returning id)
  select array_agg(id), count(*) into v_ids, n from ins;
  if n > 0 then
    perform pl__aplicar_feriados(null, v_ids);
    for r in select * from pl_permisos where estado = 'aprobado' and hasta >= per.fecha_inicio and desde <= per.fecha_fin loop
      perform pl__aplicar_permiso(r);
    end loop;
    for h in select * from pl_horas_extra where tipo = 'descanso' and estado = 'aprobada' and fecha between per.fecha_inicio and per.fecha_fin loop
      perform pl__aplicar_descanso(h);
    end loop;
  end if;
  return n;
end $function$;

-- Mi tiempo: un feriado "para todos" no se pide; se muestra como libre para todos.
create or replace function public.pl_mis_feriados(p_emp uuid default null::uuid)
 returns table(id uuid, nombre text, fecha date, vence date, estado text, permiso_id uuid, tomado_el date)
 language plpgsql
 stable security definer
 set search_path to 'public'
as $function$
declare v_emp uuid := coalesce(p_emp, pl_mi_empleado()); e pl_empleados;
begin
  if not pl_es_supervisor() and v_emp is distinct from pl_mi_empleado() then raise exception 'Sin permiso'; end if;
  select * into e from pl_empleados where pl_empleados.id = v_emp;
  if e.tipo_vinculo = 'colaborador' then return; end if;
  return query
  select f.id, f.nombre, f.fecha, f.vence,
         case when f.para_todos then 'libre'
              when p.estado = 'aprobado' then 'tomado' when p.estado = 'pendiente' then 'solicitado'
              when f.vence is not null and f.vence < pl__hoy() then 'vencido' else 'disponible' end,
         p.id, p.desde
    from pl_feriados f
    left join lateral (select x.* from pl_permisos x where x.feriado_id = f.id and x.empleado_id = v_emp and x.estado in ('pendiente','aprobado')
                        order by x.solicitado_en desc limit 1) p on true
   where f.activo and (e.fecha_ingreso is null or e.fecha_ingreso <= f.fecha)
   order by f.fecha desc, f.nombre;
end $function$;

create or replace function public.pl_solicitar_feriado(p_feriado uuid, p_fecha date, p_nota text default null::text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_emp uuid := pl_mi_empleado(); f pl_feriados; e pl_empleados; v_id uuid;
begin
  if v_emp is null then raise exception 'Usuario sin empleado'; end if;
  select * into e from pl_empleados where id = v_emp;
  select * into f from pl_feriados where id = p_feriado;
  if f.id is null or not f.activo then raise exception 'Ese feriado no está disponible'; end if;
  if f.para_todos then raise exception 'Ese feriado es libre para todos; no hace falta pedirlo'; end if;
  if e.fecha_ingreso is not null and e.fecha_ingreso > f.fecha then raise exception 'Ese feriado es anterior a tu fecha de ingreso'; end if;
  if p_fecha is null then raise exception 'Elige el día que quieres tomar'; end if;
  if f.vence is not null and p_fecha > f.vence then raise exception 'Ese feriado se puede tomar hasta el %', to_char(f.vence, 'DD/MM/YYYY'); end if;
  if p_fecha < pl__hoy() - 31 then raise exception 'Elige una fecha del último mes o futura'; end if;
  if extract(dow from p_fecha) = 0 then raise exception 'El domingo no es día laboral; elige otro día'; end if;
  if exists (select 1 from pl_permisos where feriado_id = f.id and empleado_id = v_emp and estado in ('pendiente','aprobado')) then
    raise exception 'Ya solicitaste o tomaste este feriado';
  end if;
  if exists (select 1 from pl_permisos where empleado_id = v_emp and estado in ('pendiente','aprobado') and p_fecha between desde and hasta) then
    raise exception 'Ya tienes un permiso en esa fecha';
  end if;
  if exists (select 1 from pl_vacaciones where empleado_id = v_emp and tipo = 'solicitud' and estado in ('pendiente','aprobada') and p_fecha between desde and hasta) then
    raise exception 'Ya tienes vacaciones en esa fecha';
  end if;
  insert into pl_permisos (empleado_id, goce, desde, hasta, horas, dias, motivo, feriado_id)
  values (v_emp, true, p_fecha, p_fecha, null, 1, 'Feriado: ' || f.nombre || coalesce(' · ' || nullif(trim(p_nota), ''), ''), f.id)
  returning id into v_id;
  return jsonb_build_object('id', v_id);
end $function$;

-- Ponerse al día: feriados "para todos" que ya existen y caen en planillas abiertas
-- (hoy: Navidad 25 y 26 de diciembre, Año Nuevo 1 y 2 de enero en la 2ª quincena de diciembre).
select public.pl__aplicar_feriados(null, null);

-- Desglose del salario en el comprobante: el salario de la quincena (120 h menos lo no laborado)
-- se reparte en Salario ordinario, Feriados, Vacaciones, Incapacidad y Permisos con goce, con horas,
-- tarifa y días de cada uno. Lo no pagado (faltas, permisos sin goce, horas no laboradas) sale como
-- línea informativa sin monto. El total de ingresos y el neto quedan exactamente igual que antes.
-- Solo afecta planillas abiertas y nuevas: las cerradas guardan su comprobante.
create or replace function public.pl__calc(p_periodo uuid, p_emp uuid)
 returns jsonb
 language plpgsql
 stable security definer
 set search_path to 'public'
as $function$
declare
  per pl_periodos; e pl_empleados; r record;
  ing jsonb := '[]'::jsonb; ded jsonb := '[]'::jsonb;
  hora numeric; v numeric; v_desc numeric; v_horas numeric; v_he numeric; v_fer int; v_min numeric; n int;
  v_sum numeric; v_det text; t_ing numeric := 0; t_ded numeric := 0;
  v_dias jsonb := '{}'::jsonb;
  v_rest numeric; v_h numeric; v_m numeric; v_mtot numeric; v_mpart numeric := 0; v_aus text;
  pagadas jsonb := '[]'::jsonb; xp jsonb;
begin
  if not pl_es_admin() and p_emp is distinct from pl_mi_empleado() then raise exception 'Solo administradores de planilla'; end if;
  select * into per from pl_periodos where id = p_periodo;
  select * into e from pl_empleados where id = p_emp;

  -- Todos los montos de ingresos y deducciones se redondean a lempiras enteros (sin centavos)
  if per.tipo = 'salario' then
    hora := coalesce(e.salario_mensual,0) / 240.0;
    select coalesce(sum(greatest(0, 8 - horas)),0), coalesce(sum(horas_extra),0),
           count(*) filter (where feriado), coalesce(sum(minutos_tarde),0), count(*)
      into v_desc, v_he, v_fer, v_min, n
      from pl_asistencia a where a.periodo_id = p_periodo and a.empleado_id = p_emp;
    select coalesce(jsonb_object_agg(marca, c), '{}'::jsonb) into v_dias
      from (select marca, count(*) c from pl_asistencia where periodo_id = p_periodo and empleado_id = p_emp group by marca) x;
    v_horas := greatest(0, 120 - v_desc);
    v_mtot := round(v_horas * hora);

    -- días pagados que no son trabajo ordinario
    v_rest := v_horas;
    for r in
      select k.concepto, count(a.*) dias, coalesce(sum(least(a.horas, 8)),0) horas,
             string_agg(to_char(a.fecha,'DD/MM'), ', ' order by a.fecha) fechas
        from (values ('R','Feriados',1),('V','Vacaciones',2),('I','Incapacidad',3),('L','Permisos con goce',4)) k(marca, concepto, orden)
        join pl_asistencia a on a.marca = k.marca and a.periodo_id = p_periodo and a.empleado_id = p_emp and a.horas > 0
       group by k.concepto, k.orden order by k.orden
    loop
      v_h := least(r.horas, v_rest);
      if v_h > 0 then
        v_m := round(v_h * hora);
        v_mpart := v_mpart + v_m; v_rest := v_rest - v_h;
        pagadas := pagadas || jsonb_build_object('concepto', r.concepto, 'tiempo', v_h, 'tarifa', round(hora,2), 'monto', v_m,
                                                 'dias', round(v_h / 8.0, 2), 'detalle', r.fechas);
      end if;
    end loop;
    ing := ing || jsonb_build_object('concepto','Salario ordinario','tiempo',v_rest,'tarifa',round(hora,2),'monto',v_mtot - v_mpart,
                                     'dias', round(v_rest / 8.0, 2));
    for xp in select * from jsonb_array_elements(pagadas) loop ing := ing || xp; end loop;

    -- lo no pagado: solo informativo (ya está restado de las horas)
    if v_desc > 0 then
      select string_agg(t, ' · ' order by o) into v_aus from (
        select 1 o, case when count(*) = 1 then 'Falta' else 'Faltas' end || ': ' || string_agg(to_char(fecha,'DD/MM'), ', ' order by fecha) t
          from pl_asistencia where periodo_id = p_periodo and empleado_id = p_emp and marca = 'F' and horas < 8 having count(*) > 0
        union all
        select 2, 'Permiso sin goce: ' || string_agg(to_char(fecha,'DD/MM'), ', ' order by fecha)
          from pl_asistencia where periodo_id = p_periodo and empleado_id = p_emp and marca = 'P' and horas < 8 having count(*) > 0
        union all
        select 3, 'Antes de ingresar o después de la baja: ' || count(*) || case when count(*) = 1 then ' día' else ' días' end
          from pl_asistencia where periodo_id = p_periodo and empleado_id = p_emp and marca = 'N' and horas < 8 having count(*) > 0
        union all
        select 4, 'Horas no laboradas: ' || string_agg(to_char(fecha,'DD/MM') || ' ' || pl__hhmm(8 - horas), ', ' order by fecha)
          from pl_asistencia where periodo_id = p_periodo and empleado_id = p_emp and marca not in ('F','P','N') and horas < 8 having count(*) > 0) s;
      ing := ing || jsonb_build_object('concepto','No laborado','tiempo',v_desc,'tarifa',round(hora,2),'monto',0,
                                       'dias', round(v_desc / 8.0, 2), 'info', true, 'descontado', round(v_desc * hora), 'detalle', v_aus);
    end if;

    if coalesce(e.seguro_medico,0) > 0 then
      ing := ing || jsonb_build_object('concepto','Seguro médico','monto',round(e.seguro_medico));
    end if;
    if v_he > 0 then
      ing := ing || jsonb_build_object('concepto','Horas extra diurnas','tiempo',v_he,'tarifa',round(hora*1.25,2),'monto',round(v_he*hora*1.25));
    end if;
    if v_fer > 0 then
      ing := ing || jsonb_build_object('concepto','Feriados trabajados','tiempo',v_fer*8,'tarifa',round(hora,2),'monto',round(v_fer*8*hora),'dias',v_fer);
    end if;
    if v_min > 0 then
      ded := ded || jsonb_build_object('concepto','Llegadas tarde','detalle',pl__hhmm(v_min / 60.0),'monto',round(v_min*coalesce(e.salario_mensual,0)/14400.0));
    end if;
  end if;

  if per.tipo = 'salario' then
    select coalesce(sum(horas),0), string_agg(to_char(fecha,'DD/MM') || ': ' || pl__hhmm(horas), ' · ' order by fecha)
      into v_sum, v_det from pl_horas_extra
     where periodo_id = p_periodo and empleado_id = p_emp and tipo = 'extra' and estado = 'aprobada' and destino = 'pagar';
    if v_sum > 0 then
      hora := coalesce(e.salario_mensual,0) / 240.0;
      ing := ing || jsonb_build_object('concepto','Horas extra','tiempo',v_sum,'tarifa',round(hora * coalesce(pl_par('factor_he')::numeric,1.25),2),
                                       'monto',round(v_sum * hora * coalesce(pl_par('factor_he')::numeric,1.25)),'detalle',v_det);
    end if;
  end if;

  for r in select * from pl_movimientos where periodo_id = p_periodo and empleado_id = p_emp and tipo = 'ingreso' order by orden, creado_en loop
    ing := ing || jsonb_build_object('concepto',r.concepto,'monto',round(r.monto),'detalle',r.detalle);
  end loop;

  select coalesce(sum(monto),0), string_agg(to_char(fecha,'DD/MM') || ': L ' || to_char(monto,'FM999,990'), ' · ' order by fecha)
    into v_sum, v_det from pl_adelantos where periodo_id = p_periodo and empleado_id = p_emp and estado = 'aprobado';
  if v_sum > 0 then
    ded := ded || jsonb_build_object('concepto', case when per.tipo='salario' then 'Adelanto de salario' else 'Vales / adelantos' end,
                                     'monto', round(v_sum), 'detalle', v_det);
  end if;

  for r in
    select p.*, p.monto_total - coalesce((select sum(pp.monto) from pl_prestamo_pagos pp
                                           where pp.prestamo_id = p.id and not pp.anulado
                                             and pp.periodo_id is distinct from p_periodo),0) as saldo
      from pl_prestamos p
     where p.empleado_id = p_emp and p.activo and p.aplica_en = per.tipo
       and (p.fecha is null or p.fecha <= per.fecha_fin)
     order by p.fecha nulls first, p.codigo
  loop
    if r.saldo >= 0.5 then
      v := round(least(r.cuota, r.saldo));
      ded := ded || jsonb_build_object('concepto','Préstamo ' || r.codigo,'monto',v,'saldo',greatest(0, round(r.saldo - v,2)),
                                       'prestamo_id',r.id,'detalle',r.descripcion);
    end if;
  end loop;

  for r in select * from pl_movimientos where periodo_id = p_periodo and empleado_id = p_emp and tipo = 'deduccion' order by orden, creado_en loop
    ded := ded || jsonb_build_object('concepto',r.concepto,'monto',round(r.monto),'detalle',r.detalle);
  end loop;

  select coalesce(sum((x->>'monto')::numeric),0) into t_ing from jsonb_array_elements(ing) x;
  select coalesce(sum((x->>'monto')::numeric),0) into t_ded from jsonb_array_elements(ded) x;

  return jsonb_build_object(
    'empleado_id', e.id, 'numero_empleado', e.numero, 'nombre', e.nombre, 'identidad', e.identidad,
    'cargo', e.cargo, 'area', e.area, 'salario_mensual', e.salario_mensual, 'fecha_ingreso', e.fecha_ingreso,
    'metodo_pago', e.metodo_pago, 'banco', e.banco, 'cuenta', e.cuenta,
    'periodo', jsonb_build_object('id',per.id,'codigo',per.codigo,'tipo',per.tipo,'nombre',per.nombre,
                                  'fecha_inicio',per.fecha_inicio,'fecha_fin',per.fecha_fin,'fecha_pago',per.fecha_pago),
    'asistencia', case when per.tipo='salario' then jsonb_build_object('registros',n,'horas_descontadas',v_desc,
                     'horas_extra',v_he,'feriados',v_fer,'minutos_tarde',v_min,'marcas',v_dias) end,
    'ingresos', ing, 'deducciones', ded,
    'total_ingresos', t_ing, 'total_deducciones', t_ded, 'neto', t_ing - t_ded);
end $function$;
