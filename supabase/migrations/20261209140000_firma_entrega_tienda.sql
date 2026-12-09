-- Entrega en tienda con firma: la clienta firma con el dedo al recoger su pedido.
-- También puede entregar Operación live (antes solo Dueña y Operación).
create table if not exists public.entregas_firmas (
  asignacion_id uuid primary key references public.asignaciones(id) on delete cascade,
  firma text not null,
  firmada_en timestamptz not null default now(),
  entrego text
);
alter table public.entregas_firmas enable row level security;
drop policy if exists entregas_firmas_ver on public.entregas_firmas;
create policy entregas_firmas_ver on public.entregas_firmas for select to authenticated using ((select puede_ver()));

drop function if exists public.caja_entregada_en_tienda(uuid, text);
create or replace function public.caja_entregada_en_tienda(p_asignacion uuid, p_usuario text default null, p_firma text default null)
returns asignaciones
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  a asignaciones;
  v_por text := coalesce(nullif(trim(p_usuario), ''), (select email from equipo where usuario_id = auth.uid()));
begin
  if not exists (select 1 from equipo where usuario_id = auth.uid() and rol in ('duena', 'operacion', 'live')) then
    raise exception 'Solo una Dueña, Operación u Operación live pueden marcar el pedido como entregado.';
  end if;
  if p_firma is null or p_firma !~ '^data:image/png;base64,[A-Za-z0-9+/=]+$' or length(p_firma) not between 1500 and 600000 then
    raise exception 'FALTA_FIRMA: falta la firma de la clienta.';
  end if;
  select * into a from asignaciones where id = p_asignacion for update;
  if not found then raise exception 'Esa caja ya se entregó o cambió. Revisa de nuevo.'; end if;
  if a.lista_para is distinct from 'tienda' then raise exception 'Este pedido no está marcado para recoger en tienda.'; end if;
  if a.recogida_en is not null then raise exception 'Ese pedido ya se había entregado a la clienta.'; end if;
  update asignaciones
     set estado = 'enviada', enviada_en = now(), enviada_por = v_por, paqueteria = 'Recoge en tienda',
         recogida_en = now(), recogida_por = v_por, notas_envio = coalesce(notas_envio, 'Entregada a la clienta en tienda (firmó de recibido)')
   where id = a.id returning * into a;
  insert into entregas_firmas (asignacion_id, firma, entrego) values (a.id, p_firma, v_por)
    on conflict (asignacion_id) do update set firma = excluded.firma, firmada_en = now(), entrego = excluded.entrego;
  return a;
end $function$;
revoke all on function public.caja_entregada_en_tienda(uuid, text, text) from public, anon;
grant execute on function public.caja_entregada_en_tienda(uuid, text, text) to authenticated;
