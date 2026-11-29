begin;

-- The feed's covering key has the same leading columns as the earlier revision indexes.
-- Keep one of the three identical product-history indexes and the full date/export key.
drop index phonebooks_team_private.cloud_products_feed,
  phonebooks_team_private.cloud_accounts_feed, phonebooks_team_private.cloud_operations_feed,
  phonebooks_team_private.inventory_operation_lines_by_product,
  phonebooks_team_private.operation_lines_analytics_product,
  phonebooks_team_private.inventory_operations_scope_date;

create index inventory_products_by_category
  on phonebooks_team_private.inventory_products(workspace_id,category_id);
create index inventory_products_sheet_imei
  on phonebooks_team_private.inventory_products(workspace_id,(attributes->>'imei'))
  where attributes->>'imei' is not null;
create index stock_reservations_by_product
  on phonebooks_team_private.stock_reservations(workspace_id,product_id);
create index sheet_batches_by_reverted_revision
  on phonebooks_team_private.sheet_batches(workspace_id,reverted_revision desc) where reverted_revision is not null;

-- Lock each category once on insert, including when a single category receives thousands of cards.
-- The foreign key verifies that the category exists. Updates retain the row validation trigger.
create function phonebooks_team_private.validate_inserted_inventory_products() returns trigger
language plpgsql set search_path='' as $$
begin
  perform category.id
  from (select distinct workspace_id,category_id from inserted_products) keys
  join phonebooks_team_private.inventory_categories category
    on category.workspace_id=keys.workspace_id and category.id=keys.category_id
  order by category.workspace_id,category.id
  for share of category;

  if exists (
    select from inserted_products product
    join phonebooks_team_private.inventory_categories category
      on category.workspace_id=product.workspace_id and category.id=product.category_id
    where product.attributes<>'{}' and not phonebooks_team_private.inventory_attributes_match(category.attributes,product.attributes)
  ) then raise sqlstate '23514' using message='Product attributes do not match category'; end if;
  return null;
end;
$$;
revoke all on function phonebooks_team_private.validate_inserted_inventory_products() from public,anon,authenticated;
drop trigger validate_inventory_product on phonebooks_team_private.inventory_products;
create trigger validate_inventory_product before update of category_id,attributes on phonebooks_team_private.inventory_products
  for each row execute function phonebooks_team_private.validate_inventory_product();
create trigger validate_inserted_inventory_products after insert on phonebooks_team_private.inventory_products
  referencing new table as inserted_products for each statement execute function phonebooks_team_private.validate_inserted_inventory_products();

-- All operational postings and audit facts stay at their original granularity.
-- Write the same operation audit rows in one statement, including for non-spreadsheet writes.
create function phonebooks_team_private.log_inventory_operations() returns trigger
language plpgsql set search_path='' as $$
declare actor uuid:=auth.uid();
begin
  if actor is not null then
    insert into phonebooks_team_private.team_audit(workspace_id,actor_id,target_id,kind,current_values,financial,amount_minor)
    select op.workspace_id,actor,op.id,op.type,
      jsonb_build_object('status',op.status,'productId',op.request_payload->'lines'->0->>'productId'),true,
      phonebooks_team_private.team_audit_amount(op.request_payload,op.type)
    from inserted_operations op where not op.historical;
  end if;
  return null;
end;
$$;
revoke all on function phonebooks_team_private.log_inventory_operations() from public,anon,authenticated;
drop trigger audit_inventory_operation on phonebooks_team_private.inventory_operations;
create trigger audit_inventory_operation after insert on phonebooks_team_private.inventory_operations
  referencing new table as inserted_operations for each statement execute function phonebooks_team_private.log_inventory_operations();

create or replace function public.phonebooks_team_sheet_check(p_workspace uuid,p_actor uuid,p_expected text,p_plan jsonb)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  actor uuid:=phonebooks_team_private.inventory_actor(p_workspace);
  duplicates jsonb;
begin
  if actor is distinct from p_actor then raise sqlstate 'PT403' using message='Account changed'; end if;
  perform phonebooks_team_private.require_permissions(p_workspace,actor,array['data.import']);
  if octet_length(p_plan::text)>8388608 or jsonb_typeof(p_plan->'rows') is distinct from 'array' or
    jsonb_typeof(p_plan->'products') is distinct from 'array' or jsonb_typeof(p_plan->'categories') is distinct from 'array' or
    jsonb_array_length(p_plan->'rows')>10000 then raise sqlstate 'PT400' using message='Invalid spreadsheet'; end if;
  perform phonebooks_team_private.require_permissions(p_workspace,actor,phonebooks_team_private.sheet_import_permissions(p_plan));
  if p_expected is distinct from (select cloud_revision::text from phonebooks_team_private.workspaces where id=p_workspace) then
    raise sqlstate 'PT409' using message='Workspace changed. Review the import again.'; end if;
  with incoming as materialized (
    select row->>'sourceRow' source_row, phonebooks_team_private.sheet_row_digest(row) digest
    from jsonb_array_elements(p_plan->'rows') row
  )
  select coalesce(jsonb_agg(incoming.source_row::integer order by incoming.source_row::integer),'[]') into duplicates
  from incoming join phonebooks_team_private.sheet_entries entry
    on entry.workspace_id=p_workspace and entry.digest=incoming.digest;
  return jsonb_build_object('duplicates',duplicates);
exception when invalid_text_representation or numeric_value_out_of_range then raise sqlstate 'PT400' using message='Invalid spreadsheet';
end;
$$;

-- A new batch is invisible to table statistics during the transaction. Prefer set
-- joins and indexed foreign-key lookups for this bulk RPC.
create or replace function public.phonebooks_team_sheet_import(p_workspace uuid,p_actor uuid,p_request uuid,p_expected text,p_plan jsonb)
returns jsonb language plpgsql security definer
set search_path='' set enable_nestloop=off set enable_seqscan=off set jit=off as $$
declare
  actor uuid:=phonebooks_team_private.session_user();
  revision bigint;
  digest bytea;
  saved phonebooks_team_private.sheet_batches;
  result jsonb;
  categories text[];
  products text[];
  rights text[];
  failure_row integer;
  row_count integer;
  stock_totals jsonb;
  product_tracking jsonb;
  fresh_products jsonb;
