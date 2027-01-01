-- v90 (1-ene-2027). La foto que se toma al girar la cabeza en el marcaje (prueba de vida, archivo *-giro.jpg
-- en el bucket pl-marcajes) solo la ve el administrador principal. Supervisión y el propio empleado ya no la ven.
-- El empleado la sigue subiendo igual: subir un archivo nuevo solo pide permiso de INSERT, que no cambia.
-- La selfie normal sigue como antes (el empleado ve la suya; administración y supervisión ven las de su empresa).

-- Quién puede ver la foto al girar la cabeza:
--  * en la empresa principal: solo el administrador de la cuenta principal (perfiles.rol = 'admin').
--    Quien es administrador solo de Mi Planilla (pl_admins) y supervisión no la ven.
--  * en otras empresas (clientes de la plataforma): su administración.
create or replace function public.pl_ve_foto_giro()
 returns boolean
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select case
    when pl_empresa_actual() is not distinct from pl_empresa_principal()
      then exists (select 1 from perfiles where id = auth.uid() and rol = 'admin' and activo)
    else pl_es_admin()
  end
$function$;

grant create on schema public to pl_definer;  -- requisito para cambiar el dueño; se quita abajo
alter function public.pl_ve_foto_giro() owner to pl_definer;
revoke create on schema public from pl_definer;
revoke all on function public.pl_ve_foto_giro() from public, anon;
grant execute on function public.pl_ve_foto_giro() to authenticated, service_role, pl_definer;

-- Ver (y firmar enlaces de) fotos del bucket pl-marcajes
drop policy if exists pl_marcajes_foto_sel on storage.objects;
create policy pl_marcajes_foto_sel on storage.objects for select to authenticated using (
  bucket_id = 'pl-marcajes' and (
    case when name like '%-giro.jpg'
      -- foto al girar la cabeza: solo quien indica pl_ve_foto_giro, y solo empleados de su empresa
      then pl_ve_foto_giro() and pl_empleado_mio((storage.foldername(name))[1])
      -- selfie normal: igual que antes
      else (storage.foldername(name))[1] = (pl_mi_empleado())::text
        or (pl_es_supervisor() and pl_empleado_mio((storage.foldername(name))[1]))
    end
  )
);
