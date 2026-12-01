begin;

create function stock_security.stock_package_kg(item jsonb)
returns numeric language plpgsql immutable set search_path = '' as $$
declare
  packaging jsonb := item->'packaging';
  size numeric;
  weight numeric;
  matched text[];
begin
  if jsonb_typeof(packaging) = 'object' then
    if jsonb_typeof(packaging->'size') is distinct from 'number' then return null; end if;
    size := (packaging->>'size')::numeric;
    weight := case packaging->>'unit'
      when 'kg' then size
      when 'g' then size / 1000
      when 'ml' then case when jsonb_typeof(packaging->'density') = 'number'
        then size * (packaging->>'density')::numeric / 1000 end
      when 'qty' then case when size = trunc(size) and jsonb_typeof(packaging->'weightKg') = 'number'
        then size * (packaging->>'weightKg')::numeric end
    end;
    return case when size > 0 and weight > 0 then weight end;
  end if;
  matched := regexp_match(replace(item->>'pack', ',', ''), '([0-9]+(?:\.[0-9]+)?|\.[0-9]+)\s*(kg|g|mt|t|tonnes?|tons?)\y', 'i');
  weight := matched[1]::numeric * case lower(matched[2]) when 'kg' then 1 when 'g' then 0.001 else 1000 end;
  return case when weight > 0 then weight end;
end;
$$;

create function stock_security.depot_stock_catalog()
returns table(code text, product text, sap text, pack text, weight_kg numeric, available_mt numeric)
language sql stable security definer set search_path = '' as $$
  with caller as materialized (
    select stock_security.has_live_session() and (
      stock_security.workspace_role() in ('full_access','depot_manager','stock_manager','view_only')
      or (stock_security.workspace_role() = 'depot_only' and exists (
        select 1 from public.depot_supervisors where user_id = auth.uid()
      ))
    ) as allowed
  ), active_stock as (
    select x.item, x.item->>'code' as code
    from caller
    join public.etg_stock_state s on s.id = 1 and caller.allowed
    cross join lateral jsonb_array_elements(s.data->'stock') as x(item)
    where nullif(x.item->>'code', '') is not null and x.item->>'archived' is distinct from 'true'
  ), ranked as (
    select item, code, sum((item->>'balance')::numeric) over (partition by code) as available_mt,
      row_number() over (partition by code order by (item->>'balance')::numeric desc, item->>'id') as priority
    from active_stock
  )
  select code, item->>'product', item->>'sap', item->>'pack',
    stock_security.stock_package_kg(item), available_mt
  from ranked where priority = 1;
$$;

create function public.depot_stock_catalog()
returns table(code text, product text, sap text, pack text, weight_kg numeric, available_mt numeric)
language sql stable security invoker set search_path = '' as $$
  select * from stock_security.depot_stock_catalog();
$$;

create or replace function stock_security.depot_catalog()
returns table(code text, product text, pack text)
language sql stable security invoker set search_path = '' as $$
  select c.code, c.product, c.pack from stock_security.depot_stock_catalog() c;
$$;

revoke all on function stock_security.stock_package_kg(jsonb),
  stock_security.depot_stock_catalog(), public.depot_stock_catalog() from public, anon, authenticated;
grant execute on function stock_security.depot_stock_catalog(), public.depot_stock_catalog() to authenticated;
revoke all on public.depot_products from public, anon, authenticated;

create or replace function stock_security.save_depot_order(request_id uuid, requested_lines jsonb, requested_depot text, edit_order boolean)
returns uuid language plpgsql security definer set search_path = ''
as $$
declare
  actor uuid := auth.uid();
  depot_name text;
  item jsonb;
  material record;
  stock_catalog jsonb;
  stocked boolean;
  previous jsonb;
  line_code text;
  line_product text;
  line_sap text;
  line_pack text;
  available numeric;
  saved_lines jsonb := '[]'::jsonb;
  weight numeric;
  total_weight numeric := 0;
  existing_order public.depot_orders%rowtype;
  role_name text := stock_security.workspace_role();
  quantity numeric;
  package_kg numeric;
  field_name text;
