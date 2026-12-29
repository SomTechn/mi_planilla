-- v89 (29-dic-2026). Equipos de la empresa: inventario (celulares, computadoras, carros, motos…),
-- entrega a un empleado con condición, accesorios y fotos, devolución, historial y constancia de entrega.
-- El empleado ve "Mi equipo" y confirma que lo recibió (firma en pantalla), igual que confirma sus comprobantes.
-- Solo tablas pl_ (Mi Planilla). No toca nada de VerifyCredit.

grant create on schema public to pl_definer;

-- 1) inventario
create table if not exists pl_equipos (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null default pl_empresa_actual() references pl_empresas(id) on delete cascade,
  tipo text not null default 'celular' check (tipo in ('celular', 'computadora', 'tablet', 'carro', 'moto', 'otro')),
  nombre text not null check (length(trim(nombre)) between 1 and 120),   -- marca y modelo, ej. "Samsung Galaxy A15"
  codigo text,                 -- código interno o etiqueta de inventario (EQ-001)
  serie text,                  -- IMEI · número de serie · placa
  serie2 text,                 -- IMEI 2 · sistema operativo · VIN o chasis
  linea text,                  -- número de línea del celular
  cuenta text,                 -- cuenta de la empresa en el equipo (Google, usuario de Windows). Nunca la contraseña.
  anio int check (anio is null or anio between 1950 and 2100),
  color text,
  valor numeric(12, 2) check (valor is null or valor >= 0),
  fecha_compra date,
  accesorios text,             -- lo que va con el equipo: cargador, funda, casco…
  nota text,
  fotos text[] not null default '{}',
  estado text not null default 'activo' check (estado in ('activo', 'reparacion', 'baja')),
  baja_en date,
  baja_motivo text,
  creado_por uuid default auth.uid() references auth.users(id),
  creado_en timestamptz not null default now(),
  actualizado_en timestamptz not null default now()
);
create unique index if not exists pl_equipos_serie_uk on pl_equipos (empresa_id, tipo, lower(trim(serie))) where coalesce(trim(serie), '') <> '';
create index if not exists pl_equipos_empresa_idx on pl_equipos (empresa_id, tipo);

-- 2) entregas y devoluciones (una entrega abierta por equipo)
create table if not exists pl_equipo_asignaciones (
  id uuid primary key default gen_random_uuid(),
  empresa_id uuid not null default pl_empresa_actual() references pl_empresas(id) on delete cascade,
  equipo_id uuid not null references pl_equipos(id) on delete cascade,
  empleado_id uuid not null references pl_empleados(id) on delete cascade,
  folio text not null,
  entregado_en date not null,
  condicion_entrega text not null default 'bueno' check (condicion_entrega in ('nuevo', 'bueno', 'regular', 'malo')),
  accesorios_entrega text,
  nota_entrega text,
  km_entrega numeric check (km_entrega is null or km_entrega >= 0),
  fotos_entrega text[] not null default '{}',
  entregado_por uuid default auth.uid() references auth.users(id),
  confirmado_en timestamptz,   -- el empleado confirmó en su app que lo recibió
  firma text check (firma is null or (firma like 'data:image/png;base64,%' and length(firma) < 300000)),
  devuelto_en date,
  condicion_devolucion text check (condicion_devolucion is null or condicion_devolucion in ('bueno', 'regular', 'malo', 'danado', 'perdido')),
  nota_devolucion text,
  km_devolucion numeric check (km_devolucion is null or km_devolucion >= 0),
  fotos_devolucion text[] not null default '{}',
  recibido_por uuid references auth.users(id),
  creado_en timestamptz not null default now(),
  check (devuelto_en is null or devuelto_en >= entregado_en)
);
create unique index if not exists pl_equipo_asig_abierta_uk on pl_equipo_asignaciones (equipo_id) where devuelto_en is null;
create index if not exists pl_equipo_asig_emp_idx on pl_equipo_asignaciones (empleado_id, devuelto_en);
create unique index if not exists pl_equipo_asig_folio_uk on pl_equipo_asignaciones (empresa_id, folio);

