begin;

alter table public.depot_orders add column pickup_points jsonb not null default '[]'
  check (jsonb_typeof(pickup_points) = 'array' and jsonb_array_length(pickup_points) <= 100);

-- A reviewer sees one version for the order lines, decisions and pickup points.
drop trigger bump_order_review_version on public.depot_orders;
create trigger bump_order_review_version before update on public.depot_orders
  for each row when (
    (new.lines, new.depot, new.status, new.line_review, new.pickup_points) is distinct from
    (old.lines, old.depot, old.status, old.line_review, old.pickup_points)
  ) execute function stock_security.bump_order_review_version();

-- Supervisor revisions replace specific positions. Keep the snapshot for a
-- quantity correction, and remove it when that position changes materials.
-- Normal back-office edits can also reorder existing lines.
create function stock_security.keep_matching_pickup_points()
returns trigger language plpgsql set search_path = '' as $$
begin
  select coalesce(jsonb_agg(p.point order by p.idx),'[]'::jsonb) into new.pickup_points
  from jsonb_array_elements(old.pickup_points) with ordinality p(point,idx)
  where exists (
    select 1 from jsonb_array_elements(new.lines) with ordinality l(line,idx)
    where (l.line->>'code',l.line->>'pack')=(p.point->>'code',p.point->>'pack')
      and (old.status <> 'returned' or new.status <> 'pending'
        or (old.lines->(l.idx::integer-1)->>'code',old.lines->(l.idx::integer-1)->>'pack')=
           (p.point->>'code',p.point->>'pack'))
  );
  return new;
end;
$$;
create trigger keep_matching_pickup_points before update of lines on public.depot_orders
  for each row when (old.pickup_points <> '[]'::jsonb and old.lines is distinct from new.lines)
  execute function stock_security.keep_matching_pickup_points();

create function stock_security.save_depot_order_pickups(
  order_id uuid, expected_version integer, pickup_changes jsonb,
  decisions jsonb default null, send_back boolean default false,
  expected_remarks jsonb default null, new_remarks jsonb default null
)
returns void language plpgsql security definer set search_path = '' as $$
declare
  current_order public.depot_orders%rowtype;
  stock_data jsonb;
  points jsonb;
  change jsonb;
  line jsonb;
  changed_indexes integer[] := '{}';
  line_index integer;
  warehouse_id text;
  pickup_name text;
begin
  if not stock_security.has_live_session() or
     coalesce(stock_security.workspace_role(),'') not in ('depot_manager','full_access') then
    raise exception 'Manager permission required' using errcode='42501';
  end if;
  select * into current_order from public.depot_orders where id=order_id and deleted_at is null for update;
  if not found or current_order.review_version is distinct from expected_version
     or current_order.status not in ('pending','preparing') then
    raise exception 'Order changed. Reopen it before saving' using errcode='23514';
  end if;
  if jsonb_typeof(pickup_changes) is distinct from 'array' then
    raise exception 'Invalid pickup changes' using errcode='23514';
  end if;
  if jsonb_array_length(pickup_changes) > jsonb_array_length(current_order.lines)
     or send_back is null or (send_back and decisions is null)
     or (expected_remarks is null) <> (new_remarks is null) then
    raise exception 'Invalid pickup changes' using errcode='23514';
  end if;

  -- Validate all new choices against the same stock snapshot. Clearing a
  -- saved choice remains possible even after its warehouse runs out.
  if exists(select 1 from jsonb_array_elements(pickup_changes) c where c->>'warehouse_id' is not null) then
    select data into stock_data from public.etg_stock_state where id=1 for share;
  end if;
  points := current_order.pickup_points;
  for change in select value from jsonb_array_elements(pickup_changes) loop
    if jsonb_typeof(change->'index') is distinct from 'number' or (change->>'index') !~ '^[0-9]{1,2}$'
       or not (change ? 'warehouse_id') or jsonb_typeof(change->'warehouse_id') not in ('string','null') then
      raise exception 'Invalid pickup changes' using errcode='23514';
    end if;
    line_index := (change->>'index')::integer;
    if line_index >= jsonb_array_length(current_order.lines) or line_index = any(changed_indexes) then
      raise exception 'Invalid pickup changes' using errcode='23514';
    end if;
    changed_indexes := array_append(changed_indexes,line_index);
    line := current_order.lines->line_index;
    warehouse_id := change->>'warehouse_id';
    select coalesce(jsonb_agg(p.point order by p.idx),'[]'::jsonb) into points
      from jsonb_array_elements(points) with ordinality p(point,idx)
      where (p.point->>'code',p.point->>'pack') is distinct from (line->>'code',line->>'pack');
    if warehouse_id is not null then
      with material as materialized (
        select s.item,s.idx from jsonb_array_elements(stock_data->'stock') with ordinality s(item,idx)
        where s.item->>'archived' is distinct from 'true'
          and lower(s.item->>'code')=lower(line->>'code')
          and lower(regexp_replace(s.item->>'pack','[[:space:]]+','','g'))=
              lower(regexp_replace(line->>'pack','[[:space:]]+','','g'))
      ), chosen as (
        select m.item->>'code' as code from material m
        order by (m.item->>'code'=line->>'code') desc, m.idx limit 1
      )
      select w->>'name' into pickup_name from jsonb_array_elements(stock_data->'warehouses') w
      where w->>'id'=warehouse_id and w->>'archived' is distinct from 'true' and exists (
        select 1 from material m join chosen c on m.item->>'code'=c.code
        where m.item->>'warehouse'=warehouse_id and (m.item->>'balance')::numeric>0
      );
      if not found then
        raise exception 'The pickup warehouse no longer has stock for this item. Reopen the order to choose another.' using errcode='23514';
      end if;
      points := points || jsonb_build_array(jsonb_build_object(
        'code',line->>'code','pack',line->>'pack','warehouse_id',warehouse_id,'warehouse_name',pickup_name));
    end if;
  end loop;
  if decisions is not null then
    perform stock_security.review_depot_order(order_id,expected_version,decisions,send_back,expected_remarks,new_remarks);
  elsif new_remarks is not null then
    perform stock_security.save_depot_remarks(order_id,expected_remarks,new_remarks);
  end if;
  if points <> current_order.pickup_points then
    update public.depot_orders set pickup_points=points where id=order_id;
  end if;
end;
$$;

create function public.save_depot_order_pickups(
  order_id uuid, expected_version integer, pickup_changes jsonb,
  decisions jsonb default null, send_back boolean default false,
  expected_remarks jsonb default null, new_remarks jsonb default null
)
returns void language sql security invoker set search_path = '' as $$
  select stock_security.save_depot_order_pickups(order_id,expected_version,pickup_changes,decisions,
    send_back,expected_remarks,new_remarks);
$$;

revoke all on function stock_security.keep_matching_pickup_points(),
  stock_security.save_depot_order_pickups(uuid,integer,jsonb,jsonb,boolean,jsonb,jsonb),
  public.save_depot_order_pickups(uuid,integer,jsonb,jsonb,boolean,jsonb,jsonb) from public,anon,authenticated;
grant execute on function stock_security.save_depot_order_pickups(uuid,integer,jsonb,jsonb,boolean,jsonb,jsonb),
  public.save_depot_order_pickups(uuid,integer,jsonb,jsonb,boolean,jsonb,jsonb) to authenticated;

notify pgrst,'reload schema';
commit;
