-- v91 (1-ene-2027). Supervisión puede VER el módulo de Combustible (solo lectura).
-- Ve las lecturas del odómetro, los cambios de odómetro y la lista de comprobantes de combustible
-- de su empresa. No puede corregir, agregar ni borrar lecturas, ni generar o anular comprobantes:
-- INSERT, UPDATE y DELETE siguen solo para administración.

-- Lecturas del odómetro
drop policy if exists pl_odo_sel on public.pl_odometro;
create policy pl_odo_sel on public.pl_odometro for select to authenticated using (
  (select pl_es_supervisor()) or empleado_id = (select pl_mi_empleado())
);

-- Cambios de odómetro
drop policy if exists pl_odoc_sel on public.pl_odometro_cambios;
create policy pl_odoc_sel on public.pl_odometro_cambios for select to authenticated using (
  (select pl_es_supervisor()) or empleado_id = (select pl_mi_empleado())
);

-- Pagos aparte: supervisión solo ve los de combustible (no depreciación ni otros pagos aparte)
drop policy if exists pl_pagos_extra_sel on public.pl_pagos_extra;
create policy pl_pagos_extra_sel on public.pl_pagos_extra for select to authenticated using (
  pl_es_admin() or empleado_id = pl_mi_empleado() or (tipo = 'combustible' and pl_es_supervisor())
);

-- Nombres de los empleados para la pantalla de Combustible (supervisión no lee pl_empleados completo:
-- ahí están salarios y datos bancarios). Solo id, nombre y si recibe combustible, de su empresa.
create or replace function public.pl_combustible_empleados()
 returns table(id uuid, nombre text, recibe_combustible boolean)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select e.id, e.nombre, e.recibe_combustible
    from pl_empleados e
   where pl_es_supervisor() and e.empresa_id = pl_empresa_actual()
   order by e.nombre
$function$;

grant create on schema public to pl_definer;  -- requisito para cambiar el dueño; se quita abajo
alter function public.pl_combustible_empleados() owner to pl_definer;
revoke create on schema public from pl_definer;
revoke all on function public.pl_combustible_empleados() from public, anon;
grant execute on function public.pl_combustible_empleados() to authenticated, service_role, pl_definer;
