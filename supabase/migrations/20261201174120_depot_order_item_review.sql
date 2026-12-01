begin;

alter table public.depot_orders
  drop constraint depot_orders_status_check,
  add constraint depot_orders_status_check check (status in ('pending','preparing','sent','received','returned')),
  add column review_version integer not null default 0,
  add column line_review jsonb not null default '[]' check (
    jsonb_typeof(line_review) = 'array' and
    (line_review = '[]'::jsonb or jsonb_array_length(line_review) = jsonb_array_length(lines))
  );

-- Decisions use the positions of the submitted lines. A version binds every
-- decision and replacement to the exact snapshot the user opened.
create function stock_security.bump_order_review_version()
returns trigger language plpgsql set search_path = '' as $$
begin
  new.review_version := old.review_version + 1;
  return new;
end;
$$;
create trigger bump_order_review_version before update on public.depot_orders
  for each row when (
    (new.lines, new.depot, new.status, new.line_review) is distinct from
    (old.lines, old.depot, old.status, old.line_review)
  ) execute function stock_security.bump_order_review_version();

-- All order entry points use the same catalog, shortage and packaging checks.
-- A revision passes only the rejected subset through validation so approved
-- snapshots survive later product or warehouse changes.
create function stock_security.validated_depot_lines(requested_lines jsonb, prior_lines jsonb)
returns jsonb language plpgsql set search_path = '' as $$
declare
  item jsonb;
  material record;
  prior_measure record;
  liquid boolean;
  stock_catalog jsonb;
  stocked boolean;
  previous jsonb;
  line_code text;
  line_product text;
  line_sap text;
  line_pack text;
  available numeric;
  shortage boolean;
  saved_lines jsonb := '[]'::jsonb;
  weight numeric;
  quantity numeric;
  package_kg numeric;
  field_name text;
begin
  if jsonb_typeof(requested_lines) is distinct from 'array' then
    raise exception 'Order lines required' using errcode='23514';
  end if;
  if jsonb_array_length(requested_lines) not between 1 and 100 then
    raise exception 'Enter 1 to 100 order lines' using errcode='23514';
  end if;
  select coalesce(jsonb_agg(c), '[]'::jsonb) into stock_catalog from stock_security.depot_stock_catalog_v2() c;
  for item in select value from jsonb_array_elements(requested_lines)
  loop
    line_code := btrim(item->>'code');
    line_pack := btrim(item->>'pack');
    if jsonb_typeof(item->'code') is distinct from 'string' or length(line_code) not between 1 and 120
      or jsonb_typeof(item->'pack') is distinct from 'string' or length(line_pack) > 120 then
      raise exception 'Enter a material code and valid packaging' using errcode='23514';
    end if;
    select c.* into material
      from jsonb_to_recordset(stock_catalog) as c(code text, product text, sap text, pack text, weight_kg numeric, available_mt numeric, is_liquid boolean)
      where upper(c.code) = upper(line_code) order by (c.code = line_code) desc, c.code limit 1;
    stocked := found;
    previous := null;
    if prior_lines is not null then
      select line into previous from jsonb_array_elements(prior_lines) as a(line)
        where line->>'code' = line_code and line->>'pack' = line_pack;
    end if;
    if stocked and line_pack is not distinct from material.pack then
      line_code := material.code;
      line_product := material.product;
      line_sap := coalesce(material.sap, '');
      package_kg := material.weight_kg;
      liquid := material.is_liquid;
    elsif previous is not null then
      line_product := previous->>'product';
      line_sap := coalesce(previous->>'sap', '');
      select * into prior_measure from stock_security.stock_package_measure(previous);
      liquid := coalesce((previous->>'is_liquid')::boolean, prior_measure.is_liquid);
      -- Older liquid snapshots may carry a weight from the former density rule.
      if liquid and not (previous ? 'is_liquid') then
        package_kg := prior_measure.weight_kg;
      else
        package_kg := coalesce((previous->>'weight_kg')::numeric, prior_measure.weight_kg);
      end if;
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
      weight := round(quantity * package_kg / 1000, case when liquid then 9 else 3 end);
    else
      if jsonb_typeof(item->'mt') is distinct from 'number' then
        raise exception 'Enter the weight in metric tonnes' using errcode='23514';
      end if;
      weight := (item->>'mt')::numeric;
    end if;
    if quantity<=0 or weight<=0 or weight>1000000000 or (not liquid and weight<>round(weight,3)) then
      raise exception 'Quantity and weight must be positive' using errcode='23514';
    end if;
    shortage := weight > available;
    if shortage and item->'stock_request' is distinct from 'true'::jsonb then
      raise exception 'Confirm the depot stock shortfall' using errcode='23514';
    end if;
    if item ? 'remarks' and (jsonb_typeof(item->'remarks') is distinct from 'string' or length(item->>'remarks')>2000) then
      raise exception 'Invalid item remarks' using errcode='23514';
    end if;
    saved_lines := saved_lines || jsonb_build_array(jsonb_build_object(
      'code',line_code,'product',line_product,'sap',line_sap,'pack',line_pack,'quantity',quantity,'mt',weight,
      'weight_kg',package_kg,'is_liquid',liquid,'available_mt',available,'stock_request',shortage,
      'unlisted',not stocked and previous->'unlisted' is not distinct from 'true'::jsonb,
      'remarks',coalesce(item->>'remarks',''),'average_sales',item->'average_sales','system_stock',item->'system_stock','physical_stock',item->'physical_stock'));
  end loop;
  return saved_lines;
