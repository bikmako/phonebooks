begin;

insert into phonebooks_team_private.permission_catalog(id,section,label,available) values
  ('finance.accounts.manage','Финансы','Создание, изменение и архивирование счетов',true),
  ('finance.transfer','Финансы','Переводы между счетами',true);

-- Use the same workspace lock and idempotency ledger as purchases and expenses.
create function phonebooks_team_private.finance_command(p_workspace uuid,p_actor uuid,p_request uuid,p_command jsonb)
returns jsonb language plpgsql set search_path='' as $$
declare
  actor uuid:=phonebooks_team_private.inventory_actor(p_workspace);
  kind text:=p_command->>'type';
  saved phonebooks_team_private.cloud_requests;
  account phonebooks_team_private.inventory_accounts;
  account_id text:=p_command->>'accountId';
  account_name text:=btrim(p_command->>'name');
  archived boolean;
  audit_kind text;
  before_values jsonb;
  from_id text:=p_command->>'fromAccountId';
  to_id text:=p_command->>'toAccountId';
  transfer_note text:=coalesce(btrim(p_command->>'note'),'');
  transfer_date date;
  amount bigint;
  operation_id text:='cloud:'||p_request;
  revision bigint;
  receipt jsonb;
begin
  if actor is distinct from p_actor then raise sqlstate 'PT403' using message='Account changed'; end if;
  if p_request is null or jsonb_typeof(p_command) is distinct from 'object' then
    raise sqlstate 'PT400' using message='Invalid financial command';
  end if;
  select cloud_revision+1 into revision from phonebooks_team_private.workspaces where id=p_workspace for update;
  perform phonebooks_team_private.require_permissions(p_workspace,actor,
    array['finance.cash.read',case when kind='transfer' then 'finance.transfer' else 'finance.accounts.manage' end]);
  select * into saved from phonebooks_team_private.cloud_requests
    where workspace_id=p_workspace and request_id=p_request;
  if found then
    if saved.actor_id=actor and saved.command=p_command then return saved.result; end if;
    raise sqlstate 'PT409' using message='Request conflicts';
  end if;

  if kind='transfer' then
    if p_command-array['type','fromAccountId','toAccountId','date','amountMinor','note']<>'{}'
      or jsonb_typeof(p_command->'fromAccountId') is distinct from 'string'
      or jsonb_typeof(p_command->'toAccountId') is distinct from 'string'
      or (p_command ? 'note' and jsonb_typeof(p_command->'note') is distinct from 'string')
      or length(transfer_note)>500 or from_id=to_id then
      raise sqlstate 'PT400' using message='Invalid account transfer';
    end if;
    amount:=phonebooks_team_private.cloud_integer(p_command->'amountMinor',1,10000000000);
    transfer_date:=current_date;
    if p_command ? 'date' then
      if coalesce(p_command->>'date','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
        raise sqlstate 'PT400' using message='Invalid transfer date';
      end if;
      transfer_date:=(p_command->>'date')::date;
      -- A browser can already be on the next calendar day in a different time zone.
      if transfer_date not between date '1900-01-01' and ((statement_timestamp() at time zone 'UTC')+interval '14 hours')::date then
        raise sqlstate 'PT400' using message='Invalid transfer date';
      end if;
    end if;
    select * into account from phonebooks_team_private.inventory_accounts
      where workspace_id=p_workspace and id=from_id and archived_at is null;
    if not found or not exists(
      select from phonebooks_team_private.inventory_accounts where workspace_id=p_workspace and id=to_id and archived_at is null
    ) then raise sqlstate 'PT409' using message='Transfer account unavailable'; end if;
    if account.opening_balance_minor+coalesce((
      select sum(posting.amount_minor) from phonebooks_team_private.inventory_postings posting
      where posting.workspace_id=p_workspace and posting.account_id=from_id
    ),0)<amount then raise sqlstate 'PT409' using message='Insufficient account balance'; end if;

    insert into phonebooks_team_private.inventory_operations(workspace_id,id,actor_id,request_id,request_payload,type,status,occurred_on,cloud_revision)
      values(p_workspace,operation_id,actor,p_request,p_command,'transfer','posted',transfer_date,revision);
    insert into phonebooks_team_private.inventory_postings(workspace_id,operation_id,account_id,amount_minor)
      values(p_workspace,operation_id,from_id,-amount),(p_workspace,operation_id,to_id,amount);
    update phonebooks_team_private.inventory_accounts set cloud_revision=revision,version=version+1
      where workspace_id=p_workspace and id in (from_id,to_id);
    receipt:=jsonb_build_object('operationId',operation_id,'revision',revision::text);
  else
    if kind='create_account' then
      if p_command-array['type','name']<>'{}' then raise sqlstate 'PT400' using message='Invalid account fields'; end if;
      account_id:='ac:'||p_request;
      audit_kind:='account.create';
    else
      select * into account from phonebooks_team_private.inventory_accounts where workspace_id=p_workspace and id=account_id;
      if not found or account.version is distinct from
        phonebooks_team_private.cloud_integer(p_command->'expectedVersion',1,2147483647) then
        raise sqlstate 'PT409' using message='Account changed';
      end if;
      before_values:=jsonb_build_object('name',account.name,'archived',account.archived_at is not null);
      audit_kind:='account.rename';
    end if;
    if kind in ('create_account','rename_account') then
      if (kind='rename_account' and p_command-array['type','accountId','expectedVersion','name']<>'{}')
        or jsonb_typeof(p_command->'name') is distinct from 'string' or length(account_name) not between 2 and 100 then
        raise sqlstate 'PT400' using message='Invalid account name';
      end if;
      -- Preserve legacy names already imported from Solo, even if they were not unique.
      if lower(account_name) is distinct from lower(btrim(account.name)) and exists(
        select from phonebooks_team_private.inventory_accounts existing
        where existing.workspace_id=p_workspace and existing.id<>account_id and lower(btrim(existing.name))=lower(account_name)
      ) then raise sqlstate 'PT409' using message='Account name already exists'; end if;
      if kind='create_account' then
        insert into phonebooks_team_private.inventory_accounts(workspace_id,id,name,cloud_revision)
          values(p_workspace,account_id,account_name,revision) returning * into account;
      else
        update phonebooks_team_private.inventory_accounts set name=account_name,cloud_revision=revision,version=version+1
          where workspace_id=p_workspace and id=account_id returning * into account;
      end if;
    else
      if p_command-array['type','accountId','expectedVersion','archived']<>'{}'
        or jsonb_typeof(p_command->'archived') is distinct from 'boolean' then
        raise sqlstate 'PT400' using message='Invalid account state';
      end if;
      archived:=(p_command->>'archived')::boolean;
      if archived=(account.archived_at is not null) then raise sqlstate 'PT409' using message='Account state changed'; end if;
      if archived and account.opening_balance_minor+coalesce((
        select sum(posting.amount_minor) from phonebooks_team_private.inventory_postings posting
        where posting.workspace_id=p_workspace and posting.account_id=account.id
      ),0)<>0 then raise sqlstate 'PT409' using message='Account balance must be zero'; end if;
      audit_kind:=case when archived then 'account.archive' else 'account.restore' end;
      update phonebooks_team_private.inventory_accounts
        set archived_at=case when archived then statement_timestamp() end,cloud_revision=revision,version=version+1
        where workspace_id=p_workspace and id=account_id returning * into account;
    end if;
    insert into phonebooks_team_private.team_audit(workspace_id,actor_id,target_id,kind,previous,current_values,financial)
      values(p_workspace,actor,account_id,audit_kind,before_values,
        jsonb_build_object('name',account.name,'archived',account.archived_at is not null),true);
    receipt:=jsonb_build_object('accountId',account_id,'revision',revision::text);
  end if;
  update phonebooks_team_private.workspaces set cloud_revision=revision where id=p_workspace;
  insert into phonebooks_team_private.cloud_requests values(p_workspace,p_request,actor,p_command,receipt);
  return receipt;
exception when unique_violation then raise sqlstate 'PT409' using message='Financial command conflicts';
  when invalid_text_representation or invalid_datetime_format or datetime_field_overflow or numeric_value_out_of_range then
    raise sqlstate 'PT400' using message='Invalid financial values';
end;
$$;
revoke all on function phonebooks_team_private.finance_command(uuid,uuid,uuid,jsonb) from public,anon,authenticated;

alter function public.phonebooks_team_cloud_command(uuid,uuid,uuid,jsonb) set schema phonebooks_team_private;
alter function phonebooks_team_private.phonebooks_team_cloud_command(uuid,uuid,uuid,jsonb) rename to inventory_command;
revoke all on function phonebooks_team_private.inventory_command(uuid,uuid,uuid,jsonb) from public,anon,authenticated;
create function public.phonebooks_team_cloud_command(p_workspace uuid,p_actor uuid,p_request uuid,p_command jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if p_command->>'type' in ('create_account','rename_account','set_account_archived','transfer') then
    return phonebooks_team_private.finance_command(p_workspace,p_actor,p_request,p_command);
  end if;
  return phonebooks_team_private.inventory_command(p_workspace,p_actor,p_request,p_command);
end;
$$;
revoke all on function public.phonebooks_team_cloud_command(uuid,uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.phonebooks_team_cloud_command(uuid,uuid,uuid,jsonb) to authenticated;

create or replace function phonebooks_team_private.team_audit_amount(payload jsonb,kind text) returns bigint
language sql immutable set search_path='' as $$
  select case when kind='stock_adjustment' then (payload->>'expenseMinor')::bigint
    when kind='transfer' then (payload->>'amountMinor')::bigint
    when kind in ('purchase','repair','expense','sale','deposit','withdrawal')
      then coalesce(abs((payload->'postings'->0->>'amountMinor')::bigint),0)
    else null end;
$$;

-- Add optimistic concurrency only to accounts that the caller may manage.
create or replace function public.phonebooks_team_cloud_page(p_workspace uuid,p_actor uuid,p_position jsonb)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  page jsonb:=phonebooks_team_private.cloud_page_before_sheet_revert(p_workspace,p_actor,p_position);
  accounts jsonb;
begin
  if not ((page->'permissions') ?& array['finance.cash.read','finance.accounts.manage'])
    or jsonb_array_length(page->'accounts')=0 then return page; end if;
  select jsonb_agg(entry.value||jsonb_build_object('version',account.version) order by entry.position)
    into accounts
    from jsonb_array_elements(page->'accounts') with ordinality entry(value,position)
    join phonebooks_team_private.inventory_accounts account on account.workspace_id=p_workspace and account.id=entry.value->>'id';
  return jsonb_set(page,'{accounts}',accounts);
end;
$$;

create or replace function public.phonebooks_team_search_history(
  p_workspace uuid,p_actor uuid,p_product text,p_kind text,p_from date,p_to date,p_offset integer,p_query text
) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  actor uuid := phonebooks_team_private.inventory_actor(p_workspace);
  rights text[] := phonebooks_team_private.team_permissions(p_workspace,actor);
  stock boolean := 'stock.read'=any(rights);
  cash boolean := 'finance.cash.read'=any(rights);
  prices boolean := 'stock.purchase_price.read'=any(rights);
  repair_cost boolean := 'repair.cost.read'=any(rights);
  revenue boolean := 'finance.revenue.read'=any(rights);
  profit boolean := array['finance.revenue.read','finance.profit.read','stock.purchase_price.read','stock.cost.read','repair.cost.read'] <@ rights;
  result jsonb;
begin
  if actor is distinct from p_actor then raise sqlstate 'PT403' using message='Account changed'; end if;
  perform phonebooks_team_private.require_permissions(p_workspace,actor,array['finance.history.read']);
  if p_product is not null and not stock then raise sqlstate 'PT403' using message='Required permission denied'; end if;
  if coalesce(p_offset,-1) not between 0 and 1000000 or p_from > p_to
    or length(p_query)>120 or p_kind is not null and p_kind not in ('sale','repair','cash','transfer') then
    raise sqlstate 'PT400' using message='Invalid history filters';
  end if;
  if p_kind in ('cash','transfer') and not cash then raise sqlstate 'PT403' using message='Required permission denied'; end if;

  with page as materialized (
    select op.* from phonebooks_team_private.inventory_operations op
    where op.workspace_id=p_workspace
      and (p_kind is null or p_kind='sale' and op.type in ('sale','customer_return')
        or p_kind='repair' and op.type in ('repair','repair_start')
        or p_kind='transfer' and op.type='transfer'
        or p_kind='cash' and exists(select from phonebooks_team_private.inventory_postings posting
          where posting.workspace_id=p_workspace and posting.operation_id=op.id))
      and (p_from is null or op.occurred_on>=p_from) and (p_to is null or op.occurred_on<=p_to)
      and (nullif(btrim(p_query),'') is null
        or strpos(lower(op.id || ' ' || op.occurred_on::text || ' ' || op.type), lower(btrim(p_query)))>0
        or stock and exists(select from phonebooks_team_private.inventory_operation_lines search_line
          join phonebooks_team_private.inventory_products search_product on search_product.workspace_id=p_workspace and search_product.id=search_line.product_id
          where search_line.workspace_id=p_workspace and search_line.operation_id=op.id
            and strpos(lower(search_product.name || ' ' || search_product.attributes::text), lower(btrim(p_query)))>0))
      and (p_product is null or exists(select from phonebooks_team_private.inventory_operation_lines line
        where line.workspace_id=p_workspace and line.product_id=p_product and line.operation_id=op.id))
    order by op.occurred_on desc,op.cloud_revision desc,op.recorded_at desc,op.id desc
    limit 51 offset p_offset
  )
  select jsonb_build_object('more',(select count(*)>50 from page),'items',coalesce((
    select jsonb_agg(jsonb_build_object('id',op.id,'type',op.type,'status',op.status,'date',op.occurred_on,
      'actorId',case when not op.historical then op.actor_id end)
      || case when cash and op.type='transfer' and nullif(op.request_payload->>'note','') is not null
        then jsonb_build_object('note',op.request_payload->>'note') else '{}' end
      || case when stock then jsonb_build_object('products',(
        select coalesce(jsonb_agg(jsonb_build_object('name',product.name,'quantity',line.quantity) order by line.position),'[]')
        from phonebooks_team_private.inventory_operation_lines line
        join phonebooks_team_private.inventory_products product on product.workspace_id=p_workspace and product.id=line.product_id
        where line.workspace_id=p_workspace and line.operation_id=op.id
      )) else '{}' end
      || case when (op.type in ('purchase','supplier_return') and prices)
          or (op.type='repair' and repair_cost)
          or (op.type in ('sale','customer_return') and revenue)
          or (op.type in ('expense','transfer','deposit','withdrawal') and cash)
        then jsonb_build_object('postings',(
          select coalesce(jsonb_agg(jsonb_build_object('amountMinor',posting.amount_minor::text)
            || case when cash then jsonb_build_object('account',account.name) else '{}' end order by case when op.type='transfer' then sign(posting.amount_minor) end,account.id),'[]')
          from phonebooks_team_private.inventory_postings posting
          join phonebooks_team_private.inventory_accounts account on account.workspace_id=p_workspace and account.id=posting.account_id
          where posting.workspace_id=p_workspace and posting.operation_id=op.id
        )) else '{}' end
      || case when profit and op.type in ('sale','customer_return') then jsonb_build_object('profitMinor',(op.revenue_minor-op.cost_minor)::text)
        else '{}' end order by op.occurred_on desc,op.cloud_revision desc,op.recorded_at desc,op.id desc)
    from (select * from page order by occurred_on desc,cloud_revision desc,recorded_at desc,id desc limit 50) op
  ),'[]')) into result;
  if p_kind='cash' and prices and repair_cost and revenue then
    select result || jsonb_build_object('flow',jsonb_build_object(
      'inMinor',coalesce(sum(posting.amount_minor) filter(where posting.amount_minor>0),0)::text,
      'outMinor',coalesce(-sum(posting.amount_minor) filter(where posting.amount_minor<0),0)::text,
      'netMinor',coalesce(sum(posting.amount_minor),0)::text))
      into result
      from phonebooks_team_private.inventory_postings posting
      join phonebooks_team_private.inventory_operations op
        on op.workspace_id=posting.workspace_id and op.id=posting.operation_id
      where op.workspace_id=p_workspace and op.status='posted' and op.type<>'transfer'
        and (p_from is null or op.occurred_on>=p_from) and (p_to is null or op.occurred_on<=p_to);
  end if;
  return result;
end;
$$;

create or replace function public.phonebooks_team_operation_history(
  p_workspace uuid,p_actor uuid,p_product text,p_kind text,p_from date,p_to date,p_offset integer
) returns jsonb language sql stable security definer set search_path='' as $$
  select public.phonebooks_team_search_history(p_workspace,p_actor,p_product,p_kind,p_from,p_to,p_offset,null);
$$;

commit;
