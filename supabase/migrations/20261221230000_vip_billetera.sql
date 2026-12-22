-- =====================================================================
-- App VIP: billetera de la clienta (saldo, recargas y sellos)
-- Solo agrega tablas y funciones nuevas; no cambia nada de lo que ya usa el equipo.
-- - Saldo: suma de movimientos confirmados. Una recarga que pide la clienta queda "en revisión"
--   y NO suma al saldo hasta que alguien del equipo (o el agente de conciliación) la confirme.
-- - El saldo todavía no se descuenta solo de ningún pedido (pendiente de decidir).
-- - Sellos: 1 por cada pedido pagado de 5 prendas o más, contando desde que se activó la billetera.
--   Cada 10 sellos dan una prenda de regalo; la entrega la registra el equipo (vip_regalos).
-- =====================================================================
create table if not exists public.vip_billetera_config (
  id boolean primary key default true check (id),
  sello_prendas int not null default 5,
  sellos_meta int not null default 10,
  sellos_desde timestamptz not null default now(),
  recarga_min numeric not null default 50,
  recarga_max numeric not null default 20000
);
insert into public.vip_billetera_config (id) values (true) on conflict do nothing;

create table if not exists public.vip_billetera_mov (
  id uuid primary key default gen_random_uuid(),
  clienta_id uuid not null references public.clientas (id),
  tipo text not null check (tipo in ('recarga', 'pago', 'ajuste')),
  monto numeric not null check (monto <> 0),
  estado text not null default 'revision' check (estado in ('revision', 'ok', 'rechazada')),
  concepto text not null,
  creado_en timestamptz not null default now(),
  resuelto_en timestamptz,
  resuelto_por text
);
create index if not exists vip_billetera_mov_clienta on public.vip_billetera_mov (clienta_id, creado_en desc);

create table if not exists public.vip_regalos (
  id uuid primary key default gen_random_uuid(),
  clienta_id uuid not null references public.clientas (id),
  entregado_en timestamptz not null default now(),
  entregado_por text,
  nota text
);
create index if not exists vip_regalos_clienta on public.vip_regalos (clienta_id);

alter table public.vip_billetera_config enable row level security;
alter table public.vip_billetera_mov enable row level security;
alter table public.vip_regalos enable row level security;

-- Lo que ve la clienta en su billetera
create or replace function public.vip_billetera(p_sesion text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_cl uuid := vip_clienta(p_sesion);
  g vip_billetera_config;
  v_sellos int; v_regalos int;
begin
  select * into g from vip_billetera_config where id;
  select count(*) into v_sellos from live_cuentas c
   where c.clienta_id = v_cl and c.estado = 'pagada' and c.pagada_en >= g.sellos_desde
     and (select count(*) from live_apartados a where a.cuenta_id = c.id and a.estado = 'pagada') >= g.sello_prendas;
  v_regalos := greatest(0, v_sellos / g.sellos_meta - (select count(*) from vip_regalos r where r.clienta_id = v_cl)::int);
  return jsonb_build_object(
    'saldo', (select coalesce(sum(monto), 0) from vip_billetera_mov where clienta_id = v_cl and estado = 'ok'),
    'en_revision', (select coalesce(sum(monto), 0) from vip_billetera_mov where clienta_id = v_cl and estado = 'revision' and tipo = 'recarga'),
    'sellos', case when v_regalos > 0 and v_sellos % g.sellos_meta = 0 then g.sellos_meta else v_sellos % g.sellos_meta end,
    'sellos_meta', g.sellos_meta, 'sello_prendas', g.sello_prendas, 'regalos', v_regalos,
    'movimientos', coalesce((select jsonb_agg(jsonb_build_object('concepto', m.concepto, 'fecha', m.creado_en, 'monto', m.monto, 'estado', m.estado) order by m.creado_en desc)
       from (select * from vip_billetera_mov where clienta_id = v_cl and estado in ('ok', 'revision') order by creado_en desc limit 40) m), '[]'::jsonb));
end $$;

-- La clienta avisa que quiere recargar: queda en revisión y se avisa al equipo. No mueve dinero ni suma saldo.
create or replace function public.vip_recarga_pedir(p_sesion text, p_monto numeric) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_cl uuid := vip_clienta(p_sesion);
  g vip_billetera_config;
  c clientas;
  v_id uuid;
  v_monto numeric := round(coalesce(p_monto, 0));
begin
  select * into g from vip_billetera_config where id;
  if v_monto < g.recarga_min or v_monto > g.recarga_max then return jsonb_build_object('ok', false, 'motivo', 'monto'); end if;
  if (select count(*) from vip_billetera_mov where clienta_id = v_cl and estado = 'revision') >= 3 then
    return jsonb_build_object('ok', false, 'motivo', 'pendientes');
  end if;
  select * into c from clientas where id = v_cl;
  insert into vip_billetera_mov (clienta_id, tipo, monto, concepto) values (v_cl, 'recarga', v_monto, 'Recarga por transferencia') returning id into v_id;
  begin
    perform avisos_encolar('caja', 'recarga_vip:' || v_id,
      format('%s quiere recargar $%s en su billetera', trim(c.nombre || coalesce(' ' || c.apellidos, '')), v_monto),
      'Mándale los datos para transferir. Su saldo sube hasta que se confirme el pago.', 'index.html');
  exception when others then null;
  end;
  return jsonb_build_object('ok', true);
end $$;

-- El equipo (Dueña o supervisor) confirma o rechaza una recarga ya revisada contra el banco.
create or replace function public.vip_recarga_resolver(p_id uuid, p_confirmar boolean, p_usuario text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare m vip_billetera_mov;
begin
  if mi_rol() is null or mi_rol() not in ('duena', 'supervisor') then raise exception 'Tu nivel de acceso no permite confirmar recargas.'; end if;
  update vip_billetera_mov set estado = case when p_confirmar then 'ok' else 'rechazada' end, resuelto_en = now(), resuelto_por = p_usuario
   where id = p_id and estado = 'revision' and tipo = 'recarga' returning * into m;
  if not found then return jsonb_build_object('ok', false); end if;
  if p_confirmar then
    perform vip_avisar(m.clienta_id, 'recarga:' || m.id, 'Tu recarga ya está en tu billetera', format('Se sumaron $%s a tu saldo.', m.monto));
  end if;
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.vip_billetera(text), public.vip_recarga_pedir(text, numeric), public.vip_recarga_resolver(uuid, boolean, text) from public;
grant execute on function public.vip_billetera(text), public.vip_recarga_pedir(text, numeric) to anon, authenticated;
revoke all on function public.vip_recarga_resolver(uuid, boolean, text) from anon;
grant execute on function public.vip_recarga_resolver(uuid, boolean, text) to authenticated;