begin
  if role_name='full_access' then
    depot_name := btrim(requested_depot);
    if length(coalesce(depot_name,'')) not between 1 and 120 then
      raise exception 'Enter a depot name' using errcode='23514';
    end if;
  elsif role_name='depot_only' and not edit_order then
    select depot into depot_name from public.depot_supervisors where user_id=actor;
  end if;
  if depot_name is null or not stock_security.has_live_session() then
    raise exception 'Order write permission required' using errcode='42501';
  end if;
  select * into existing_order from public.depot_orders where id=request_id for update;
  if edit_order then
    if not found or existing_order.deleted_at is not null then
      raise exception 'Order unavailable' using errcode='23514';
    end if;
  elsif found then
    if existing_order.user_id=actor and existing_order.deleted_at is null then return request_id; end if;
    raise exception 'Order reference already in use' using errcode='23514';
  end if;
  if request_id is null or jsonb_typeof(requested_lines) is distinct from 'array' then
    raise exception 'Order lines required' using errcode='23514';
  end if;
  if jsonb_array_length(requested_lines) not between 1 and 100 then
    raise exception 'Enter 1 to 100 order lines' using errcode='23514';
  end if;
  select coalesce(jsonb_agg(c), '[]'::jsonb) into stock_catalog from stock_security.depot_stock_catalog() c;
  for item in select value from jsonb_array_elements(requested_lines)
  loop
    line_code := btrim(item->>'code');
    line_pack := btrim(item->>'pack');
    if jsonb_typeof(item->'code') is distinct from 'string' or length(line_code) not between 1 and 120
      or jsonb_typeof(item->'pack') is distinct from 'string' or length(line_pack) > 120 then
      raise exception 'Enter a material code and valid packaging' using errcode='23514';
    end if;
    select c.* into material
      from jsonb_to_recordset(stock_catalog) as c(code text, product text, sap text, pack text, weight_kg numeric, available_mt numeric)
      where upper(c.code) = upper(line_code) order by (c.code = line_code) desc, c.code limit 1;
    stocked := found;
    previous := null;
    if edit_order then
      select line into previous from jsonb_array_elements(existing_order.lines) as a(line)
        where line->>'code' = line_code and line->>'pack' = line_pack;
    end if;
    if stocked and line_pack is not distinct from material.pack then
      line_code := material.code;
      line_product := material.product;
      line_sap := coalesce(material.sap, '');
      package_kg := material.weight_kg;
    elsif previous is not null then
      line_product := previous->>'product';
      line_sap := coalesce(previous->>'sap', '');
      package_kg := coalesce((previous->>'weight_kg')::numeric, stock_security.stock_package_kg(previous));
    elsif not stocked and item->'unlisted' = 'true'::jsonb then
      line_code := upper(line_code);
      line_product := btrim(item->>'product');
      line_sap := btrim(coalesce(item->>'sap', ''));
      if jsonb_typeof(item->'product') is distinct from 'string' or length(line_product) not between 1 and 240
        or length(line_sap) > 100 or length(line_pack) = 0 then
        raise exception 'Enter the unlisted item name and packaging' using errcode='23514';
      end if;
      package_kg := stock_security.stock_package_kg(item - 'packaging');
    else
      raise exception 'The material or its packaging changed. Reopen the order and select it again.' using errcode='23514';
    end if;
    available := case when stocked then material.available_mt else 0 end;
    if exists (select 1 from jsonb_array_elements(saved_lines) as a(saved)
      where saved->>'code'=line_code and saved->>'pack'=line_pack) then
      raise exception 'Combine duplicate materials on one line' using errcode='23514';
    end if;
    foreach field_name in array array['quantity','average_sales','system_stock','physical_stock']
    loop
      if jsonb_typeof(item->field_name) is distinct from 'number'
        or (item->>field_name)::numeric < 0 or (item->>field_name)::numeric > 1000000000
        or (item->>field_name)::numeric <> round((item->>field_name)::numeric,3) then
        raise exception 'Enter valid quantities' using errcode='23514';
      end if;
    end loop;
    quantity := (item->>'quantity')::numeric;
    if package_kg > 0 then
      weight := round(quantity * package_kg / 1000, 3);
    else
      if jsonb_typeof(item->'mt') is distinct from 'number' then
        raise exception 'Enter the weight in metric tonnes' using errcode='23514';
      end if;
      weight := (item->>'mt')::numeric;
    end if;
    if quantity<=0 or weight<=0 or weight>1000000000 or weight<>round(weight,3) then
      raise exception 'Quantity and weight must be positive' using errcode='23514';
    end if;
    if item ? 'remarks' and (jsonb_typeof(item->'remarks') is distinct from 'string' or length(item->>'remarks')>2000) then
      raise exception 'Invalid item remarks' using errcode='23514';
    end if;
    saved_lines := saved_lines || jsonb_build_array(jsonb_build_object(
      'code',line_code,'product',line_product,'sap',line_sap,'pack',line_pack,'quantity',quantity,'mt',weight,
      'weight_kg',package_kg,'available_mt',available,'stock_request',available<=0,
      'unlisted',not stocked and (item->'unlisted' is not distinct from 'true'::jsonb or previous->'unlisted' is not distinct from 'true'::jsonb),
      'remarks',coalesce(item->>'remarks',''),'average_sales',item->'average_sales','system_stock',item->'system_stock','physical_stock',item->'physical_stock'));
    total_weight := total_weight + weight;
  end loop;
  if edit_order then
    update public.depot_orders set depot=depot_name, lines=saved_lines, total_mt=total_weight,
      remarks=coalesce((select jsonb_agg(r.entry order by r.ordinality)
        from jsonb_array_elements(existing_order.remarks) with ordinality as r(entry, ordinality)
        where exists(select 1 from jsonb_array_elements(saved_lines) as s(line)
          where s.line->>'code'=r.entry->>'code' and s.line->>'pack'=r.entry->>'pack')), '[]'::jsonb)
    where id=request_id;
    return request_id;
  end if;
  insert into public.depot_orders(id,user_id,depot,submitted_by,lines,total_mt)
  values(request_id,actor,depot_name,coalesce(nullif(auth.jwt()->>'email',''),actor::text),saved_lines,total_weight)
  on conflict (id) do nothing;
  if not exists(select 1 from public.depot_orders where id=request_id and user_id=actor and deleted_at is null) then
    raise exception 'Order reference already in use' using errcode='23514';
  end if;
  return request_id;
end;
$$;

notify pgrst, 'reload schema';
commit;