-- 3) permisos: misma forma que las demás tablas de planilla
do $$
declare t text;
begin
  foreach t in array array['pl_equipos', 'pl_equipo_asignaciones'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on %I from anon', t);
    execute format('grant select, insert, update, delete on %I to authenticated, pl_definer', t);
    execute format('drop policy if exists pl_definer_todo on %I', t);
    execute format('create policy pl_definer_todo on %I to pl_definer using (true) with check (true)', t);
    execute format('drop policy if exists pl_empresa on %I', t);
    execute format('create policy pl_empresa on %I as restrictive using (empresa_id = (select pl_empresa_actual())) with check (empresa_id = (select pl_empresa_actual()))', t);
    execute format('drop policy if exists pl_vigente_ins on %I', t);
    execute format('create policy pl_vigente_ins on %I as restrictive for insert with check ((select pl_empresa_vigente()))', t);
    execute format('drop policy if exists pl_vigente_upd on %I', t);
    execute format('create policy pl_vigente_upd on %I as restrictive for update using ((select pl_empresa_vigente()))', t);
    execute format('drop policy if exists pl_vigente_del on %I', t);
    execute format('create policy pl_vigente_del on %I as restrictive for delete using ((select pl_empresa_vigente()))', t);
    execute format('drop trigger if exists %I on %I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on %I for each row execute function pl_tg_auditoria()', t || '_audit', t);
  end loop;
end $$;

-- el empleado ve solo los equipos que tiene o tuvo; administración ve y cambia todo
drop policy if exists pl_eq_sel on pl_equipos;
create policy pl_eq_sel on pl_equipos for select to authenticated using ((select pl_es_admin())
  or exists (select 1 from pl_equipo_asignaciones a where a.equipo_id = pl_equipos.id and a.empleado_id = (select pl_mi_empleado())));
drop policy if exists pl_eq_ins on pl_equipos;
create policy pl_eq_ins on pl_equipos for insert to authenticated with check ((select pl_es_admin()));
drop policy if exists pl_eq_upd on pl_equipos;
create policy pl_eq_upd on pl_equipos for update to authenticated using ((select pl_es_admin())) with check ((select pl_es_admin()));
drop policy if exists pl_eq_del on pl_equipos;
create policy pl_eq_del on pl_equipos for delete to authenticated using ((select pl_es_admin()));

drop policy if exists pl_eqa_sel on pl_equipo_asignaciones;
create policy pl_eqa_sel on pl_equipo_asignaciones for select to authenticated using ((select pl_es_admin()) or empleado_id = (select pl_mi_empleado()));
drop policy if exists pl_eqa_upd on pl_equipo_asignaciones;
create policy pl_eqa_upd on pl_equipo_asignaciones for update to authenticated using ((select pl_es_admin())) with check ((select pl_es_admin()));
drop policy if exists pl_eqa_del on pl_equipo_asignaciones;
create policy pl_eqa_del on pl_equipo_asignaciones for delete to authenticated using ((select pl_es_admin()));
-- las entregas se crean con pl_equipo_entregar (folio y validaciones); no hay insert directo

create or replace function pl__tg_equipo_actualizado() returns trigger language plpgsql set search_path = public as $$
begin new.actualizado_en := now(); return new; end $$;
drop trigger if exists pl_equipos_actualizado on pl_equipos;
create trigger pl_equipos_actualizado before update on pl_equipos for each row execute function pl__tg_equipo_actualizado();

-- 4) entregar un equipo a un empleado
create or replace function pl_equipo_entregar(p_equipo uuid, p_emp uuid, p_fecha date, p_condicion text,
  p_accesorios text default null, p_nota text default null, p_km numeric default null, p_fotos text[] default '{}')