begin
  if actor is distinct from p_actor then raise sqlstate 'PT403' using message='Account changed'; end if;
  perform phonebooks_team_private.lock_team_workspace(p_workspace);
  perform phonebooks_team_private.require_permissions(p_workspace,actor,array['data.import']);
  if p_request is null or jsonb_typeof(p_plan) is distinct from 'object' or
    jsonb_typeof(p_plan->'rows') is distinct from 'array' or jsonb_typeof(p_plan->'products') is distinct from 'array' or
    jsonb_typeof(p_plan->'categories') is distinct from 'array' or octet_length(p_plan::text)>8388608
    or (p_plan-array['rows','products','categories'])<>'{}' then raise sqlstate 'PT400' using message='Invalid spreadsheet'; end if;
  row_count:=jsonb_array_length(p_plan->'rows');
  if row_count not between 1 and 10000 or jsonb_array_length(p_plan->'products')>row_count or jsonb_array_length(p_plan->'categories')>row_count then
    raise sqlstate 'PT400' using message='Invalid spreadsheet row count'; end if;

  rights:=phonebooks_team_private.sheet_import_permissions(p_plan);
  perform phonebooks_team_private.require_permissions(p_workspace,actor,rights);
  digest:=sha256(convert_to(p_plan::text,'UTF8'));
  select * into saved from phonebooks_team_private.sheet_batches batch where batch.workspace_id=p_workspace and batch.id=p_request;
  if found then
    if saved.actor_id=actor and saved.digest=digest and saved.reverted_revision is null then return saved.result||'{"replayed":true}'; end if;
    raise sqlstate 'PT409' using message='Import receipt conflicts or was reverted';
  end if;
  select cloud_revision into revision from phonebooks_team_private.workspaces where id=p_workspace;
  if p_expected is distinct from revision::text then raise sqlstate 'PT409' using message='Workspace changed. Review the import again.'; end if;
  revision:=revision+1;

  select min(coalesce((row->>'sourceRow')::integer,0)) into failure_row from jsonb_array_elements(p_plan->'rows') row
  where jsonb_typeof(row) is distinct from 'object' or
    row-array['type','name','date','productId','quantity','amountMinor','costMinor','accountId','external','sourceRow','fingerprint']<>'{}'
    or coalesce(row->>'type','') not in ('opening','purchase','historical_sale','historical_expense','expense')
    or coalesce(char_length(btrim(row->>'name')),0) not between 1 and 100
    or coalesce(row->>'date','') !~ '^\d{4}-\d{2}-\d{2}$' or (row->>'date')::date not between date '1900-01-01' and current_date
    or jsonb_typeof(row->'quantity') is distinct from 'number' or coalesce(row->>'quantity','') !~ '^\d+$'
    or (row->>'quantity')::integer not between case when row->>'type' in ('expense','historical_expense') then 0 else 1 end and
      case when row->>'type' in ('expense','historical_expense') then 0 else 100000 end
    or jsonb_typeof(row->'amountMinor') is distinct from 'number' or coalesce(row->>'amountMinor','') !~ '^\d+$'
    or (row->>'amountMinor')::bigint not between 0 and 9000000000000
    or (row->>'type' in ('expense','historical_expense') and (row->>'amountMinor')::bigint=0)
    or jsonb_typeof(row->'costMinor') is distinct from 'number' or coalesce(row->>'costMinor','') !~ '^\d+$'
    or (row->>'costMinor')::bigint not between 0 and case when row->>'type'='historical_sale' then 9000000000000 else 0 end
    or coalesce(char_length(row->>'external'),0)>100
    or ((row->>'type' in ('purchase','expense')) is distinct from (row->>'accountId' is not null))
    or ((row->>'type' in ('purchase','opening','historical_sale')) is distinct from (row->>'productId' is not null));
  if failure_row is not null then raise sqlstate 'PT400' using message='Строка '||failure_row||': неверные поля операции.'; end if;

  if exists (
    select from jsonb_array_elements(p_plan->'categories') category
    where jsonb_typeof(category) is distinct from 'object' or category-array['id','name','attributes']<>'{}'
      or coalesce(category->>'id','') !~ '^sheet_[a-f0-9]{64}$' or coalesce(char_length(btrim(category->>'name')),0) not between 1 and 100
      or jsonb_typeof(category->'attributes') is distinct from 'array' or jsonb_array_length(category->'attributes')>80
  ) or exists (
    select from jsonb_array_elements(p_plan->'products') product
    where jsonb_typeof(product) is distinct from 'object' or product-array['id','name','categoryId','tracking','attributes']<>'{}'
      or coalesce(product->>'id','') !~ '^product:sheet_[a-f0-9]{64}$'
      or coalesce(char_length(btrim(product->>'name')),0) not between 1 and 100
      or coalesce(product->>'tracking','') not in ('unit','quantity')
      or jsonb_typeof(product->'attributes') is distinct from 'object' or coalesce(product->>'categoryId','')=''
      or (product->'attributes' ? 'imei' and (not coalesce(phonebooks_team_private.sheet_imei_valid(product->'attributes'->>'imei'),false) or product->>'tracking'<>'unit'))
  ) then raise sqlstate 'PT400' using message='Invalid spreadsheet products or categories'; end if;
  if exists (
    with incoming as (
      select product->>'id' id,count(*) entries
      from jsonb_array_elements(p_plan->'products') product group by 1
    ), referenced as (
      select distinct row->>'productId' id
      from jsonb_array_elements(p_plan->'rows') row where row->>'productId' is not null
    )
    select from incoming full join referenced using (id)
    where incoming.id is null or referenced.id is null or entries<>1
  ) then raise sqlstate 'PT400' using message='Spreadsheet product reference is missing or duplicated'; end if;

  select coalesce(jsonb_object_agg(product->>'id',product->>'tracking'),'{}') into product_tracking
  from jsonb_array_elements(p_plan->'products') product;

  if exists (
    select from jsonb_array_elements(p_plan->'products') product
    join phonebooks_team_private.inventory_products before on before.workspace_id=p_workspace and before.id=product->>'id'
    where before.archived_at is not null or before.name<>product->>'name' or before.tracking<>product->>'tracking'
      or before.category_id<>product->>'categoryId' or not (before.attributes @> (product->'attributes'))
  ) or exists (
    select from jsonb_array_elements(p_plan->'products') product
    join phonebooks_team_private.inventory_products before on before.workspace_id=p_workspace
      and before.attributes->>'imei'=product->'attributes'->>'imei' and before.id<>product->>'id'
  ) or exists (
    select product->'attributes'->>'imei' from jsonb_array_elements(p_plan->'products') product
    where product->'attributes' ? 'imei' group by 1 having count(*)>1
  ) then raise sqlstate 'PT409' using message='Найдена конфликтующая карточка товара или повторный IMEI.'; end if;
  if exists (
    select from jsonb_array_elements(p_plan->'categories') category
    join phonebooks_team_private.inventory_categories before on before.workspace_id=p_workspace and before.id=category->>'id'
    where before.name<>category->>'name' or not (before.attributes @> (category->'attributes'))
  ) then raise sqlstate 'PT409' using message='Найдена категория с другой схемой характеристик.'; end if;

  select coalesce(jsonb_agg(to_jsonb(totals)),'[]') into stock_totals
  from (
    select row->>'productId' id,sum((row->>'quantity')::integer) units
    from jsonb_array_elements(p_plan->'rows') row
    where row->>'type' in ('opening','purchase') group by 1
  ) totals;
  if exists (
    select from jsonb_to_recordset(stock_totals) as totals(id text,units bigint)
    left join phonebooks_team_private.inventory_products product on product.workspace_id=p_workspace and product.id=totals.id
    where coalesce(product.quantity,0)+totals.units>2147483647 or
      (product_tracking->>totals.id='unit' and (totals.units<>1 or coalesce(product.quantity,0)<>0 or exists (
        select from phonebooks_team_private.inventory_operation_lines line
        where line.workspace_id=p_workspace and line.product_id=totals.id and line.stock_delta<>0
      )))
  ) then raise sqlstate 'PT409' using message='Импорт превышает допустимый остаток или повторяет поштучную закупку.'; end if;

  -- Record IDs produced by the insert itself for guarded undo. Avoid a per-row search of the ID array.
  with inserted as (
    insert into phonebooks_team_private.inventory_categories(workspace_id,id,name,attributes,cloud_revision)
    select p_workspace,category->>'id',category->>'name',category->'attributes',revision
    from jsonb_array_elements(p_plan->'categories') category
    where not exists (
      select from phonebooks_team_private.inventory_categories existing
      where existing.workspace_id=p_workspace and existing.id=category->>'id'
    )
    returning id
  )
  select coalesce(array_agg(id),'{}') into categories from inserted;

  with inserted as (
    insert into phonebooks_team_private.inventory_products(workspace_id,id,category_id,name,tracking,attributes,quantity,version,cloud_revision)
    select p_workspace,product->>'id',product->>'categoryId',product->>'name',product->>'tracking',product->'attributes',
      coalesce(totals.units,0)::integer,case when totals.id is null then 1 else 2 end,revision
    from jsonb_array_elements(p_plan->'products') product
    left join jsonb_to_recordset(stock_totals) as totals(id text,units bigint) on totals.id=product->>'id'
    where not exists (
      select from phonebooks_team_private.inventory_products existing
      where existing.workspace_id=p_workspace and existing.id=product->>'id'
    )
    returning id
  )
  select coalesce(array_agg(id),'{}'),coalesce(jsonb_object_agg(id,true),'{}')
    into products,fresh_products from inserted;

  select min((row->>'sourceRow')::integer) into failure_row from jsonb_array_elements(p_plan->'rows') row
  left join phonebooks_team_private.inventory_products product on product.workspace_id=p_workspace and product.id=row->>'productId'
  where row->>'productId' is not null and (product.id is null or product.archived_at is not null or
    (product.tracking='unit' and (row->>'quantity')::integer<>1) or
    (row->>'type' in ('opening','purchase') and (product.in_repair or product.name<>row->>'name')));
  if failure_row is not null then raise sqlstate 'PT409' using message='Строка '||failure_row||': карточка или остаток изменились.'; end if;

  if exists (
    select from (select row->>'accountId' id,sum((row->>'amountMinor')::bigint) amount
      from jsonb_array_elements(p_plan->'rows') row where row->>'accountId' is not null group by 1) totals
    left join phonebooks_team_private.inventory_accounts account on account.workspace_id=p_workspace and account.id=totals.id
    left join lateral (
      select sum(posting.amount_minor) delta_minor from phonebooks_team_private.inventory_postings posting
      where posting.workspace_id=p_workspace and posting.account_id=totals.id
    ) move on true
    where account.id is null or account.archived_at is not null or account.opening_balance_minor+coalesce(move.delta_minor,0)<totals.amount
  ) then raise sqlstate 'PT409' using message='Счёт недоступен или средств для импорта недостаточно.'; end if;

  result:=jsonb_build_object('id',p_request,'revision',revision::text,'rows',row_count,'replayed',false);
  insert into phonebooks_team_private.sheet_batches(workspace_id,id,actor_id,digest,result,revision,new_products,new_categories,permissions)
    values(p_workspace,p_request,actor,digest,result,revision,products,categories,rights);
  insert into phonebooks_team_private.sheet_entries(workspace_id,batch_id,operation_id,request_id,digest,document)
    select p_workspace,p_request,'sheet:'||p_request||':'||position,gen_random_uuid(),
      phonebooks_team_private.sheet_row_digest(row),row
    from jsonb_array_elements(p_plan->'rows') with ordinality rows(row,position);

  insert into phonebooks_team_private.inventory_operations(workspace_id,id,actor_id,request_id,request_payload,type,status,
    occurred_on,group_id,revenue_minor,cost_minor,expense_minor,cloud_revision,historical)
  select p_workspace,operation_id,actor,request_id,
    jsonb_build_object('sheetType',document->>'type','name',document->>'name','external',document->>'external',
      'lines',jsonb_build_array(jsonb_build_object('productId',document->>'productId')),
      'postings',case when document->>'accountId' is not null then jsonb_build_array(jsonb_build_object('amountMinor',-(document->>'amountMinor')::bigint)) else '[]'::jsonb end),
    case document->>'type' when 'opening' then 'stock_adjustment' when 'historical_sale' then 'sale'
      when 'historical_expense' then 'expense' else document->>'type' end,
    'posted',(document->>'date')::date,
    case when document->>'type'='historical_sale' and coalesce(btrim(document->>'external'),'')<>'' then
      'sheet:receipt:'||lower(btrim(document->>'external')) end,
    case when document->>'type'='historical_sale' then (document->>'amountMinor')::bigint else 0 end,
    (document->>'costMinor')::bigint,case when document->>'type' in ('expense','historical_expense') then (document->>'amountMinor')::bigint else 0 end,
    revision,document->>'type' not in ('purchase','expense')
  from phonebooks_team_private.sheet_entries where workspace_id=p_workspace and batch_id=p_request;

  insert into phonebooks_team_private.inventory_operation_lines(workspace_id,operation_id,position,product_id,tracking,quantity,stock_delta)
    select p_workspace,entry.operation_id,1,entry.document->>'productId',
      product_tracking->>(entry.document->>'productId'),(entry.document->>'quantity')::integer,
      case when entry.document->>'type' in ('opening','purchase') then (entry.document->>'quantity')::integer else 0 end
    from phonebooks_team_private.sheet_entries entry
    where entry.workspace_id=p_workspace and entry.batch_id=p_request and entry.document->>'productId' is not null;
  insert into phonebooks_team_private.stock_lots(workspace_id,product_id,id,acquired_revision,quantity,cost_minor,origin_purchase)
    select p_workspace,document->>'productId',operation_id,revision,(document->>'quantity')::integer,(document->>'amountMinor')::bigint,
      case when document->>'type'='purchase' then operation_id end
    from phonebooks_team_private.sheet_entries
    where workspace_id=p_workspace and batch_id=p_request and document->>'type' in ('opening','purchase');
  update phonebooks_team_private.inventory_products product
    set quantity=(product.quantity+totals.units)::integer,version=version+1,cloud_revision=revision
    from jsonb_to_recordset(stock_totals) as totals(id text,units bigint)
    where product.workspace_id=p_workspace and product.id=totals.id
      and not (fresh_products ? totals.id);
  insert into phonebooks_team_private.inventory_postings(workspace_id,operation_id,account_id,amount_minor)
    select p_workspace,operation_id,document->>'accountId',-(document->>'amountMinor')::bigint
    from phonebooks_team_private.sheet_entries where workspace_id=p_workspace and batch_id=p_request
      and document->>'accountId' is not null and (document->>'amountMinor')::bigint>0;
  update phonebooks_team_private.inventory_accounts account set cloud_revision=revision,version=version+1
    where account.workspace_id=p_workspace and exists (
      select from phonebooks_team_private.sheet_entries entry where entry.workspace_id=p_workspace and entry.batch_id=p_request
        and entry.document->>'accountId'=account.id);
  update phonebooks_team_private.workspaces set cloud_revision=revision where id=p_workspace;
  insert into phonebooks_team_private.team_audit(workspace_id,actor_id,target_id,kind,current_values,owner_details)
    values(p_workspace,actor,p_request::text,'sheet.import',jsonb_build_object('rows',row_count),true);
  return result;