end;
$$;

create or replace function stock_security.save_depot_order(request_id uuid, requested_lines jsonb, requested_depot text, edit_order boolean)
returns uuid language plpgsql security definer set search_path = ''
as $$
declare
  actor uuid := auth.uid();
  depot_name text;
  saved_lines jsonb;
  total_weight numeric;
  existing_order public.depot_orders%rowtype;
  role_name text := stock_security.workspace_role();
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
  if request_id is null then raise exception 'Order reference required' using errcode='23514'; end if;
  if edit_order and existing_order.status='returned' then
    raise exception 'Only rejected items can be adjusted on a returned order' using errcode='23514';
  end if;
  saved_lines := stock_security.validated_depot_lines(requested_lines, existing_order.lines);
  select sum((l->>'mt')::numeric) into total_weight from jsonb_array_elements(saved_lines) l;
  if edit_order then
    if existing_order.line_review <> '[]' and existing_order.status in ('sent','received')
       and (saved_lines, depot_name) is distinct from (existing_order.lines, existing_order.depot) then
      raise exception 'Move this reviewed order back to Pending before editing items' using errcode='23514';
    end if;
    update public.depot_orders set depot=depot_name,
      line_review=case when existing_order.line_review <> '[]'
        and (saved_lines, depot_name) is distinct from (existing_order.lines, existing_order.depot)
        then (select jsonb_agg('pending'::text) from jsonb_array_elements(saved_lines)) else existing_order.line_review end, lines=saved_lines, total_mt=total_weight,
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

-- Lock once before checking the remarks against the current line list so an
-- in-flight replacement cannot receive remarks meant for the previous item.
create or replace function stock_security.save_depot_remarks(order_id uuid, expected_remarks jsonb, new_remarks jsonb)
returns void language plpgsql security definer set search_path='' as $$
declare
  current_order public.depot_orders%rowtype;
  entry jsonb;