returns uuid language plpgsql security definer set search_path = public as $$
declare q pl_equipos; e pl_empleados; v_id uuid; v_folio text; v_emp uuid := pl_empresa_actual(); otro text;
begin
  if not pl_es_admin() then raise exception 'Solo administradores de planilla'; end if;
  select * into q from pl_equipos where id = p_equipo and empresa_id = v_emp for update;
  if q.id is null then raise exception 'Equipo no encontrado'; end if;
  if q.estado = 'baja' then raise exception 'Ese equipo está dado de baja'; end if;
  if q.estado = 'reparacion' then raise exception 'Ese equipo está en reparación; márcalo como disponible antes de entregarlo'; end if;
  select e2.nombre into otro from pl_equipo_asignaciones a join pl_empleados e2 on e2.id = a.empleado_id where a.equipo_id = q.id and a.devuelto_en is null;
  if otro is not null then raise exception 'Ese equipo lo tiene %; registra primero la devolución', otro; end if;
  select * into e from pl_empleados where id = p_emp and empresa_id = v_emp;
  if e.id is null then raise exception 'Empleado no encontrado'; end if;
  if not e.activo then raise exception '% no está activo', e.nombre; end if;
  if p_fecha is null then raise exception 'Escribe la fecha de entrega'; end if;
  if p_fecha > pl__hoy() + 1 then raise exception 'La fecha de entrega no puede ser futura'; end if;
  if coalesce(p_condicion, '') not in ('nuevo', 'bueno', 'regular', 'malo') then raise exception 'Elige en qué condición se entrega'; end if;
  if q.tipo not in ('carro', 'moto') then p_km := null; end if;
  perform pg_advisory_xact_lock(hashtext('pl_equipo_folio' || v_emp::text));
  select 'ENT-' || to_char(p_fecha, 'YYYYMM') || '-' || lpad((count(*) + 1)::text, 3, '0') into v_folio
    from pl_equipo_asignaciones where empresa_id = v_emp and folio like 'ENT-' || to_char(p_fecha, 'YYYYMM') || '-%';
  insert into pl_equipo_asignaciones (empresa_id, equipo_id, empleado_id, folio, entregado_en, condicion_entrega, accesorios_entrega, nota_entrega, km_entrega, fotos_entrega)
  values (v_emp, q.id, e.id, v_folio, p_fecha, p_condicion, nullif(trim(coalesce(p_accesorios, q.accesorios)), ''), nullif(trim(p_nota), ''), p_km, coalesce(p_fotos, '{}'))
  returning id into v_id;
  return v_id;
end $$;

-- 5) recibir la devolución; el equipo queda disponible, en reparación o de baja
create or replace function pl_equipo_devolver(p_asig uuid, p_fecha date, p_condicion text, p_nota text default null,
  p_km numeric default null, p_fotos text[] default '{}', p_queda text default 'activo')
