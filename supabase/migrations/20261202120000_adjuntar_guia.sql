-- El Supervisor (o una Dueña) adjunta el archivo de la guía (imagen o PDF) antes del envío.
-- Operación ya no necesita tomarle foto al marcar como enviado. El Supervisor sigue sin poder marcar envíos.

create or replace function public.caja_guia_adjuntar(p_asignacion uuid, p_ruta text)
returns asignaciones
language plpgsql security definer set search_path to 'public'
as $$
declare
  a asignaciones;
begin
  if not exists (select 1 from equipo where usuario_id = auth.uid() and rol in ('duena', 'supervisor')) then
    raise exception 'Solo el Supervisor o una Dueña pueden adjuntar la guía.';
  end if;
  if p_ruta is null or p_ruta not in ('guias/' || p_asignacion || '.jpg', 'guias/' || p_asignacion || '.pdf') then
    raise exception 'El archivo de la guía no es válido.';
  end if;
  select * into a from asignaciones where id = p_asignacion for update;
  if not found or a.estado = 'enviada' then raise exception 'Ese pedido ya se envió o cambió. Revisa de nuevo.'; end if;
  update asignaciones set foto_guia = p_ruta where id = a.id returning * into a;
  return a;
end $$;

revoke all on function public.caja_guia_adjuntar(uuid, text) from public, anon;
grant execute on function public.caja_guia_adjuntar(uuid, text) to authenticated;

-- El Supervisor solo puede subir a la carpeta de guías, y nunca encima de la guía de un envío ya cerrado
create policy "supervisor sube guia" on storage.objects for insert to authenticated
  with check (bucket_id = 'archivos' and name like 'guias/%' and (select mi_rol()) = 'supervisor'
    and not exists (select 1 from asignaciones x where x.foto_guia = objects.name and x.estado = 'enviada'));
create policy "supervisor cambia guia" on storage.objects for update to authenticated
  using (bucket_id = 'archivos' and name like 'guias/%' and (select mi_rol()) = 'supervisor'
    and not exists (select 1 from asignaciones x where x.foto_guia = objects.name and x.estado = 'enviada'))
  with check (bucket_id = 'archivos' and name like 'guias/%' and (select mi_rol()) = 'supervisor');