begin
  if not stock_security.has_live_session() or coalesce(stock_security.workspace_role(),'') not in ('full_access','depot_manager') then
    raise exception 'Manager permission required' using errcode='42501';
  end if;
  select * into current_order from public.depot_orders where id=order_id and deleted_at is null for update;
  if not found or current_order.remarks is distinct from expected_remarks then
    raise exception 'Order changed. Reopen it before saving' using errcode='23514';
  end if;
  if jsonb_typeof(new_remarks) is distinct from 'array' then raise exception 'Invalid remarks' using errcode='23514'; end if;
  if jsonb_array_length(new_remarks)>100 then raise exception 'Invalid remarks' using errcode='23514'; end if;
  for entry in select value from jsonb_array_elements(new_remarks) loop
    if jsonb_typeof(entry->'code') is distinct from 'string' or jsonb_typeof(entry->'pack') is distinct from 'string'
      or jsonb_typeof(entry->'remarks') is distinct from 'string' or length(entry->>'remarks')>2000 then
      raise exception 'Invalid remarks' using errcode='23514';
    end if;
    if not exists(select 1 from jsonb_array_elements(current_order.lines) l
      where (l->>'code',l->>'pack')=(entry->>'code',entry->>'pack')) then
      raise exception 'Order item changed' using errcode='23514';
    end if;
  end loop;
  update public.depot_orders set remarks=new_remarks,remarks_updated_at=clock_timestamp(),remarks_updated_by=auth.uid()
  where id=order_id;
end;
$$;

create function stock_security.review_depot_order(
  order_id uuid, expected_version integer, decisions jsonb, send_back boolean,
  expected_remarks jsonb default null, new_remarks jsonb default null
)
returns void language plpgsql security definer set search_path = '' as $$
declare
  current_order public.depot_orders%rowtype;
begin
  if not stock_security.has_live_session() or coalesce(stock_security.workspace_role(),'') not in ('depot_manager','full_access') then
    raise exception 'Manager permission required' using errcode='42501';
  end if;
  select * into current_order from public.depot_orders where id=order_id and deleted_at is null for update;
  if not found or current_order.review_version is distinct from expected_version or current_order.status not in ('pending','preparing') then
    raise exception 'Order changed. Reopen it before saving' using errcode='23514';
  end if;
  if send_back is null or jsonb_typeof(decisions) is distinct from 'array' then
    raise exception 'Invalid item review' using errcode='23514';
  end if;
  if jsonb_array_length(decisions) <> jsonb_array_length(current_order.lines) or exists (
    select 1 from jsonb_array_elements(decisions) d where d not in ('"approved"','"rejected"','"pending"')
  ) then
    raise exception 'Invalid item review' using errcode='23514';
  end if;
  if send_back and not (decisions ? 'rejected') then
    raise exception 'Reject at least one item to return the order' using errcode='23514';
  end if;
  if (expected_remarks is null) <> (new_remarks is null) then
    raise exception 'Invalid remarks' using errcode='23514';
  end if;
  if new_remarks is not null then
    perform stock_security.save_depot_remarks(order_id,expected_remarks,new_remarks);
  end if;
  update public.depot_orders set line_review=decisions,
    status=case when send_back then 'returned' else status end,
    status_changed_at=case when send_back then clock_timestamp() else status_changed_at end,
    status_changed_by=case when send_back then auth.uid() else status_changed_by end
  where id=order_id;
end;
$$;

create function stock_security.resubmit_depot_order(order_id uuid, expected_version integer, replacements jsonb)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  actor uuid := auth.uid();
  role_name text := stock_security.workspace_role();
  current_order public.depot_orders%rowtype;
  indexes integer[] := '{}';
  requested_lines jsonb := '[]';
  prior_lines jsonb := '[]';
  saved_lines jsonb;
  saved_review jsonb;
  validated jsonb;
  entry jsonb;
  revised jsonb;
  original jsonb;
  line_index integer;
  pos integer;