exception when unique_violation then raise sqlstate 'PT409' using message='В таблице есть повторная операция или карточка.';
  when check_violation or not_null_violation or foreign_key_violation or invalid_text_representation or numeric_value_out_of_range
    or invalid_datetime_format or datetime_field_overflow then raise sqlstate 'PT400' using message='Недопустимые данные таблицы.';
end;
$$;

create or replace function public.phonebooks_team_sheet_revert(p_workspace uuid,p_actor uuid,p_request uuid)
returns jsonb language plpgsql security definer set search_path='' set enable_nestloop=off set jit=off as $$
declare
  actor uuid:=phonebooks_team_private.session_user();
  batch phonebooks_team_private.sheet_batches;
  new_revision bigint;
  fresh_products jsonb;
begin
  if actor is distinct from p_actor then raise sqlstate 'PT403' using message='Account changed'; end if;
  perform phonebooks_team_private.lock_team_workspace(p_workspace);
  perform phonebooks_team_private.require_permissions(p_workspace,actor,array['data.import']);
  select * into batch from phonebooks_team_private.sheet_batches where workspace_id=p_workspace and id=p_request;
  if not found or (batch.actor_id<>actor and not exists(select from phonebooks_team_private.memberships
      where workspace_id=p_workspace and user_id=actor and role='owner' and revoked_at is null)) then
    raise sqlstate 'PT404' using message='Import not found'; end if;
  perform phonebooks_team_private.require_permissions(p_workspace,actor,batch.permissions);
  if batch.reverted_revision is not null then return jsonb_build_object('revision',batch.reverted_revision::text,'replayed',true); end if;
  select cloud_revision into new_revision from phonebooks_team_private.workspaces where id=p_workspace;
  if new_revision<>batch.revision then raise sqlstate 'PT409' using message='После импорта данные изменились. Автоматическое восстановление остановлено.'; end if;
  new_revision:=new_revision+1;
  select coalesce(jsonb_object_agg(id,true),'{}') into fresh_products from unnest(batch.new_products) ids(id);
  delete from phonebooks_team_private.inventory_postings posting using phonebooks_team_private.sheet_entries entry
    where entry.workspace_id=p_workspace and entry.batch_id=p_request and posting.workspace_id=p_workspace and posting.operation_id=entry.operation_id;
  delete from phonebooks_team_private.inventory_operation_lines line using phonebooks_team_private.sheet_entries entry
    where entry.workspace_id=p_workspace and entry.batch_id=p_request and line.workspace_id=p_workspace and line.operation_id=entry.operation_id;
  delete from phonebooks_team_private.stock_lots lot using phonebooks_team_private.sheet_entries entry
    where entry.workspace_id=p_workspace and entry.batch_id=p_request and lot.workspace_id=p_workspace and lot.product_id=entry.document->>'productId' and lot.id=entry.operation_id;
  delete from phonebooks_team_private.inventory_operations op using phonebooks_team_private.sheet_entries entry
    where entry.workspace_id=p_workspace and entry.batch_id=p_request and op.workspace_id=p_workspace and op.id=entry.operation_id;
  update phonebooks_team_private.inventory_products product set quantity=product.quantity-totals.units,version=version+1,cloud_revision=new_revision
    from (select document->>'productId' id,sum((document->>'quantity')::integer)::integer units
      from phonebooks_team_private.sheet_entries where workspace_id=p_workspace and batch_id=p_request
        and document->>'type' in ('opening','purchase') and not (fresh_products ? (document->>'productId')) group by 1) totals
    where product.workspace_id=p_workspace and product.id=totals.id;
  update phonebooks_team_private.inventory_accounts account set cloud_revision=new_revision,version=version+1
    where account.workspace_id=p_workspace and exists (
      select from phonebooks_team_private.sheet_entries entry where entry.workspace_id=p_workspace and entry.batch_id=p_request
        and entry.document->>'accountId'=account.id);
  delete from phonebooks_team_private.inventory_products item using unnest(batch.new_products) fresh(id)
    where item.workspace_id=p_workspace and item.id=fresh.id;
  delete from phonebooks_team_private.inventory_categories item using unnest(batch.new_categories) fresh(id)
    where item.workspace_id=p_workspace and item.id=fresh.id;
  delete from phonebooks_team_private.sheet_entries where workspace_id=p_workspace and batch_id=p_request;
  update phonebooks_team_private.sheet_batches set reverted_revision=new_revision where workspace_id=p_workspace and id=p_request;
  update phonebooks_team_private.workspaces set cloud_revision=new_revision where id=p_workspace;
  insert into phonebooks_team_private.team_audit(workspace_id,actor_id,target_id,kind,current_values,owner_details)
    values(p_workspace,actor,p_request::text,'sheet.revert',jsonb_build_object('rows',batch.result->'rows'),true);
  return jsonb_build_object('revision',new_revision::text,'replayed',false);
