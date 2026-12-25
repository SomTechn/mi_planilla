-- v86 (25-dic-2026). Prueba de vida al marcar: la app pide girar la cabeza a un lado elegido al azar
-- (una foto mostrada en otra pantalla no puede girar) y guarda la foto tomada al girar.
-- 1) pl_marcajes.foto_giro_path: foto tomada cuando la persona giró la cabeza (mismo bucket pl-marcajes, carpeta del empleado).
-- 2) pl_marcar recibe p_vida (true = giró la cabeza, false = el teléfono no pudo hacer la prueba -> alerta 'sin_vida',
--    null = versión anterior de la app, sin alerta) y p_foto_giro. Se reemplaza la función (se borra la firma anterior).
alter table public.pl_marcajes add column if not exists foto_giro_path text;

drop function if exists public.pl_marcar(text, double precision, double precision, double precision, text, text, text, text, boolean, boolean);

create or replace function public.pl_marcar(p_tipo text, p_lat double precision, p_lng double precision, p_precision double precision, p_foto text,
  p_nota text default null, p_dispositivo text default null, p_disp_id text default null, p_foto_vivo boolean default true, p_rostro boolean default null,
  p_vida boolean default null, p_foto_giro text default null)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare emp uuid := pl_mi_empleado(); e pl_empleados; ahora timestamptz := now(); hoy date := (now() at time zone 'America/Tegucigalpa')::date;
  r pl_marcajes; al text[] := '{}'; v_prec numeric := coalesce(pl_par('marcaje_precision_max')::numeric, 150);
  v_antes int := coalesce(pl_par('marcaje_antes_min')::int, 120); v_int int := coalesce(pl_par('marcaje_intervalo_min')::int, 5);
  z record; v_dist double precision; v_zona uuid; hz pl_horarios; prev pl_marcajes; v_vel double precision; hay_zonas boolean; v_hora timestamptz; v_ini timestamptz; v_max int := coalesce(pl_par('marcaje_retraso_max_min')::int, 30);
  v_giro text := nullif(trim(coalesce(p_foto_giro, '')), '');