begin
  if not stock_security.has_live_session() or coalesce(role_name,'') not in ('depot_only','full_access') then
    raise exception 'Order revision permission required' using errcode='42501';
  end if;
  select o.* into current_order from public.depot_orders o
  where o.id=order_id and o.user_id=actor and o.deleted_at is null and
    (role_name='full_access' or exists (
      select 1 from public.depot_supervisors s where s.user_id=actor and
        (case when o.depot_number is null then stock_security.depot_name_key(o.depot)=stock_security.depot_name_key(s.depot)
              else s.depot_number=o.depot_number end)
    )) for update;
  if not found then raise exception 'Order revision permission required' using errcode='42501'; end if;
  if current_order.review_version is distinct from expected_version or current_order.status <> 'returned' then
    raise exception 'Order changed. Reopen it before saving' using errcode='23514';
  end if;
  if jsonb_typeof(replacements) is distinct from 'array' then
    raise exception 'Adjust every rejected item before resubmitting' using errcode='23514';
  end if;
  if jsonb_array_length(replacements) <> (
    select count(*) from jsonb_array_elements_text(current_order.line_review) d where d='rejected'
  ) then raise exception 'Adjust every rejected item before resubmitting' using errcode='23514'; end if;
  for entry in select value from jsonb_array_elements(replacements) loop
    if jsonb_typeof(entry->'line') is distinct from 'object' or jsonb_typeof(entry->'index') is distinct from 'number'
       or (entry->>'index') !~ '^[0-9]{1,2}$' then
      raise exception 'Only rejected items can be adjusted' using errcode='23514';
    end if;
    line_index := (entry->>'index')::integer;
    if current_order.line_review->>line_index is distinct from 'rejected' or line_index=any(indexes) then
      raise exception 'Only rejected items can be adjusted' using errcode='23514';
    end if;
    indexes := array_append(indexes,line_index);
    requested_lines := requested_lines || jsonb_build_array(entry->'line');
    prior_lines := prior_lines || jsonb_build_array(current_order.lines->line_index);
  end loop;
  validated := stock_security.validated_depot_lines(requested_lines,prior_lines);
  saved_lines := current_order.lines;
  saved_review := current_order.line_review;
  for pos in 1..cardinality(indexes) loop
    line_index := indexes[pos];
    revised := validated->(pos-1);
    original := current_order.lines->line_index;
    if (original->>'code',original->>'pack',original->'quantity') is not distinct from
       (revised->>'code',revised->>'pack',revised->'quantity') then
      raise exception 'Change the quantity or select another item for each rejected line' using errcode='23514';
    end if;
    saved_lines := jsonb_set(saved_lines,array[line_index::text],revised);
    saved_review := jsonb_set(saved_review,array[line_index::text],'"pending"');
  end loop;
  if exists (select 1 from jsonb_array_elements(saved_lines) l group by l->>'code',l->>'pack' having count(*)>1) then
    raise exception 'Combine duplicate materials on one line' using errcode='23514';
  end if;
  update public.depot_orders set lines=saved_lines, line_review=saved_review,
    total_mt=(select sum((l->>'mt')::numeric) from jsonb_array_elements(saved_lines) l),
    status='pending',status_changed_at=clock_timestamp(),status_changed_by=actor,
    remarks=coalesce((select jsonb_agg(r.entry order by r.pos)
      from jsonb_array_elements(current_order.remarks) with ordinality as r(entry,pos)
      where exists (select 1 from jsonb_array_elements(saved_lines) l
        where (l->>'code',l->>'pack')=(r.entry->>'code',r.entry->>'pack'))),'[]')
  where id=order_id;
  return order_id;
end;
$$;

