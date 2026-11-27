-- Un pedido pagado siempre recibe caja de resguardo de inmediato. Si al pagarse no había ninguna
-- libre, se le adjudica sola en cuanto se libera una caja (lista para guía, recoge en tienda,
-- se vacía o se borra) o en cuanto se crean cajas nuevas. Primero el pedido que lleva más tiempo
-- esperando. Ya no hace falta tocar "Reintentar caja".

create or replace function public.live_cajas_pendientes()
returns integer
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  r record;
  v_caja text;
  v_n integer := 0;
begin
  for r in select id from live_cuentas
            where estado = 'pagada' and pedido_id is null
            order by pagada_en nulls last, folio
  loop
    v_caja := live_pasar_a_caja(r.id);
    exit when v_caja is null;   -- ya no quedan cajas libres
    v_n := v_n + 1;
  end loop;
  return v_n;
end $$;

revoke all on function public.live_cajas_pendientes() from public, anon;
grant execute on function public.live_cajas_pendientes() to authenticated, service_role;

-- Nunca debe estorbar a la acción que liberó la caja: si algo falla aquí, se ignora
-- y el pedido se queda con su botón "Reintentar caja" como antes.
create or replace function public.tg_cajas_pendientes()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if pg_trigger_depth() > 3 then return null; end if;
  if not exists (select 1 from live_cuentas where estado = 'pagada' and pedido_id is null) then return null; end if;
  begin
    perform live_cajas_pendientes();
  exception when others then
    null;
  end;
  return null;
end $$;

drop trigger if exists cajas_pendientes_al_liberar on public.asignaciones;
create trigger cajas_pendientes_al_liberar
  after update of estado or delete on public.asignaciones
  for each statement execute function public.tg_cajas_pendientes();

drop trigger if exists cajas_pendientes_al_crear on public.cajas;
create trigger cajas_pendientes_al_crear
  after insert on public.cajas
  for each statement execute function public.tg_cajas_pendientes();

-- Los pedidos que ya estaban esperando caja
select public.live_cajas_pendientes();