end;
$$;

-- Resolve stock age for the whole warehouse in one query. Keep the same
-- precedence for exact, legacy accessory and derived-lot IDs as analytics_lot_date.
create function phonebooks_team_private.analytics_stock_lots(space uuid,for_aging boolean)
returns table(product_id text,lot_id text,quantity integer,cost_minor bigint,received date)
language sql stable set search_path='' set enable_nestloop=off set jit=off as $$
  with standing as materialized (
    select lot.product_id,lot.id,lot.quantity,lot.cost_minor
    from phonebooks_team_private.stock_lots lot where lot.workspace_id=space and lot.quantity>0
  ), candidate_ids as materialized (
    select product_id,id,id operation_id,1 priority from standing
    union all select product_id,id,'acc_batch:'||id,2 from standing
    union all select product_id,id,regexp_replace(id,':[0-9]+$',''),3 from standing
  ), origins as materialized (
    select op.id,op.type,op.historical,op.related_id,op.occurred_on,
      case when op.request_payload->>'sheetType'='opening' or
        (op.historical and op.type='stock_adjustment' and op.id like 'warehouse:%') then null else op.occurred_on end received
    from phonebooks_team_private.inventory_operations op
    where op.workspace_id=space and op.type in ('purchase','stock_adjustment','customer_return') and op.status='posted'
  ), line_refs as materialized (
    select line.operation_id,line.product_id,bool_or(line.stock_delta>0) stocked
    from phonebooks_team_private.inventory_operation_lines line
    where line.workspace_id=space group by line.operation_id,line.product_id
  ), lot_dates as (
    select distinct on (candidate.product_id,candidate.id) candidate.product_id,candidate.id,op.received
    from candidate_ids candidate
    join origins op on op.id=candidate.operation_id
    join line_refs line on line.operation_id=op.id and line.product_id=candidate.product_id
    order by candidate.product_id,candidate.id,candidate.priority
  ), phone_returns as (
    select line.product_id,max(op.occurred_on) received
    from standing phone
    join line_refs line on line.product_id=phone.product_id and line.stocked
    join origins op on op.id=line.operation_id and op.related_id is not null
    where for_aging and phone.id=phone.product_id and phone.product_id like 'phone:%'
      and op.historical and op.type='customer_return'
    group by line.product_id
  )
  select lot.product_id,lot.id,lot.quantity,lot.cost_minor,coalesce(phone_returns.received,lot_dates.received)
  from standing lot
  left join lot_dates on lot_dates.product_id=lot.product_id and lot_dates.id=lot.id
  left join phone_returns on phone_returns.product_id=lot.product_id and lot.id=lot.product_id;
$$;
revoke all on function phonebooks_team_private.analytics_stock_lots(uuid,boolean) from public,anon,authenticated;

-- A newly imported revision can have thousands of rows before table statistics
-- reflect it. Avoid a nested scan of the product-history index by operation ID.
create function phonebooks_team_private.analytics_category_movements(space uuid,first_day date)
returns table(id text,type text,occurred_on date,recorded_at timestamptz,group_id text,historical boolean,
  request_payload jsonb,revenue_minor bigint,cost_minor bigint,product_id text,"position" int,quantity int,
  stock_delta int,allocations jsonb,category_id text,name text)
language sql stable set search_path='' set enable_nestloop=off set jit=off as $$
  select op.id,op.type,op.occurred_on,op.recorded_at,op.group_id,op.historical,op.request_payload,op.revenue_minor,op.cost_minor,
    line.product_id,line.position,line.quantity,line.stock_delta,line.allocations,product.category_id,product.name
  from phonebooks_team_private.inventory_operations op
  join phonebooks_team_private.inventory_operation_lines line on line.workspace_id=op.workspace_id and line.operation_id=op.id
  join phonebooks_team_private.inventory_products product on product.workspace_id=line.workspace_id and product.id=line.product_id
  where op.workspace_id=space and op.status='posted' and op.occurred_on>=first_day;