create or replace function stock_security.change_depot_order_status(order_id uuid, expected_status text, new_status text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  role_name text := stock_security.workspace_role();
  current_order public.depot_orders%rowtype;
  receiving boolean := role_name is not distinct from 'depot_only'
    and expected_status is not distinct from 'sent' and new_status is not distinct from 'received';
begin
  if not stock_security.has_live_session() or (coalesce(role_name,'') not in ('full_access','depot_manager') and not receiving) then
    raise exception 'Order status permission required' using errcode='42501';
  end if;
  select * into current_order from public.depot_orders where id=order_id and deleted_at is null
    and (not receiving or user_id=auth.uid()) for update;
  if not found or current_order.status is distinct from expected_status then
    raise exception 'Order status changed or order unavailable' using errcode='23514';
  end if;
  if expected_status='returned' or new_status='returned' then
    raise exception 'Use item review to return an order and resubmission to reopen it' using errcode='23514';
  end if;
  if new_status in ('sent','received') and current_order.line_review ?| array['pending','rejected'] then
    raise exception 'Approve every reviewed item before sending the order' using errcode='23514';
  end if;
  update public.depot_orders set status=new_status,status_changed_at=clock_timestamp(),status_changed_by=auth.uid() where id=order_id;
end;
$$;

-- Older clients may still place orders. Editing a changed snapshot requires
-- the version that was shown to the administrator.
create function stock_security.save_managed_depot_order(request_id uuid, requested_lines jsonb, requested_depot text, edit_order boolean, expected_version integer)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  version_seen integer;
begin
  if not stock_security.has_live_session() or stock_security.workspace_role() is distinct from 'full_access' then
    raise exception 'Full Access required' using errcode='42501';
  end if;
  if edit_order then
    select review_version into version_seen from public.depot_orders where id=request_id and deleted_at is null for update;
    if not found or expected_version is distinct from version_seen then
      raise exception 'Order changed. Reopen it before saving' using errcode='23514';
    end if;
  end if;
  return stock_security.save_depot_order(request_id,requested_lines,requested_depot,edit_order);
end;
$$;

create or replace function stock_security.save_managed_depot_order(request_id uuid, requested_lines jsonb, requested_depot text, edit_order boolean)
returns uuid language sql security definer set search_path = '' as $$
  select stock_security.save_managed_depot_order(request_id,requested_lines,requested_depot,edit_order,0);
$$;

create function public.save_managed_depot_order(request_id uuid, requested_lines jsonb, requested_depot text, edit_order boolean, expected_version integer)
returns uuid language sql security invoker set search_path = '' as $$
  select stock_security.save_managed_depot_order(request_id,requested_lines,requested_depot,edit_order,expected_version);
$$;
create function public.review_depot_order(
  order_id uuid, expected_version integer, decisions jsonb, send_back boolean,
  expected_remarks jsonb default null, new_remarks jsonb default null
)
returns void language sql security invoker set search_path = '' as $$
  select stock_security.review_depot_order(order_id,expected_version,decisions,send_back,expected_remarks,new_remarks);
$$;
create function public.resubmit_depot_order(order_id uuid, expected_version integer, replacements jsonb)
returns uuid language sql security invoker set search_path = '' as $$
  select stock_security.resubmit_depot_order(order_id,expected_version,replacements);
$$;

revoke all on function stock_security.bump_order_review_version(), stock_security.validated_depot_lines(jsonb,jsonb),
  stock_security.save_managed_depot_order(uuid,jsonb,text,boolean,integer), public.save_managed_depot_order(uuid,jsonb,text,boolean,integer),
  stock_security.review_depot_order(uuid,integer,jsonb,boolean,jsonb,jsonb), public.review_depot_order(uuid,integer,jsonb,boolean,jsonb,jsonb),
  stock_security.resubmit_depot_order(uuid,integer,jsonb), public.resubmit_depot_order(uuid,integer,jsonb)
  from public,anon,authenticated;
grant execute on function
  stock_security.save_managed_depot_order(uuid,jsonb,text,boolean,integer), public.save_managed_depot_order(uuid,jsonb,text,boolean,integer),
  stock_security.review_depot_order(uuid,integer,jsonb,boolean,jsonb,jsonb), public.review_depot_order(uuid,integer,jsonb,boolean,jsonb,jsonb),
  stock_security.resubmit_depot_order(uuid,integer,jsonb), public.resubmit_depot_order(uuid,integer,jsonb)
  to authenticated;
notify pgrst,'reload schema';
commit;
