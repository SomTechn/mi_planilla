-- v87 (25-dic-2026). Forma de pago por área en Mi Planilla.
-- 1) Cada cálculo (pl_plantillas) puede decir de dónde sale el dato: lo escribe el administrador (fuente null)
--    o se trae de VerifyCredit (cobro y crédito). El monto siempre se puede editar a mano al capturar.
-- 2) Nuevo cálculo "meta": paga un monto fijo si el dato (por ejemplo el logro %) llega a un mínimo (umbral).
-- 3) Personalizar por empleado: un cálculo propio del empleado con excluye = true quita ese concepto del área
--    solo a él ("No aplica"). Los cálculos fijos usan valor como monto sugerido.
-- 4) Cada empleado puede enlazarse a su usuario de VerifyCredit (pl_empleados.vc_perfil_id).
-- 5) pl_vc_perfiles() lista los usuarios de VerifyCredit; pl_vc_datos(periodo) trae los datos del mes.
--    Solo administradores de planilla de la empresa principal (VerifyCredit es de esa empresa).

-- 1-3) columnas nuevas de los cálculos
alter table public.pl_plantillas add column if not exists fuente text;
alter table public.pl_plantillas add column if not exists umbral numeric;
alter table public.pl_plantillas add column if not exists excluye boolean not null default false;

alter table public.pl_plantillas drop constraint if exists pl_plantillas_calculo_check;
alter table public.pl_plantillas add constraint pl_plantillas_calculo_check
  check (calculo = any (array['fijo'::text, 'porcentaje'::text, 'unitario'::text, 'meta'::text]));

alter table public.pl_plantillas drop constraint if exists pl_plantillas_fuente_check;
alter table public.pl_plantillas add constraint pl_plantillas_fuente_check
  check (fuente is null or fuente = any (array[
    'vc_cobro_intereses', 'vc_cobro_mora', 'vc_cobro_capital', 'vc_cobro_logro',
    'vc_credito_colocado', 'vc_credito_colocado_total', 'vc_credito_desembolsos', 'vc_credito_verificaciones']));

-- "No aplica" solo existe para un empleado
alter table public.pl_plantillas drop constraint if exists pl_plantillas_excluye_check;
alter table public.pl_plantillas add constraint pl_plantillas_excluye_check check (not excluye or empleado_id is not null);

-- Los fijos que guardaron el monto en el texto ("Monto (L)5000", "3000") pasan ese número a valor.
update public.pl_plantillas
   set valor = substring(etiqueta from '([0-9]+(\.[0-9]+)?)\s*$')::numeric,
       etiqueta = nullif(trim(regexp_replace(etiqueta, '[0-9]+(\.[0-9]+)?\s*$', '')), '')
 where calculo = 'fijo' and coalesce(valor, 0) = 0 and etiqueta ~ '[0-9]+(\.[0-9]+)?\s*$';

-- 4) enlace con el usuario de VerifyCredit
alter table public.pl_empleados add column if not exists vc_perfil_id uuid references public.perfiles(id) on delete set null;

-- Enlace inicial: mismo usuario en las dos apps, o todas las palabras del nombre de VerifyCredit están en el nombre del empleado
-- (solo si hay una sola coincidencia de cada lado). Se puede cambiar después en la ficha del empleado.
update public.pl_empleados e set vc_perfil_id = p.id
  from public.perfiles p
 where e.vc_perfil_id is null and e.empresa_id = public.pl_empresa_principal() and p.activo and p.id = e.user_id;

with cand as (
  select e.id emp, p.id per, count(*) over (partition by e.id) n_e, count(*) over (partition by p.id) n_p
    from public.pl_empleados e
    join public.perfiles p on p.activo and split_part(trim(p.nombre), ' ', 2) <> ''
     and not exists (select 1 from regexp_split_to_table(translate(lower(trim(p.nombre)), 'áéíóúñü', 'aeiounu'), '\s+') w
                      where (' ' || translate(lower(e.nombre), 'áéíóúñü', 'aeiounu') || ' ') not like ('% ' || w || ' %'))
   where e.vc_perfil_id is null and e.activo and e.empresa_id = public.pl_empresa_principal()
     and not exists (select 1 from public.pl_empleados x where x.vc_perfil_id = p.id)
)
update public.pl_empleados e set vc_perfil_id = c.per from cand c where c.emp = e.id and c.n_e = 1 and c.n_p = 1;

-- 5a) usuarios de VerifyCredit para enlazar
create or replace function public.pl_vc_perfiles()
 returns jsonb
 language plpgsql
 stable
 security definer
 set search_path to 'public'