$$;
revoke all on function phonebooks_team_private.analytics_category_movements(uuid,date) from public,anon,authenticated;

create function phonebooks_team_private.analytics_finance_lines(space uuid,operation_ids text[])
returns table(operation_id text,units bigint,returned bigint,stock_out boolean)
language sql stable set search_path='' set enable_nestloop=off set jit=off as $$
  select line.operation_id,sum(line.quantity),-sum(line.stock_delta),bool_or(line.stock_delta<0)
  from unnest(operation_ids) included(id)
  join phonebooks_team_private.inventory_operation_lines line
    on line.workspace_id=space and line.operation_id=included.id
  where cardinality(operation_ids)>0
  group by line.operation_id;
$$;
revoke all on function phonebooks_team_private.analytics_finance_lines(uuid,text[]) from public,anon,authenticated;

create or replace function public.phonebooks_team_analytics(p_workspace uuid,p_actor uuid,p_kind text,p_from date,p_to date)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  actor uuid := phonebooks_team_private.inventory_actor(p_workspace);
  permissions text[];
  stock_cost boolean;
  show_revenue boolean;
  show_profit boolean;
  span integer;
  stride integer;
  result jsonb;
begin
  if p_actor is distinct from actor then raise sqlstate 'PT403' using message='Account changed'; end if;
  if p_kind is null or p_kind not in ('finance','categories','aging') or
    p_from is null or p_to is null or p_from>p_to or p_from<date '0001-01-01' or p_to>date '9999-12-31' then
    raise sqlstate 'PT400' using message='Invalid analytics filters';
  end if;
  span := p_to-p_from+1;
  if p_from-date '0001-01-01'<span then raise sqlstate 'PT400' using message='Invalid comparison period'; end if;
  stride := (span+27)/28;
  permissions := phonebooks_team_private.team_permissions(p_workspace,actor);
  stock_cost := array['stock.purchase_price.read','stock.cost.read','repair.cost.read'] <@ permissions;
  show_revenue := 'finance.revenue.read'=any(permissions);
  show_profit := stock_cost and show_revenue and 'finance.profit.read'=any(permissions);
  if p_kind='finance' then
    perform phonebooks_team_private.require_permissions(p_workspace,actor,array['analytics.company']);
    with included as materialized (
      select op.occurred_on,op.type,op.id,op.group_id,op.revenue_minor,op.expense_minor,op.historical,
        op.cost_minor,op.request_payload->>'sheetType' sheet_type
      from phonebooks_team_private.inventory_operations op
      where op.workspace_id=p_workspace and op.status='posted' and op.occurred_on between p_from-span and p_to
        and (op.type in ('purchase','sale','customer_return') or op.revenue_minor<>0 or op.cost_minor<>0 or op.expense_minor<>0)
    ), line_totals as materialized (
      select * from phonebooks_team_private.analytics_finance_lines(p_workspace,array(
        select id from included where type in ('purchase','sale','customer_return')
      ))
    ), facts as (
      select (op.occurred_on-p_from)/stride bucket,op.occurred_on>=p_from current_period,
        op.type,op.id,op.group_id,op.revenue_minor,op.expense_minor,
        case when op.type='sale' and op.historical and op.cost_minor=0 and
          op.sheet_type is distinct from 'historical_sale' and not coalesce(lines.stock_out,false)
          then null else op.cost_minor end known_cost,
        coalesce(case when op.type='customer_return' then lines.returned else lines.units end,0) units
      from included op left join line_totals lines on lines.operation_id=op.id
    ), by_bucket as (
      select case when not current_period then -2 when grouping(bucket)=1 then -1 else bucket end bucket,
        sum(revenue_minor) rev,
        case when count(*)=count(known_cost) then sum(known_cost) end cost,
        sum(expense_minor) expense,
        sum(revenue_minor) filter(where type='sale') receipt_revenue,
        count(distinct coalesce(group_id,id)) filter(where type='sale') receipts,
        sum(units) filter(where type='purchase') bought,
        sum(units) filter(where type in ('sale','customer_return')) sold
      from facts
      group by grouping sets ((current_period),(current_period,bucket))
      having current_period or grouping(bucket)=1
    ), periods as (
      select -2 bucket,p_from-span lo,p_from-1 hi union all select -1,p_from,p_to
      union all select i/stride,p_from+i,least(p_to,p_from+i+stride-1) from generate_series(0,span-1,stride) i
    ), totals as (
      select periods.*,coalesce(rev,0) rev,case when amounts.bucket is null then 0 else cost end cost,
        coalesce(expense,0) expense,coalesce(receipt_revenue,0) receipt_revenue,coalesce(receipts,0) receipts,
        coalesce(bought,0) bought,coalesce(sold,0) sold
      from periods left join by_bucket amounts using (bucket)
    ), reports as (
      select bucket, jsonb_build_object('from',lo,'to',hi,'purchasedUnits',bought,'soldUnits',sold,'sales',receipts)
        || phonebooks_team_private.analytics_money(permissions,rev,cost,expense,receipt_revenue,receipts) item
      from totals
    )
    select jsonb_build_object('current',(select item from reports where bucket=-1)
      || case when stock_cost and 'stock.read'=any(permissions) then jsonb_build_object('stockMinor',(
        select coalesce(sum(cost_minor),0)::text from phonebooks_team_private.stock_lots where workspace_id=p_workspace
      )) else '{}' end,
      'previous',(select item from reports where bucket=-2),'series',jsonb_agg(item order by bucket) filter(where bucket>=0))
    into result from reports;
  elsif p_kind='aging' then
    perform phonebooks_team_private.require_permissions(p_workspace,actor,array['analytics.aging','stock.read']);
    select jsonb_build_object('stockCostVisible',stock_cost,'stock',coalesce(jsonb_agg(jsonb_build_object(
      'id',lot.lot_id,'productId',product.id,'name',product.name,'category',category.name,'quantity',lot.quantity,
      'days',case when lot.received<=p_to then p_to-lot.received end,'date',lot.received,'plannedMinor',product.planned_price_minor::text)
      || case when stock_cost then jsonb_build_object('stockMinor',lot.cost_minor::text) else '{}' end
      order by lot.received nulls last,product.id,lot.lot_id),'[]')) into result
    from phonebooks_team_private.analytics_stock_lots(p_workspace,true) lot
    join phonebooks_team_private.inventory_products product on product.workspace_id=p_workspace and product.id=lot.product_id
    join phonebooks_team_private.inventory_categories category on category.workspace_id=p_workspace and category.id=product.category_id;
  else
    perform phonebooks_team_private.require_permissions(p_workspace,actor,array['analytics.categories','stock.read']);
    with movements as materialized (
      select * from phonebooks_team_private.analytics_category_movements(p_workspace,p_from)
    ), operation_lines as materialized (
      select *,count(*) over(receipt) line_count,
        min(category_id) over(receipt)=max(category_id) over(receipt) single_category
      from movements where type in ('sale','customer_return') and occurred_on<=p_to
      window receipt as (partition by id)
    ), legacy_lines as materialized (
      select 'acc_sale:'||(legacy->>'id') id,line.position,line.item,coalesce((legacy->>'discount')::numeric,0) discount
      from phonebooks_team_private.solo_imports source
      cross join lateral jsonb_array_elements(coalesce(source.historical_details->'accessorySales','[]')) legacy
      cross join lateral jsonb_array_elements(legacy->'items') with ordinality as line(item,position)
      where source.workspace_id=p_workspace and exists(select from operation_lines where line_count>1 and historical and type='sale')
    ), sales as (
      select sale.*,
        case when type='sale' then quantity else -stock_delta end sold,
        case when line_count=1 then revenue_minor else amounts.line_revenue end line_revenue,
        case when single_category then case when sale.position=1 then revenue_minor else 0 end else amounts.line_revenue end category_revenue,
        case when type='sale' and historical and sale.cost_minor=0 and stock_delta=0
          and request_payload->>'sheetType' is distinct from 'historical_sale' then null
          when line_count=1 then sale.cost_minor else amounts.line_cost end line_cost,
        case when type='sale' and stock_delta<0 then
          case when parts.units=quantity and parts.units=parts.known_units then parts.days
            when historical and sale.id like 'sale:%' and product_id like 'phone:%' and purchase_date<=sale.occurred_on
              and last_return is distinct from sale.occurred_on
              then sale.occurred_on-coalesce(last_return,purchase_date) end end total_days
      from operation_lines sale
      left join legacy_lines legacy on sale.line_count>1 and legacy.id=sale.id and legacy.position=sale.position
        and 'accessory:'||(legacy.item->>'itemId')=sale.product_id and (legacy.item->>'qty')::integer=sale.quantity
      cross join lateral (select
        case when legacy.discount=0 then round((legacy.item->>'unitPrice')::numeric*sale.quantity*100) end line_revenue,
        round((legacy.item->>'unitCost')::numeric*sale.quantity*100) line_cost
      ) amounts
      cross join lateral (select case when sale.historical and sale.id like 'sale:%' and sale.product_id like 'phone:%' then
          phonebooks_team_private.analytics_lot_date(p_workspace,sale.product_id,sale.product_id) end purchase_date,
        case when sale.historical and sale.id like 'sale:%' and sale.product_id like 'phone:%' then
          phonebooks_team_private.analytics_phone_return(p_workspace,sale.product_id,sale.occurred_on,sale.id) end last_return
      ) legacy_phone
      left join lateral (
        select sum(units) units,sum(units) filter(where received<=sale.occurred_on) known_units,
          sum(units::numeric*(sale.occurred_on-received)) days
        from jsonb_array_elements(sale.allocations) part
        cross join lateral (select coalesce(part->>'quantity',part->>'qty')::integer units,
          case when part ? 'receivedOn' then (part->>'receivedOn')::date
            when part ? 'batchId' then phonebooks_team_private.analytics_lot_date(p_workspace,part->>'batchId',sale.product_id)
            when not exists(select from phonebooks_team_private.inventory_operation_lines restored
              join phonebooks_team_private.inventory_operations correction
                on correction.workspace_id=restored.workspace_id and correction.id=restored.operation_id
              where restored.workspace_id=p_workspace and restored.product_id=sale.product_id and restored.stock_delta>0
                and correction.status='posted' and correction.type='customer_return' and correction.recorded_at<=sale.recorded_at)
              then phonebooks_team_private.analytics_lot_date(p_workspace,part->>'sourceId',sale.product_id) end received
        ) age
      ) parts on true
    ), grouped as (
      select category_id,product_id,name,grouping(product_id) product_group,grouping(name) model_group,
        count(distinct coalesce(group_id,id)) filter(where type='sale') receipts,
        sum(sold) sold,
        case when grouping(name)=1 and count(*)=count(category_revenue) then sum(category_revenue)
          when grouping(name)=0 and count(*)=count(line_revenue) then sum(line_revenue) end rev,
        case when count(*)=count(line_cost) then
          case when grouping(name)=1 and count(*)=count(category_revenue) then sum(category_revenue-line_cost)
            when grouping(name)=0 and count(*)=count(line_revenue) then sum(line_revenue-line_cost) end end gross,
        round(sum(total_days)/nullif(sum(quantity) filter(where total_days is not null),0),2) sell_days
      from sales group by grouping sets ((category_id),(category_id,name),(category_id,product_id,name))
    ), movement as (
      select category_id, sum(stock_delta) delta, coalesce(sum(stock_delta) filter(where occurred_on>p_to),0) later,
        bool_or(type='sale' and stock_delta=0) incomplete
      from movements group by category_id
    ), stock as (
      select product.category_id,sum(lot.cost_minor) value,sum(lot.quantity) quantity,bool_or(lot.received is null) incomplete
      from phonebooks_team_private.analytics_stock_lots(p_workspace,false) lot
      join phonebooks_team_private.inventory_products product
        on product.workspace_id=p_workspace and product.id=lot.product_id
      group by product.category_id
    ), categories as (
      select category.id, jsonb_build_object('id',category.id,'name',category.name,'sales',coalesce(report.receipts,0),
        'soldUnits',coalesce(report.sold,0),'sellDays',report.sell_days,
        'turnover',case when not coalesce(movement.incomplete,false) and not coalesce(stock.incomplete,false)
          and coalesce(stock.quantity,0)>=greatest(coalesce(movement.delta,0),coalesce(movement.later,0))
          and coalesce(report.sold,0)>=0
          then round(coalesce(report.sold,0)*2/nullif(2*coalesce(stock.quantity,0)-coalesce(movement.delta,0)-coalesce(movement.later,0),0)::numeric,2) end)
        || case when show_revenue then jsonb_build_object('revenueMinor',case when report.category_id is null then '0' else report.rev::text end) else '{}' end
        || case when show_profit then jsonb_build_object('grossMinor',case when report.category_id is null then '0' else report.gross::text end,
          'averageMinor',case when report.sold>0 then round(report.gross/report.sold)::text end) else '{}' end
        || case when stock_cost then jsonb_build_object('stockMinor',coalesce(stock.value,0)::text) else '{}' end item
      from phonebooks_team_private.inventory_categories category
      left join grouped report on report.category_id=category.id and report.model_group=1
      left join stock on stock.category_id=category.id left join movement on movement.category_id=category.id
      where category.workspace_id=p_workspace and (report.category_id is not null or stock.category_id is not null)
    )
    select jsonb_build_object('categories',coalesce((select jsonb_agg(item order by id) from categories),'[]'))
      || case when show_profit then jsonb_build_object(
        'models',coalesce((select jsonb_agg(item order by gross desc,id) from (
          select category_id||':'||name id,gross,jsonb_build_object('id',category_id||':'||name,'name',name,'grossMinor',gross::text) item
          from grouped where product_group=1 and model_group=0 and gross>0 order by gross desc,category_id,name limit 10
        ) ranked),'[]'),
        'topProducts',coalesce((select jsonb_agg(item order by gross desc,id) from (
          select product_id id,gross,jsonb_build_object('id',product_id,'name',name,'grossMinor',gross::text) item
          from grouped where product_group=0 and gross>0 order by gross desc,product_id limit 10
        ) ranked),'[]')) else '{}' end into result;
  end if;
  return result;
