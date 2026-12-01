-- Precio por volumen en el live elegido.
-- La host lo pide para el live en curso y una Dueña lo autoriza. Solo en ese live, cada clienta
-- que junte 20 prendas o más las paga todas a $79, y con 30 o más todas a $69. Con menos de 20
-- paga el precio normal del live. Se ajusta solo mientras aparta o suelta prendas y queda fijo
-- cuando se le manda su nota de cobro. Las prendas con precio especial conservan el suyo, pero
-- sí cuentan para llegar a 20 o 30. Los demás lives no cambian.

alter table public.lives add column if not exists volumen_pedido_en timestamptz;
alter table public.lives add column if not exists volumen_pedido_por text;
alter table public.lives add column if not exists volumen_autorizado_en timestamptz;
alter table public.lives add column if not exists volumen_autorizado_por text;

-- Precio que le toca a una clienta según cuántas prendas lleva
create or replace function public.live_volumen_precio(p_prendas integer, p_precio_live numeric)
returns numeric
language sql
immutable
as $$
  select least(p_precio_live, case when p_prendas >= 30 then 69 when p_prendas >= 20 then 79 else p_precio_live end)
$$;

-- Ajusta los precios de una cuenta. No hace nada si el live no tiene autorizado el precio por
-- volumen o si a la clienta ya se le mandó su nota de cobro.
create or replace function public.live_volumen_aplicar(p_cuenta uuid)
returns void
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  c live_cuentas;
  l lives;
  v_normal numeric;
  v_n integer;
  v_precio numeric;
  v_cambios integer;
begin
  if p_cuenta is null then return; end if;
  select * into c from live_cuentas where id = p_cuenta;
  if not found or c.cobro_enviado_en is not null or coalesce(c.monto_pagado, 0) > 0
     or c.estado not in ('abierta', 'por_pagar') then return; end if;
  select * into l from lives where id = c.live_id;
  if not found or l.tipo is distinct from 'redes' or l.volumen_autorizado_en is null then return; end if;

  select coalesce(precio, 89) into v_normal from live_config limit 1;
  select count(*) into v_n from live_apartados where cuenta_id = c.id and estado = 'apartada';
  v_precio := live_volumen_precio(v_n, coalesce(l.precio, v_normal, 89));

  update live_apartados a set precio = v_precio, actualizado_en = now()
   where a.cuenta_id = c.id and a.estado = 'apartada' and a.precio is distinct from v_precio
     and exists (select 1 from prendas p where p.numero = a.prenda and p.precio is not distinct from v_normal);
  get diagnostics v_cambios = row_count;
  if v_cambios > 0 then perform live_recalcular(c.id); end if;
end $$;

revoke all on function public.live_volumen_aplicar(uuid) from public, anon;
grant execute on function public.live_volumen_aplicar(uuid) to authenticated, service_role;

-- Cada vez que una prenda entra o sale de una cuenta se revisa su precio. Nunca debe estorbar
-- al apartado: si algo falla aquí se ignora y la prenda queda al precio normal.
create or replace function public.tg_live_volumen()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  begin
    if tg_op in ('UPDATE', 'DELETE') and old.cuenta_id is not null then
      perform live_volumen_aplicar(old.cuenta_id);
    end if;
    if tg_op in ('INSERT', 'UPDATE') and new.cuenta_id is not null
       and (tg_op = 'INSERT' or new.cuenta_id is distinct from old.cuenta_id) then
      perform live_volumen_aplicar(new.cuenta_id);
    end if;
  exception when others then
    null;
  end;
  return null;
end $$;

drop trigger if exists live_volumen_ins on public.live_apartados;
create trigger live_volumen_ins
  after insert or delete on public.live_apartados
  for each row execute function public.tg_live_volumen();

drop trigger if exists live_volumen_upd on public.live_apartados;
create trigger live_volumen_upd
  after update of estado, cuenta_id on public.live_apartados
  for each row execute function public.tg_live_volumen();

-- La host (o quien opera el live) lo pide para el live en curso
create or replace function public.live_volumen_pedir(p_live uuid, p_usuario text default null)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  l lives;
  v_por text := coalesce(nullif(trim(p_usuario), ''), (select email from equipo where usuario_id = auth.uid()));
begin
  if not puede_operar() then raise exception 'Tu nivel de acceso no permite pedir el precio por volumen.'; end if;
  select * into l from lives where id = p_live for update;
  if not found or l.tipo is distinct from 'redes' or l.estado <> 'activo' then
    raise exception 'Solo se puede pedir para el live que está en curso.';
  end if;
  if l.volumen_autorizado_en is not null then raise exception 'Este live ya tiene autorizado el precio por volumen.'; end if;
  update lives set volumen_pedido_en = now(), volumen_pedido_por = v_por where id = p_live;
  perform bitacora_anotar('precio por volumen pedido', jsonb_build_object('live', p_live, 'por', v_por));
  return jsonb_build_object('pedido', true);
