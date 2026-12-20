-- Aplicada el 20 dic 2026 (pl_marcajes_supervisor_no_propios).
-- Solo administración edita marcajes directamente; supervisión usa las funciones (que no dejan tocar los propios)
alter policy pl_marcajes_upd on public.pl_marcajes using (pl_es_admin()) with check (pl_es_admin());

-- Anular: la supervisión no puede anular sus propios marcajes
CREATE OR REPLACE FUNCTION public.pl_anular_marcaje(p_id uuid, p_motivo text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_emp uuid;
begin
  if not pl_es_supervisor() then raise exception 'Solo administración o supervisión de asistencia'; end if;
  if coalesce(trim(p_motivo),'') = '' then raise exception 'Escribe el motivo'; end if;
  select empleado_id into v_emp from pl_marcajes where id = p_id and not anulado;
  if v_emp is null then raise exception 'Marcaje no encontrado'; end if;
  perform pl__no_propia(v_emp);
  update pl_marcajes set anulado = true, anulado_por = auth.uid(), motivo_anulacion = p_motivo where id = p_id and not anulado;
  if not found then raise exception 'Marcaje no encontrado'; end if;
end $function$;