end;
$$;

-- Resolve purchase price, stock cost and previous stock-in for one page of product IDs.
create function phonebooks_team_private.cloud_product_costs(space uuid,skus text[],show_prices boolean,show_costs boolean)
returns table(product_id text,purchased boolean,last_purchase_price text,stock_cost text)
language sql stable set search_path='' set enable_nestloop=off set jit=off as $$
  with lines as materialized (
    select line.product_id,line.operation_id,line.quantity,line.stock_delta
    from phonebooks_team_private.inventory_operation_lines line
    where line.workspace_id=space and line.product_id=any(skus) and (show_prices or line.stock_delta>0)
  ), latest_purchase as (
    select distinct on (line.product_id) line.product_id,line.quantity,operation.id
    from lines line join phonebooks_team_private.inventory_operations operation
      on operation.workspace_id=space and operation.id=line.operation_id
    where show_prices and operation.type='purchase' and operation.status='posted'
    order by line.product_id,operation.occurred_on desc,operation.cloud_revision desc,operation.recorded_at desc,operation.id desc
  ), prior_stock as (
    select line.product_id,bool_or(line.stock_delta>0) purchased from lines line group by line.product_id
  ), lot_costs as (
    select lot.product_id,sum(lot.cost_minor) cost
    from phonebooks_team_private.stock_lots lot
    where show_costs and lot.workspace_id=space and lot.product_id=any(skus) group by lot.product_id
  )
  select sku.id,coalesce(prior_stock.purchased,false),
    case when latest_purchase.id is not null then coalesce(round(-payment.amount_minor::numeric/latest_purchase.quantity),0)::text end,
    coalesce(lot_costs.cost,0)::text
  from unnest(skus) sku(id)
  left join prior_stock on prior_stock.product_id=sku.id
  left join lot_costs on lot_costs.product_id=sku.id
  left join latest_purchase on latest_purchase.product_id=sku.id
  left join lateral (
    select posting.amount_minor from phonebooks_team_private.inventory_postings posting
    where posting.workspace_id=space and posting.operation_id=latest_purchase.id and posting.amount_minor<0
    order by posting.account_id limit 1
  ) payment on latest_purchase.id is not null;
