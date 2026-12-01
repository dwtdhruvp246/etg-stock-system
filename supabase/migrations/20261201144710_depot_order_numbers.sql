begin;

-- Supervisor accounts can share a depot. Keep its number and counter independent
-- of accounts so removing or replacing a supervisor never restarts the series.
create function stock_security.depot_name_key(depot_name text)
returns text language sql immutable strict set search_path = ''
as $$
  select regexp_replace(lower(btrim(regexp_replace(depot_name, '[[:space:]]+', ' ', 'g'))), ' depot$', '');
$$;

create table stock_security.numbered_depots (
  depot_number integer primary key check (depot_number > 0),
  depot text not null check (length(btrim(depot)) between 1 and 120),
  last_sequence bigint not null default 0 check (last_sequence >= 0)
);
create unique index numbered_depots_name on stock_security.numbered_depots (stock_security.depot_name_key(depot));
alter table stock_security.numbered_depots enable row level security;
revoke all on stock_security.numbered_depots from public, anon, authenticated;

insert into stock_security.numbered_depots (depot_number, depot)
values (1, 'Willowvale Depot'), (2, 'Msasa Depot'), (3, 'Chinhoyi');

alter table public.depot_supervisors
  add column depot_number integer references stock_security.numbered_depots(depot_number);
update public.depot_supervisors s set depot_number = d.depot_number
  from stock_security.numbered_depots d
  where stock_security.depot_name_key(s.depot) = stock_security.depot_name_key(d.depot);

-- The existing Auth + Table Editor setup still provisions the account. Register
-- a new name/number once, or reuse the number already registered for this depot.
create function stock_security.configure_supervisor_depot()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  registered stock_security.numbered_depots%rowtype;
begin
  if length(coalesce(stock_security.depot_name_key(new.depot), '')) = 0 then
    raise exception 'Enter a depot name' using errcode='23514';
  end if;
  if new.depot_number is not null then
    if new.depot_number < 1 then
      raise exception 'Enter a positive depot number' using errcode='23514';
    end if;
    insert into stock_security.numbered_depots(depot_number, depot)
      values (new.depot_number, btrim(new.depot)) on conflict do nothing;
  end if;
  select * into registered from stock_security.numbered_depots d
    where stock_security.depot_name_key(d.depot) = stock_security.depot_name_key(new.depot);
  if not found then
    if new.depot_number is null then
      raise exception 'Enter a depot number for this depot' using errcode='23514';
    end if;
    raise exception 'This depot number is already assigned to another depot' using errcode='23514';
  end if;
  if new.depot_number is not null and new.depot_number <> registered.depot_number then
    raise exception 'This depot already has a different number' using errcode='23514';
  end if;
  new.depot := registered.depot;
  new.depot_number := registered.depot_number;
  return new;
end;
$$;
create trigger configure_supervisor_depot before insert or update of depot, depot_number
  on public.depot_supervisors for each row execute function stock_security.configure_supervisor_depot();

-- Existing orders keep their issued global number. New orders also have a
-- unique reference within their depot, allocated only for an actual insertion.
alter table public.depot_orders
  add column depot_number integer references stock_security.numbered_depots(depot_number),
  add column depot_sequence bigint,
  add constraint depot_order_reference_complete check (
    (depot_number is null and depot_sequence is null)
    or (depot_number is not null and depot_sequence is not null and depot_sequence > 0)
  ),
  add constraint depot_order_reference_unique unique (depot_number, depot_sequence);

create function stock_security.number_depot_order()
returns trigger language plpgsql security invoker set search_path = ''
as $$
declare
  assigned stock_security.numbered_depots%rowtype;
begin
  -- Updating the depot's own counter serializes simultaneous submissions. An
  -- AFTER INSERT trigger never runs for an ON CONFLICT DO NOTHING request retry.
  update stock_security.numbered_depots d set last_sequence = d.last_sequence + 1
    where stock_security.depot_name_key(d.depot) = stock_security.depot_name_key(new.depot)
    returning d.* into assigned;
  if not found then
    raise exception 'Assign a depot number before placing an order' using errcode='23514';
  end if;
  update public.depot_orders set depot = assigned.depot, depot_number = assigned.depot_number,
    depot_sequence = assigned.last_sequence where id = new.id;
  return null;
end;
$$;
create trigger number_depot_order after insert on public.depot_orders
  for each row execute function stock_security.number_depot_order();

create function stock_security.keep_depot_order_reference()
returns trigger language plpgsql security invoker set search_path = ''
as $$
begin
  if old.depot_number is not null then
    if stock_security.depot_name_key(new.depot) is distinct from stock_security.depot_name_key(old.depot)
      or (new.depot_number, new.depot_sequence) is distinct from (old.depot_number, old.depot_sequence) then
      raise exception 'The depot and number of a numbered order cannot be changed' using errcode='23514';
    end if;
    new.depot := old.depot;
  end if;
  return new;
end;
$$;
create trigger keep_depot_order_reference before update of depot, depot_number, depot_sequence on public.depot_orders
  for each row execute function stock_security.keep_depot_order_reference();

create function stock_security.get_depot_directory()
returns table(depot text, depot_number integer)
language sql stable security definer set search_path = ''
as $$
  select d.depot, d.depot_number from stock_security.numbered_depots d
  where (select stock_security.has_live_session()) and (select stock_security.workspace_role()) = 'full_access'
  order by d.depot_number;
$$;
create function public.get_depot_directory()
returns table(depot text, depot_number integer)
language sql stable security invoker set search_path = ''
as $$ select * from stock_security.get_depot_directory(); $$;

revoke all on function stock_security.depot_name_key(text), stock_security.configure_supervisor_depot(),
  stock_security.number_depot_order(), stock_security.keep_depot_order_reference(),
  stock_security.get_depot_directory(), public.get_depot_directory() from public, anon, authenticated;
grant execute on function stock_security.get_depot_directory(), public.get_depot_directory() to authenticated;

notify pgrst, 'reload schema';
commit;