end $$;

-- Una Dueña lo autoriza, lo rechaza o lo quita. Al autorizar o quitar se ajustan las cuentas
-- del live a las que todavía no se les manda su nota de cobro.
create or replace function public.live_volumen_autorizar(p_live uuid, p_autorizar boolean, p_usuario text default null)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  l lives;
  v_por text := coalesce(nullif(trim(p_usuario), ''), (select email from equipo where usuario_id = auth.uid()));
  v_normal numeric;
  v_cuenta uuid;
  v_n integer := 0;
begin
  if not es_duena() then raise exception 'Solo una Dueña puede autorizar el precio por volumen.'; end if;
  select * into l from lives where id = p_live for update;
  if not found or l.tipo is distinct from 'redes' then raise exception 'No existe ese live.'; end if;
  select coalesce(precio, 89) into v_normal from live_config limit 1;

  if p_autorizar then
    if l.estado <> 'activo' then raise exception 'Solo se puede autorizar para el live que está en curso.'; end if;
    update lives set volumen_autorizado_en = now(), volumen_autorizado_por = v_por,
                     volumen_pedido_en = coalesce(volumen_pedido_en, now()),
                     volumen_pedido_por = coalesce(volumen_pedido_por, v_por)
     where id = p_live;
    for v_cuenta in select id from live_cuentas where live_id = p_live and estado in ('abierta', 'por_pagar') loop
      perform live_volumen_aplicar(v_cuenta);
      v_n := v_n + 1;
    end loop;
    perform bitacora_anotar('precio por volumen autorizado', jsonb_build_object('live', p_live, 'por', v_por, 'pidio', l.volumen_pedido_por));
  else
    update lives set volumen_autorizado_en = null, volumen_autorizado_por = null,
                     volumen_pedido_en = null, volumen_pedido_por = null
     where id = p_live;
    if l.volumen_autorizado_en is not null then
      -- Se quita: las cuentas sin nota de cobro regresan al precio normal del live
      for v_cuenta in select id from live_cuentas
                       where live_id = p_live and estado in ('abierta', 'por_pagar')
                         and cobro_enviado_en is null and coalesce(monto_pagado, 0) = 0 loop
        update live_apartados a set precio = coalesce(l.precio, v_normal), actualizado_en = now()
         where a.cuenta_id = v_cuenta and a.estado = 'apartada'
           and a.precio is distinct from coalesce(l.precio, v_normal)
           and exists (select 1 from prendas p where p.numero = a.prenda and p.precio is not distinct from v_normal);
        perform live_recalcular(v_cuenta);
        v_n := v_n + 1;
      end loop;
    end if;
    perform bitacora_anotar(case when l.volumen_autorizado_en is not null then 'precio por volumen quitado' else 'precio por volumen rechazado' end,
                            jsonb_build_object('live', p_live, 'por', v_por));
  end if;
  return jsonb_build_object('autorizado', p_autorizar, 'cuentas', v_n);
end $$;

revoke all on function public.live_volumen_pedir(uuid, text) from public, anon;
revoke all on function public.live_volumen_autorizar(uuid, boolean, text) from public, anon;
grant execute on function public.live_volumen_pedir(uuid, text) to authenticated, service_role;
grant execute on function public.live_volumen_autorizar(uuid, boolean, text) to authenticated, service_role;

-- "Corregir precio" del live: después de corregir se vuelve a aplicar el precio por volumen
-- (si el live no lo tiene autorizado, no cambia nada).
create or replace function public.live_precio(p_live uuid, p_precio numeric)
returns numeric
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_normal numeric;
  v_cuenta uuid;
begin
  if not puede_operar() then raise exception 'Tu nivel de acceso no permite hacer esto.'; end if;
  if p_precio is null or not (p_precio = any (live_precios_validos())) then
    raise exception 'El precio del live solo puede ser $89 o $129.';
  end if;
  update lives set precio = p_precio where id = p_live and tipo = 'redes' and estado = 'activo';
  if not found then raise exception 'Ese live ya no está en curso.'; end if;

  select coalesce(precio, 89) into v_normal from live_config limit 1;
  update live_apartados a set precio = p_precio, actualizado_en = now()
   where a.live_id = p_live and a.estado in ('apartada', 'espera') and a.precio is distinct from p_precio
     and exists (select 1 from prendas p where p.numero = a.prenda and p.precio is not distinct from v_normal);

  for v_cuenta in select id from live_cuentas where live_id = p_live and estado = 'abierta' loop
    perform live_recalcular(v_cuenta);
    perform live_volumen_aplicar(v_cuenta);
  end loop;
  return p_precio;
end $$;