$$;
revoke all on function phonebooks_team_private.cloud_product_costs(uuid,text[],boolean,boolean) from public,anon,authenticated;

create or replace function phonebooks_team_private.cloud_page_before_sheet_revert(p_workspace uuid,p_actor uuid,p_position jsonb)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  actor uuid := phonebooks_team_private.inventory_actor(p_workspace);
  permissions text[];
  member_role text;
  revision bigint;
  since_revision bigint := coalesce((p_position->>'since')::bigint,-1);
  upper_revision bigint;
  tail_revision bigint := coalesce((p_position->>'lastRevision')::bigint,-1);
  tail_kind integer := coalesce((p_position->>'lastKind')::integer,-1);
  tail_id text := coalesce(p_position->>'lastId','');
  stock boolean;
  balances boolean;
  accounts_allowed boolean;
  history boolean;
  stock_cost boolean;
  sale_totals boolean;
  result jsonb;
  continuation jsonb;
  page_size integer := coalesce((p_position->>'pageSize')::integer,100);
  recent_only boolean := coalesce((p_position->>'recentOnly')::boolean,false);
  reverted bigint;
begin
  if actor is distinct from p_actor then raise sqlstate 'PT403' using message='Account changed'; end if;
  if jsonb_typeof(p_position) is distinct from 'object' or page_size not between 1 and 500 then raise sqlstate 'PT400' using message='Invalid page'; end if;
  select workspace.cloud_revision,member.role into revision,member_role
    from phonebooks_team_private.workspaces workspace
    join phonebooks_team_private.memberships member on member.workspace_id=workspace.id
    where workspace.id=p_workspace and member.user_id=actor and member.revoked_at is null;
  upper_revision := coalesce((p_position->>'upper')::bigint,revision);
  if since_revision < -1 or upper_revision not between greatest(0,since_revision) and revision
    or tail_revision not between -1 and upper_revision or tail_kind not between -1 and 3
    or char_length(tail_id)>4096 then raise sqlstate 'PT409' using message='Invalid revision'; end if;
  select max(reverted_revision) into reverted from phonebooks_team_private.sheet_batches
    where workspace_id=p_workspace and reverted_revision is not null;
  if reverted is not null and (upper_revision<reverted or (since_revision>=0 and since_revision<reverted)) then
    raise sqlstate 'PT409' using message='Import was reverted. Refresh the workspace.';
  end if;
  permissions := phonebooks_team_private.team_permissions(p_workspace,actor);
  stock := 'stock.read'=any(permissions);
  balances := 'finance.cash.read'=any(permissions);
  accounts_allowed := balances or permissions && array['trade.sale','trade.purchase','repair.expense','finance.expense','finance.deposit'];
  history := 'finance.history.read'=any(permissions);
  stock_cost := array['stock.purchase_price.read','stock.cost.read','repair.cost.read'] <@ permissions;
  sale_totals := array['analytics.company','finance.revenue.read'] <@ permissions;
  if since_revision=upper_revision then
    return jsonb_build_object('permissions',permissions,'role',member_role,'cursor',upper_revision::text,
      'next',null,'categories','[]'::jsonb,'products','[]'::jsonb,'accounts','[]'::jsonb,'operations','[]'::jsonb);
  end if;

  with recent as materialized (
    select id,cloud_revision from phonebooks_team_private.inventory_operations
    where history and (since_revision=-1 or recent_only) and workspace_id=p_workspace
      and cloud_revision>since_revision and cloud_revision<=upper_revision
    order by cloud_revision desc,id desc limit 50
  ), candidates as materialized (
    (select cloud_revision rev,0 kind,id from phonebooks_team_private.inventory_categories
      where stock and workspace_id=p_workspace and cloud_revision>since_revision and cloud_revision<=upper_revision
        and (cloud_revision,id)>(tail_revision,case when tail_kind=0 then tail_id else '' end)
        and (tail_kind<=0 or cloud_revision>tail_revision)
      order by cloud_revision,id limit (page_size+1))
    union all
    (select cloud_revision,1,id from phonebooks_team_private.inventory_products
      where stock and workspace_id=p_workspace and cloud_revision>since_revision and cloud_revision<=upper_revision
        and (cloud_revision,id)>(tail_revision,case when tail_kind=1 then tail_id else '' end)
        and (tail_kind<=1 or cloud_revision>tail_revision)
      order by cloud_revision,id limit (page_size+1))
    union all
    (select cloud_revision,2,id from phonebooks_team_private.inventory_accounts
      where accounts_allowed and workspace_id=p_workspace and cloud_revision>since_revision and cloud_revision<=upper_revision
        and (cloud_revision,id)>(tail_revision,case when tail_kind=2 then tail_id else '' end)
        and (tail_kind<=2 or cloud_revision>tail_revision)
      order by cloud_revision,id limit (page_size+1))
    union all
    (select cloud_revision,3,id from phonebooks_team_private.inventory_operations
      where history and since_revision>=0 and not recent_only and workspace_id=p_workspace and cloud_revision>since_revision and cloud_revision<=upper_revision
        and (cloud_revision,id)>(tail_revision,case when tail_kind=3 then tail_id else '' end)
      order by cloud_revision,id limit (page_size+1))
    union all
    select cloud_revision,3,id from recent where (cloud_revision,3,id)>(tail_revision,tail_kind,tail_id)
  ), first_keys as materialized (
    select * from candidates order by rev,kind,id limit (page_size+1)
  ), page as materialized (
    select * from first_keys order by rev,kind,id limit page_size
  ), product_details as materialized (
    select detail.product_id,detail.purchased,detail.last_purchase_price,detail.stock_cost stock_value
    from phonebooks_team_private.cloud_product_costs(p_workspace,array(select id from page where kind=1),
      'stock.purchase_price.read'=any(permissions),stock_cost) detail
  )
  select jsonb_build_object(
    'permissions',permissions,'role',member_role,'cursor',upper_revision::text,
    'categories',(
      select coalesce(jsonb_agg(jsonb_build_object('id',entry.id,'name',entry.name,'attributes',entry.attributes,
        'version',entry.version) order by entry.name),'[]')
      from page join phonebooks_team_private.inventory_categories entry on entry.workspace_id=p_workspace and entry.id=page.id
      where page.kind=0
    ),
    'products',(
      select coalesce(jsonb_agg(jsonb_build_object('id',product.id,'name',product.name,'categoryId',category_id,'tracking',tracking,
        'attributes',attributes,'quantity',product.quantity,'reserved',reserved_quantity,'version',product.version,
        'inRepair',in_repair,'archived',archived_at is not null,'plannedPriceMinor',product.planned_price_minor::text,
        'purchased',product.tracking='unit' and detail.purchased) ||
        case when stock_cost then jsonb_build_object('stockCostMinor',detail.stock_value) else '{}' end ||
        case when 'stock.purchase_price.read'=any(permissions) then jsonb_build_object('lastPurchasePriceMinor',detail.last_purchase_price)
          else '{}' end order by product.name,product.id),'[]')
      from product_details detail
      join phonebooks_team_private.inventory_products product on product.workspace_id=p_workspace and product.id=detail.product_id
    ),
    'accounts',(
      select coalesce(jsonb_agg(jsonb_build_object('id',account.id,'name',account.name,'archived',account.archived_at is not null)
        || case when balances then jsonb_build_object('balanceMinor',(account.opening_balance_minor + coalesce((
          select sum(posting.amount_minor) from phonebooks_team_private.inventory_postings posting
          where posting.workspace_id=p_workspace and posting.account_id=account.id
        ),0))::text) else '{}' end order by account.id),'[]')
      from page join phonebooks_team_private.inventory_accounts account on account.workspace_id=p_workspace and account.id=page.id
      where page.kind=2
    ),
    'operations',(
      select coalesce(jsonb_agg(jsonb_build_object('id',operation.id,'type',operation.type,
        'actorId',case when not operation.historical then operation.actor_id end,
        'date',operation.occurred_on,'status',operation.status) order by operation.cloud_revision,operation.id),'[]')
      from page join phonebooks_team_private.inventory_operations operation on operation.workspace_id=p_workspace and operation.id=page.id
      where page.kind=3
    )
  ), case when (select count(*) from first_keys)>page_size then (
    select jsonb_build_object('since',case when since_revision>=0 then since_revision::text end,
      'upper',upper_revision::text,'lastRevision',rev::text,'lastKind',kind,'lastId',id)
      || case when page_size<>100 then jsonb_build_object('pageSize',page_size) else '{}' end
      || case when recent_only then jsonb_build_object('recentOnly',true) else '{}' end
    from page order by rev desc,kind desc,id desc limit 1
  ) end into result,continuation;

  if continuation is null then
    result := result || jsonb_build_object('totals',case when sale_totals then (
      select jsonb_build_object('revenue_minor',totals.revenue_minor,'sales_count',totals.sales_count)
        || case when stock_cost and 'finance.profit.read'=any(permissions) then jsonb_build_object('cost_minor',totals.cost_minor) else '{}' end
        || case when stock_cost and history and 'finance.profit.read'=any(permissions) then jsonb_build_object('expense_minor',totals.expense_minor) else '{}' end
      from (
        select coalesce(sum(revenue_minor),0) as revenue_minor, coalesce(sum(cost_minor),0) as cost_minor,
          coalesce(sum(expense_minor),0) as expense_minor, count(distinct coalesce(group_id,id)) filter(where type='sale') as sales_count
        from phonebooks_team_private.inventory_operations
        where workspace_id=p_workspace and status='posted' and cloud_revision<=upper_revision
      ) totals
    ) end);
  end if;
  return result || jsonb_build_object('next',continuation);
