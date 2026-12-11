-- Cambio de odómetro: cuando a una moto le cambian el odómetro, las lecturas vuelven a empezar.
-- Cada cambio abre una serie nueva: las validaciones solo comparan con lecturas de la misma serie.
-- "fecha" = primer día en que se usa el odómetro nuevo.

grant create on schema public to pl_definer;

create table if not exists pl_odometro_cambios (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null default pl_empresa_actual() references pl_empresas(id) on delete cascade,
  empleado_id uuid not null references pl_empleados(id) on delete cascade,
  fecha date not null,
  lectura_anterior numeric check (lectura_anterior >= 0),
  lectura_nueva numeric not null default 0 check (lectura_nueva >= 0),
  nota text,
  registrado_por uuid default auth.uid() references auth.users(id),
  registrado_en timestamptz not null default now(),
  unique (empleado_id, fecha)
);

alter table pl_odometro_cambios enable row level security;
revoke all on pl_odometro_cambios from anon;
grant select, insert, update, delete on pl_odometro_cambios to authenticated;
grant select, insert, update, delete on pl_odometro_cambios to pl_definer;

drop policy if exists pl_definer_todo on pl_odometro_cambios;
create policy pl_definer_todo on pl_odometro_cambios to pl_definer using (true) with check (true);
drop policy if exists pl_empresa on pl_odometro_cambios;
create policy pl_empresa on pl_odometro_cambios as restrictive
  using (empresa_id = (select pl_empresa_actual())) with check (empresa_id = (select pl_empresa_actual()));
drop policy if exists pl_vigente_ins on pl_odometro_cambios;
create policy pl_vigente_ins on pl_odometro_cambios as restrictive for insert with check ((select pl_empresa_vigente()));
drop policy if exists pl_vigente_upd on pl_odometro_cambios;
create policy pl_vigente_upd on pl_odometro_cambios as restrictive for update using ((select pl_empresa_vigente()));
drop policy if exists pl_vigente_del on pl_odometro_cambios;
create policy pl_vigente_del on pl_odometro_cambios as restrictive for delete using ((select pl_empresa_vigente()));
drop policy if exists pl_odoc_sel on pl_odometro_cambios;
create policy pl_odoc_sel on pl_odometro_cambios for select to authenticated
  using ((select pl_es_admin()) or empleado_id = (select pl_mi_empleado()));
drop policy if exists pl_odoc_ins on pl_odometro_cambios;
create policy pl_odoc_ins on pl_odometro_cambios for insert to authenticated with check ((select pl_es_admin()));
drop policy if exists pl_odoc_upd on pl_odometro_cambios;
create policy pl_odoc_upd on pl_odometro_cambios for update to authenticated using ((select pl_es_admin())) with check ((select pl_es_admin()));
drop policy if exists pl_odoc_del on pl_odometro_cambios;
create policy pl_odoc_del on pl_odometro_cambios for delete to authenticated using ((select pl_es_admin()));

drop trigger if exists pl_odometro_cambios_audit on pl_odometro_cambios;
create trigger pl_odometro_cambios_audit after insert or update or delete on pl_odometro_cambios
  for each row execute function pl_tg_auditoria();

-- Rango [desde, hasta) de la serie de odómetro a la que pertenece una fecha
create or replace function pl__odo_serie(p_emp uuid, p_fecha date, out desde date, out hasta date)
language sql stable security definer set search_path = public as $$
  select coalesce((select max(fecha) from pl_odometro_cambios where empleado_id = p_emp and fecha <= p_fecha), '-infinity'::date),
         coalesce((select min(fecha) from pl_odometro_cambios where empleado_id = p_emp and fecha > p_fecha), 'infinity'::date)
$$;
alter function pl__odo_serie(uuid, date) owner to pl_definer;
revoke execute on function pl__odo_serie(uuid, date) from public, anon;
grant execute on function pl__odo_serie(uuid, date) to authenticated;

