-- =====================================================================
-- App VIP: registro de compras de la clienta y aviso cuando se envía su caja
-- - vip_compras: cada pedido pagado con sus claves y en qué va (por guardar, en su caja,
--   enviado, entregado en tienda) y cuántas prendas tiene guardadas en espera de envío.
-- - Notificación a la clienta cuando el equipo marca su caja como enviada.
-- Solo lee lo que ya existe (cuentas, apartados, cajas, guías); no cambia cómo trabaja el equipo.
-- =====================================================================
create or replace function public.vip_compras(p_sesion text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_cl uuid := vip_clienta(p_sesion);
begin
  return jsonb_build_object(
    'guardadas', (select count(*) from live_apartados a join live_cuentas c on c.id = a.cuenta_id
                   left join asignaciones s on s.id = c.asignacion_id
                  where c.clienta_id = v_cl and c.estado = 'pagada' and a.estado = 'pagada' and coalesce(s.estado, 'activa') <> 'enviada'),
    'enviadas', (select count(*) from live_apartados a join live_cuentas c on c.id = a.cuenta_id
                   join asignaciones s on s.id = c.asignacion_id
                  where c.clienta_id = v_cl and c.estado = 'pagada' and a.estado = 'pagada' and s.estado = 'enviada'),
    'caja', (select s.caja from asignaciones s where s.clienta_id = v_cl and s.estado in ('activa', 'por_entregar') order by s.asignada_en desc limit 1),
    'pedidos', coalesce((
      select jsonb_agg(x.j order by x.pagada_en desc) from (
        select c.pagada_en, jsonb_build_object(
          'folio', c.folio, 'pagada_en', c.pagada_en,
          'total', (select coalesce(sum(a.precio), 0) from live_apartados a where a.cuenta_id = c.id and a.estado = 'pagada'),
          'claves', (select jsonb_agg(jsonb_build_object('clave', live_num(a.prenda), 'precio', a.precio) order by a.creado_en)
                       from live_apartados a where a.cuenta_id = c.id and a.estado = 'pagada'),
          'estado', case when s.id is null then 'por_guardar'
                         when s.estado = 'enviada' and s.entrega = 'sucursal' then 'entregada'
                         when s.estado = 'enviada' then 'enviada'
                         else 'en_caja' end,
          'caja', s.caja, 'en_caja_en', c.en_caja_en,
          'enviada_en', case when s.estado = 'enviada' then coalesce(s.enviada_en, s.recogida_en) end,
          'paqueteria', case when s.estado = 'enviada' then s.paqueteria end,
          'guia', case when s.estado = 'enviada' then s.guia end,
          'rastreo', case when s.estado = 'enviada' then
             (select e.rastreo_url from envios_skydrop e where e.asignacion_id = s.id and e.estado = 'comprada' and e.rastreo_url ~ '^https://' order by e.comprada_en desc limit 1) end) j
          from live_cuentas c left join asignaciones s on s.id = c.asignacion_id
         where c.clienta_id = v_cl and c.estado = 'pagada' and c.pagada_en > now() - interval '18 months'
           and exists (select 1 from live_apartados a where a.cuenta_id = c.id and a.estado = 'pagada')
         order by c.pagada_en desc limit 80) x), '[]'::jsonb));
end $$;
revoke all on function public.vip_compras(text) from public;
grant execute on function public.vip_compras(text) to anon, authenticated;

-- Aviso a la clienta cuando su caja sale (por paquetería). Nunca detiene el trabajo del equipo.
create or replace function public.vip_aviso_caja_enviada() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    if new.estado = 'enviada' and old.estado is distinct from 'enviada' and new.entrega is distinct from 'sucursal' then
      perform vip_avisar(new.clienta_id, 'envio:' || new.id, '📦 ¡Tu caja ya va en camino!',
        case when nullif(trim(new.guia), '') is not null
             then format('%s · guía %s. Toca para ver tus compras.', coalesce(nullif(trim(new.paqueteria), ''), 'Paquetería'), trim(new.guia))
             else 'Ya salió tu pedido. Toca para ver tus compras.' end);
      update vip_avisos set url = 'vip.html#compras' where clave = 'envio:' || new.id and enviado_en is null;
    end if;
  exception when others then null;
  end;
  return null;
end $$;
drop trigger if exists vip_aviso_caja_enviada on public.asignaciones;
create trigger vip_aviso_caja_enviada after update of estado on public.asignaciones
  for each row execute function public.vip_aviso_caja_enviada();
revoke all on function public.vip_aviso_caja_enviada() from public, anon, authenticated;