begin
  if not pl_par_si('marcaje_habilitado') then raise exception 'El marcaje no está activado'; end if;
  if emp is null then raise exception 'Tu usuario no está vinculado a un empleado'; end if;
  select * into e from pl_empleados where id = emp;
  if p_tipo not in ('entrada','almuerzo_inicio','almuerzo_fin','salida') then raise exception 'Tipo de marcaje no válido'; end if;
  if p_lat is null or p_lng is null then raise exception 'Falta la ubicación (GPS)'; end if;
  if coalesce(p_foto,'') = '' or p_foto not like emp::text || '/%' then raise exception 'Falta la selfie'; end if;
  if v_giro is not null and v_giro not like emp::text || '/%' then v_giro := null; end if;
  if exists (select 1 from pl_marcajes where empleado_id = emp and fecha = hoy and tipo = p_tipo and not anulado) then
    raise exception 'Ya marcaste % hoy', replace(replace(replace(replace(p_tipo,'almuerzo_inicio','la salida a almuerzo'),'almuerzo_fin','el regreso de almuerzo'),'entrada','la entrada'),'salida','la salida');
  end if;
  if p_tipo <> 'entrada' and not exists (select 1 from pl_marcajes where empleado_id = emp and fecha = hoy and tipo = 'entrada' and not anulado) then
    raise exception 'Primero marca tu entrada';
  end if;
  select * into prev from pl_marcajes where empleado_id = emp and not anulado and marcado_en > ahora - interval '24 hours' order by marcado_en desc limit 1;
  if prev.id is not null and ahora - prev.marcado_en < make_interval(mins => v_int) then
    raise exception 'Espera al menos % minutos entre un marcaje y otro', v_int;
  end if;
  select * into hz from pl_horarios where empleado_id = emp and fecha = hoy;
  if p_tipo = 'entrada' and hz.id is not null and not coalesce(hz.libre, false) and hz.entrada is not null
     and (ahora at time zone 'America/Tegucigalpa')::time < hz.entrada - make_interval(mins => v_antes) then
    raise exception 'Todavía es muy temprano: tu entrada es a las %. Puedes marcar desde % minutos antes', to_char(hz.entrada, 'HH12:MI AM'), v_antes;
  end if;

  -- ubicación poco precisa: no bloquea, queda por revisar
  if p_precision is not null and p_precision > v_prec then al := array_append(al, 'ubicacion_aprox'); end if;
  -- zona de trabajo
  select exists (select 1 from pl_zonas where activo) into hay_zonas;
  if hay_zonas then
    select zz.id, pl__dist_m(p_lat, p_lng, zz.lat, zz.lng) d, zz.radio_m into z from pl_zonas zz where zz.activo order by 2 limit 1;
    v_dist := z.d;
    if z.d <= z.radio_m + least(coalesce(p_precision, 0), 50) then v_zona := z.id;
    elsif not e.marca_libre then al := array_append(al, 'fuera_zona'); end if;
  end if;
  -- teléfono registrado
  if p_disp_id is not null then
    if e.dispositivo_id is null then update pl_empleados set dispositivo_id = p_disp_id where id = emp;
    elsif e.dispositivo_id <> p_disp_id then al := array_append(al, 'otro_telefono'); end if;
  else al := array_append(al, 'otro_telefono'); end if;
  -- señales de GPS falso
  if exists (select 1 from pl_marcajes where empleado_id = emp and not anulado and fecha < hoy and lat = p_lat and lng = p_lng) then al := array_append(al, 'gps_repetido'); end if;
  if prev.id is not null and prev.lat is not null then
    v_vel := pl__dist_m(prev.lat, prev.lng, p_lat, p_lng) / greatest(extract(epoch from (ahora - prev.marcado_en)), 60) * 3.6;
    if v_vel > 120 and pl__dist_m(prev.lat, prev.lng, p_lat, p_lng) > 2000 then al := array_append(al, 'salto_imposible'); end if;
  end if;
  if not coalesce(p_foto_vivo, true) then al := array_append(al, 'foto_respaldo'); end if;
  -- la app no pudo comprobar que hubiera una cara en la selfie
  if p_rostro is false then al := array_append(al, 'sin_rostro'); end if;
  -- la app no pudo hacer la prueba de girar la cabeza (prueba de vida)
  if p_vida is false and p_rostro is not false then al := array_append(al, 'sin_vida'); end if;

  -- hora oficial: la del primer intento de hoy para esta marca (la pone el servidor al tocar "Marcar"),
  -- si fue en los últimos v_max minutos, no fue cancelado y es posterior al marcaje anterior
  v_hora := ahora;
  select min(i.iniciado_en) into v_ini from pl_marcaje_intentos i
   where i.empleado_id = emp and i.fecha = hoy and i.tipo = p_tipo and i.estado <> 'cancelado'
     and i.iniciado_en >= ahora - make_interval(mins => v_max) and i.iniciado_en <= ahora
     and (prev.id is null or i.iniciado_en > prev.marcado_en);
  if v_ini is not null then v_hora := v_ini; end if;
  if ahora - v_hora >= interval '2 minutes' then al := array_append(al, 'retraso'); end if;

  insert into pl_marcajes(empleado_id, fecha, tipo, marcado_en, guardado_en, lat, lng, precision_m, foto_path, foto_giro_path, nota, dispositivo, dispositivo_id, alertas, distancia_m, zona_id,
                          estado, auto_aprobado, revisado_en)
  values (emp, hoy, p_tipo, v_hora, ahora, p_lat, p_lng, p_precision, p_foto, v_giro, nullif(trim(p_nota),''), left(p_dispositivo, 200), p_disp_id, al,
          case when v_dist is not null then round(v_dist)::int end, v_zona,
          case when cardinality(al) = 0 then 'aprobado' else 'pendiente' end, cardinality(al) = 0, case when cardinality(al) = 0 then now() end)
  returning * into r;
  return to_jsonb(r);
end $function$;

grant create on schema public to pl_definer;  -- requisito para cambiar el dueño; se quita abajo
alter function public.pl_marcar(text, double precision, double precision, double precision, text, text, text, text, boolean, boolean, boolean, text) owner to pl_definer;
revoke create on schema public from pl_definer;
revoke all on function public.pl_marcar(text, double precision, double precision, double precision, text, text, text, text, boolean, boolean, boolean, text) from public, anon;
grant execute on function public.pl_marcar(text, double precision, double precision, double precision, text, text, text, text, boolean, boolean, boolean, text) to authenticated, service_role;
