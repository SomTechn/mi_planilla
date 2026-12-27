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