exception when invalid_text_representation or numeric_value_out_of_range then
  raise sqlstate 'PT400' using message='Invalid page';
end;
$$;

-- Perform membership and undo invalidation together for both page APIs.
create or replace function public.phonebooks_team_cloud_page(p_workspace uuid,p_actor uuid,p_position jsonb)
returns jsonb language sql stable security definer set search_path='' as $$
  select phonebooks_team_private.cloud_page_before_sheet_revert(p_workspace,p_actor,p_position);
$$;

-- The overview chart used to issue a full stats RPC per date range, including
-- repeated all-time cash and stock totals. Fetch only its period totals together.
create function public.phonebooks_team_stats_series(p_workspace uuid,p_actor uuid,p_member uuid,p_ranges jsonb)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  actor uuid:=phonebooks_team_private.inventory_actor(p_workspace);
  permissions text[];
  show_profit boolean;
  show_net boolean;
  result jsonb;
begin
  if p_actor is distinct from actor then raise sqlstate 'PT403' using message='Account changed'; end if;
  perform phonebooks_team_private.require_permissions(p_workspace,actor,
    case when p_member is null then array['analytics.company']
      when p_member=actor then array['analytics.self'] else array['analytics.others','team.members.read'] end);
  if p_member is not null and not exists(
    select from phonebooks_team_private.memberships where workspace_id=p_workspace and user_id=p_member
  ) then raise sqlstate 'PT404' using message='Member not found'; end if;
  if jsonb_typeof(p_ranges) is distinct from 'array' or jsonb_array_length(p_ranges) not between 1 and 13
    or exists (
      select from jsonb_array_elements(p_ranges) item
      where coalesce(item->>'from','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
        or coalesce(item->>'to','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
        or (item->>'from')::date>(item->>'to')::date
    ) then raise sqlstate 'PT400' using message='Invalid statistics periods'; end if;
  permissions:=phonebooks_team_private.team_permissions(p_workspace,actor);
  if not ('finance.revenue.read'=any(permissions)) then return '[]'::jsonb; end if;
  show_profit:=array['finance.profit.read','stock.purchase_price.read','stock.cost.read','repair.cost.read'] <@ permissions;
  show_net:=show_profit and p_member is null and 'finance.history.read'=any(permissions);
  with periods as materialized (
    select position,(item->>'from')::date first_day,(item->>'to')::date last_day
    from jsonb_array_elements(p_ranges) with ordinality entries(item,position)
  ), facts as materialized (
    select op.occurred_on,op.revenue_minor,op.cost_minor,op.expense_minor
    from phonebooks_team_private.inventory_operations op
    left join phonebooks_team_private.inventory_operations sale on p_member is not null and op.type='customer_return'
      and sale.workspace_id=op.workspace_id and sale.id=op.related_id and sale.type='sale'
    where op.workspace_id=p_workspace and op.status='posted'
      and op.occurred_on between (select min(first_day) from periods) and (select max(last_day) from periods)
      and (op.revenue_minor<>0 or (show_profit and op.cost_minor<>0) or (show_net and op.expense_minor<>0))
      and (p_member is null or (case when op.type='customer_return' then sale.actor_id else op.actor_id end=p_member
        and not op.historical and not coalesce(sale.historical,false)))
  ), totals as (
    select position,coalesce(sum(revenue_minor),0) revenue,coalesce(sum(cost_minor),0) cost,coalesce(sum(expense_minor),0) expense
    from periods left join facts on occurred_on between first_day and last_day group by position
  )
  select jsonb_agg(jsonb_build_object('revenueMinor',revenue::text)
    || case when show_profit then jsonb_build_object('grossMinor',(revenue-cost)::text) else '{}' end
    || case when show_net then jsonb_build_object('netMinor',(revenue-cost-expense)::text) else '{}' end
    order by position) into result from totals;
  return result;
exception when invalid_datetime_format or datetime_field_overflow then
  raise sqlstate 'PT400' using message='Invalid statistics periods';
end;
$$;
revoke all on function public.phonebooks_team_stats_series(uuid,uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.phonebooks_team_stats_series(uuid,uuid,uuid,jsonb) to authenticated;

commit;