create or replace function pl_registrar_odometro(p_tipo text, p_lectura numeric, p_lat double precision, p_lng double precision, p_precision double precision default null, p_nota text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare e pl_empleados; hoy date := pl__hoy(); v_ini numeric; v_ult numeric; v_id uuid; s record;
begin
  select * into e from pl_empleados where id = pl_mi_empleado();
  if e.id is null then raise exception 'Usuario sin empleado'; end if;
  if not e.recibe_combustible then raise exception 'No tienes asignado pago de combustible'; end if;
  if p_lat is null or p_lng is null then raise exception 'Activa la ubicación (GPS) para registrar el odómetro'; end if;
  if p_lectura is null or p_lectura < 0 then raise exception 'Escribe la lectura del odómetro'; end if;
  if p_tipo not in ('inicio','fin') then raise exception 'Tipo inválido'; end if;
  if exists (select 1 from pl_odometro where empleado_id = e.id and fecha = hoy and tipo = p_tipo) then
    raise exception 'Ya registraste el % del día', case when p_tipo='inicio' then 'inicio' else 'final' end;
  end if;
  if p_tipo = 'fin' then
    select lectura into v_ini from pl_odometro where empleado_id = e.id and fecha = hoy and tipo = 'inicio';
    if v_ini is null then raise exception 'Primero registra el inicio del día'; end if;
    if p_lectura < v_ini then raise exception 'La lectura final (%) es menor que la de inicio (%)', p_lectura, v_ini; end if;
  else
    -- solo se compara con lecturas del odómetro actual (después del último cambio de odómetro)
    select * into s from pl__odo_serie(e.id, hoy);
    select max(lectura) into v_ult from pl_odometro where empleado_id = e.id and fecha >= s.desde and fecha < s.hasta;
    if v_ult is not null and p_lectura < v_ult then raise exception 'La lectura no puede ser menor que la última registrada (%)', v_ult; end if;
  end if;
  insert into pl_odometro (empleado_id, fecha, tipo, lectura, lat, lng, precision_m, nota)
  values (e.id, hoy, p_tipo, p_lectura, p_lat, p_lng, p_precision, nullif(trim(p_nota),'')) returning id into v_id;
  return jsonb_build_object('id', v_id, 'km', case when p_tipo='fin' then p_lectura - v_ini end);
end $$;
alter function pl_registrar_odometro(text, numeric, double precision, double precision, double precision, text) owner to pl_definer;

create or replace function pl_registrar_odometro_foto(p_fecha date, p_tipo text, p_lectura numeric, p_foto text, p_lat double precision default null, p_lng double precision default null, p_precision double precision default null, p_nota text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare emp uuid := pl_mi_empleado(); hoy date := pl__hoy(); v_ini numeric; v_fin numeric; v_prev record; v_sig record; r jsonb; s record;
begin
  if emp is null then raise exception 'Tu usuario no está vinculado a un empleado'; end if;
  if p_tipo not in ('inicio','fin') then raise exception 'Tipo de lectura no válido'; end if;
  if coalesce(p_foto,'') = '' or p_foto not like emp::text || '/%' then raise exception 'Falta la foto del odómetro'; end if;
  if p_fecha > hoy then raise exception 'No se puede registrar una fecha futura'; end if;
  if p_fecha < hoy - 31 then raise exception 'Solo se pueden registrar los últimos 31 días. Para fechas anteriores, pídelo a administración'; end if;
  if coalesce(p_lectura, -1) < 0 then raise exception 'Escribe la lectura del odómetro'; end if;
  if exists (select 1 from pl_odometro where empleado_id = emp and fecha = p_fecha and tipo = p_tipo) then
    raise exception 'Ya registraste el % de ese día', case when p_tipo = 'inicio' then 'inicio' else 'fin' end;
  end if;

  select lectura into v_ini from pl_odometro where empleado_id = emp and fecha = p_fecha and tipo = 'inicio';
  select lectura into v_fin from pl_odometro where empleado_id = emp and fecha = p_fecha and tipo = 'fin';
  if p_tipo = 'fin' then
    if v_ini is null then raise exception 'Primero registra el inicio de ese día'; end if;
    if p_lectura < v_ini then raise exception 'La lectura final (% km) es menor que la inicial (% km)', p_lectura, v_ini; end if;
  elsif v_fin is not null and p_lectura > v_fin then
    raise exception 'La lectura inicial (% km) es mayor que la final de ese día (% km)', p_lectura, v_fin;
  end if;

  -- el kilometraje debe ir en orden con los otros días del mismo odómetro (un cambio de odómetro empieza otra serie)
  select * into s from pl__odo_serie(emp, p_fecha);
  select fecha, lectura into v_prev from pl_odometro where empleado_id = emp and fecha < p_fecha and fecha >= s.desde order by fecha desc, lectura desc limit 1;
  if v_prev.lectura is not null and p_lectura < v_prev.lectura then
    raise exception 'La lectura (% km) es menor que la del % (% km)', p_lectura, to_char(v_prev.fecha, 'DD/MM'), v_prev.lectura;
  end if;
  select fecha, lectura into v_sig from pl_odometro where empleado_id = emp and fecha > p_fecha and fecha < s.hasta order by fecha asc, lectura asc limit 1;
  if v_sig.lectura is not null and p_lectura > v_sig.lectura then
    raise exception 'La lectura (% km) es mayor que la del % (% km)', p_lectura, to_char(v_sig.fecha, 'DD/MM'), v_sig.lectura;
  end if;

  if p_fecha = hoy and p_lat is not null then
    -- hoy: usa el registro normal (hora y GPS) y le agrega la foto
    r := pl_registrar_odometro(p_tipo => p_tipo, p_lectura => p_lectura, p_lat => p_lat, p_lng => p_lng, p_precision => p_precision, p_nota => p_nota);
    update pl_odometro set foto_path = p_foto where empleado_id = emp and fecha = p_fecha and tipo = p_tipo;
  else
    insert into pl_odometro (empleado_id, fecha, tipo, lectura, nota, foto_path, atrasado)
    values (emp, p_fecha, p_tipo, p_lectura, nullif(trim(p_nota), ''), p_foto, p_fecha < hoy);
    r := '{}'::jsonb;
  end if;

  if p_tipo = 'fin' then r := coalesce(r, '{}'::jsonb) || jsonb_build_object('km', p_lectura - v_ini); end if;
  return coalesce(r, '{}'::jsonb);
end $$;
alter function pl_registrar_odometro_foto(date, text, numeric, text, double precision, double precision, double precision, text) owner to pl_definer;

revoke execute on function pl_registrar_odometro(text, numeric, double precision, double precision, double precision, text) from public, anon;
revoke execute on function pl_registrar_odometro_foto(date, text, numeric, text, double precision, double precision, double precision, text) from public, anon;
revoke create on schema public from pl_definer;
