-- =====================================================================
-- Etiquetas de prendas en rollo (Zebra ZT230, 4 x 3 pulgadas): una etiqueta por clave.
-- Ya no hacen falta hojas completas de 6: se puede pedir cualquier cantidad de 1 a 600.
-- =====================================================================
create or replace function public.etiquetas_generar(p_cantidad integer, p_usuario text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_nums integer[];
  l etiquetas_lotes;
begin
  if not puede_imprimir_etiquetas() then raise exception 'Tu nivel de acceso no permite imprimir etiquetas.'; end if;
  if p_cantidad is null or p_cantidad < 1 or p_cantidad > 600 then
    raise exception 'Escribe entre 1 y 600 etiquetas.';
  end if;
  perform pg_advisory_xact_lock(hashtext('etiquetas'));
  v_nums := etiquetas_siguientes(coalesce((select max(hasta) + 1 from etiquetas_lotes), 2278), p_cantidad);
  if cardinality(v_nums) < p_cantidad then
    raise exception 'Solo quedan % claves por imprimir.', cardinality(v_nums);
  end if;
  insert into etiquetas_lotes (desde, hasta, cantidad, hecho_por)
  values (v_nums[1], v_nums[p_cantidad], p_cantidad,
          coalesce(nullif(trim(p_usuario), ''), (select email from auth.users where id = auth.uid())))
  returning * into l;
  insert into prendas (numero, precio, registrada_por)
  select n, coalesce((select precio from live_config limit 1), 89), 'etiqueta impresa' from unnest(v_nums) n
  on conflict (numero) do nothing;
  return etiquetas_lote_json(l)
    || jsonb_build_object('claves', (select jsonb_agg(num_a_clave(n) order by n) from unnest(v_nums) n));
end $$;