as $function$
begin
  if not pl_es_admin() then raise exception 'Solo administradores de planilla'; end if;
  if pl_empresa_actual() is distinct from pl_empresa_principal() then return '[]'::jsonb; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre, 'rol', rol, 'activo', activo) order by activo desc, nombre), '[]'::jsonb)
            from perfiles where rol <> 'cajero');
end
$function$;

-- 5b) datos de VerifyCredit del mes de la planilla, por empleado enlazado
-- Cobro: lo mismo que el Panel de gestión (intereses, mora y capital cobrados del ciclo 9 al 8, meta de cierre y logro).
--   Si la planilla ya terminó se usa el cierre guardado de ese día (panel_historial); si no, el dato de hoy.
-- Crédito: capital nuevo colocado (capital_colocado), desembolsos y verificaciones dentro de las fechas de la planilla.
create or replace function public.pl_vc_datos(p_periodo uuid)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare per pl_periodos; hoy date := (now() at time zone 'America/Tegucigalpa')::date; corte date; cob jsonb; origen text;
  emps jsonb; tot_col numeric;
begin
  if not pl_es_admin() then raise exception 'Solo administradores de planilla'; end if;
  select * into per from pl_periodos where id = p_periodo and empresa_id = pl_empresa_actual();
  if per.id is null then raise exception 'Planilla no encontrada'; end if;
  if pl_empresa_actual() is distinct from pl_empresa_principal() then
    return jsonb_build_object('disponible', false, 'motivo', 'VerifyCredit solo está enlazado con la empresa principal');
  end if;
  corte := least(per.fecha_fin, hoy);

  if corte < hoy then
    select cobros, 'cierre' into cob, origen from panel_historial where fecha = corte;
  end if;
  if cob is null then
    cob := private.ph_cobros(corte, false); origen := 'en_vivo';
  end if;

  select coalesce(sum(capital_colocado(s)), 0) into tot_col
    from solicitudes s where s.estado = 'desembolsada' and s.tipo not in ('cambio_modalidad', 'reestructuracion')
     and dia_colocacion(s) between per.fecha_inicio and corte;

  select coalesce(jsonb_object_agg(e.id, jsonb_strip_nulls(jsonb_build_object(
      'perfil', p.nombre,
      'vc_cobro_intereses', (g->>'intereses')::numeric,
      'vc_cobro_mora', (g->>'mora')::numeric,
      'vc_cobro_capital', (g->>'capital')::numeric,
      'vc_cobro_logro', case when (g->>'meta_cierre')::numeric > 0 and g->>'intereses' is not null
                         then round((g->>'intereses')::numeric / (g->>'meta_cierre')::numeric * 100, 2) end,
      'meta_cierre', (g->>'meta_cierre')::numeric,
      'vc_credito_colocado', cr.colocado,
      'vc_credito_colocado_total', tot_col,
      'vc_credito_desembolsos', cr.desembolsos,
      'vc_credito_verificaciones', vf.n))), '{}'::jsonb)
    into emps
    from pl_empleados e
    join perfiles p on p.id = e.vc_perfil_id
    left join lateral (select x from jsonb_array_elements(coalesce(cob->'gestores', '[]'::jsonb)) x where x->>'id' = p.id::text limit 1) gg(g) on true
    left join lateral (
      select coalesce(sum(capital_colocado(s)), 0) colocado, count(*) desembolsos
        from solicitudes s where s.asesor_id = p.id and s.estado = 'desembolsada' and s.tipo not in ('cambio_modalidad', 'reestructuracion')
         and dia_colocacion(s) between per.fecha_inicio and corte) cr on true
    left join lateral (
      select count(*) n from solicitudes s where s.verificador_id = p.id
         and (s.verificado_en at time zone 'America/Tegucigalpa')::date between per.fecha_inicio and corte) vf on true
   where e.empresa_id = pl_empresa_actual();

  return jsonb_build_object('disponible', true, 'corte', corte, 'origen', origen,
    'ciclo', cob->>'ciclo', 'ciclo_coincide', (cob->>'ciclo')::date = per.fecha_inicio,
    'colocado_total', tot_col, 'empleados', emps);
end
$function$;

revoke all on function public.pl_vc_perfiles() from public, anon;
revoke all on function public.pl_vc_datos(uuid) from public, anon;
grant execute on function public.pl_vc_perfiles() to authenticated;
grant execute on function public.pl_vc_datos(uuid) to authenticated;