returns void language plpgsql security definer set search_path = public as $$
declare a pl_equipo_asignaciones; q pl_equipos;
begin
  if not pl_es_admin() then raise exception 'Solo administradores de planilla'; end if;
  select * into a from pl_equipo_asignaciones where id = p_asig and empresa_id = pl_empresa_actual() for update;
  if a.id is null then raise exception 'Entrega no encontrada'; end if;
  if a.devuelto_en is not null then raise exception 'Ese equipo ya se devolvió el %', to_char(a.devuelto_en, 'DD/MM/YYYY'); end if;
  if p_fecha is null then raise exception 'Escribe la fecha de devolución'; end if;
  if p_fecha < a.entregado_en then raise exception 'La devolución no puede ser antes de la entrega (%)', to_char(a.entregado_en, 'DD/MM/YYYY'); end if;
  if coalesce(p_condicion, '') not in ('bueno', 'regular', 'malo', 'danado', 'perdido') then raise exception 'Elige en qué condición se devuelve'; end if;
  if coalesce(p_queda, '') not in ('activo', 'reparacion', 'baja') then raise exception 'Elige cómo queda el equipo'; end if;
  select * into q from pl_equipos where id = a.equipo_id;
  if q.tipo not in ('carro', 'moto') then p_km := null; end if;
  if p_km is not null and a.km_entrega is not null and p_km < a.km_entrega then
    raise exception 'El kilometraje (%) es menor que el de la entrega (%)', p_km, a.km_entrega;
  end if;
  update pl_equipo_asignaciones set devuelto_en = p_fecha, condicion_devolucion = p_condicion, nota_devolucion = nullif(trim(p_nota), ''),
         km_devolucion = p_km, fotos_devolucion = coalesce(p_fotos, '{}'), recibido_por = auth.uid()
   where id = a.id;
  update pl_equipos set estado = case when p_condicion = 'perdido' then 'baja' else p_queda end,
         baja_en = case when p_condicion = 'perdido' or p_queda = 'baja' then p_fecha else baja_en end,
         baja_motivo = case when p_condicion = 'perdido' then 'Perdido' when p_queda = 'baja' then coalesce(nullif(trim(p_nota), ''), 'Dado de baja al devolverlo') else baja_motivo end
   where id = q.id;
end $$;

-- 6) el empleado confirma en su app que recibió el equipo (con su firma en pantalla)
create or replace function pl_equipo_confirmar(p_asig uuid, p_firma text)
returns timestamptz language plpgsql security definer set search_path = public as $$
declare a pl_equipo_asignaciones; v_ts timestamptz := now();
begin
  select * into a from pl_equipo_asignaciones where id = p_asig for update;
  if a.id is null or a.empleado_id is distinct from pl_mi_empleado() then raise exception 'Entrega no encontrada'; end if;
  if a.devuelto_en is not null then raise exception 'Ese equipo ya se devolvió'; end if;
  if a.confirmado_en is not null then return a.confirmado_en; end if;
  if p_firma is null or p_firma not like 'data:image/png;base64,%' or length(p_firma) < 200 then raise exception 'Firma en el recuadro para confirmar'; end if;
  if length(p_firma) >= 300000 then raise exception 'La firma es muy pesada; bórrala y firma de nuevo'; end if;
  update pl_equipo_asignaciones set confirmado_en = v_ts, firma = p_firma where id = a.id;
  return v_ts;
end $$;

do $$
declare f text;
begin
  foreach f in array array['pl_equipo_entregar(uuid, uuid, date, text, text, text, numeric, text[])',
                           'pl_equipo_devolver(uuid, date, text, text, numeric, text[], text)',
                           'pl_equipo_confirmar(uuid, text)'] loop
    execute format('alter function %s owner to pl_definer', f);
    execute format('revoke execute on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

-- 7) fotos de los equipos: carpeta por empresa y por equipo (empresa/equipo/archivo.jpg)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('pl-equipos', 'pl-equipos', false, 3145728, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

drop policy if exists pl_equipos_foto_ins on storage.objects;
create policy pl_equipos_foto_ins on storage.objects for insert to authenticated with check (
  bucket_id = 'pl-equipos' and (storage.foldername(name))[1] = (select pl_empresa_actual())::text and (select pl_es_admin()));
drop policy if exists pl_equipos_foto_del on storage.objects;
create policy pl_equipos_foto_del on storage.objects for delete to authenticated using (
  bucket_id = 'pl-equipos' and (storage.foldername(name))[1] = (select pl_empresa_actual())::text and (select pl_es_admin()));
drop policy if exists pl_equipos_foto_sel on storage.objects;
create policy pl_equipos_foto_sel on storage.objects for select to authenticated using (
  bucket_id = 'pl-equipos' and (storage.foldername(name))[1] = (select pl_empresa_actual())::text
  and ((select pl_es_admin()) or exists (select 1 from pl_equipo_asignaciones a
        where a.equipo_id::text = (storage.foldername(name))[2] and a.empleado_id = (select pl_mi_empleado()))));
