begin;

-- PostgREST applies the function budget to the request before it starts the SQL statement.
-- Keep the import-specific budget in the migration: replacing the function resets its GUCs.
create or replace function public.phonebooks_team_sheet_import(p_workspace uuid,p_actor uuid,p_request uuid,p_expected text,p_plan jsonb)
returns jsonb language plpgsql security definer
set search_path='' set statement_timeout='30s'
set enable_nestloop=off set enable_seqscan=off set jit=off set work_mem='8MB' as $$
declare
  actor uuid:=phonebooks_team_private.session_user();
  revision bigint;
  digest bytea;
  plan_bytes bytea;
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
    jsonb_typeof(p_plan->'categories') is distinct from 'array'
    or (p_plan-array['rows','products','categories'])<>'{}' then raise sqlstate 'PT400' using message='Invalid spreadsheet'; end if;
  plan_bytes:=convert_to(p_plan::text,'UTF8');
  if octet_length(plan_bytes)>8388608 then raise sqlstate 'PT400' using message='Invalid spreadsheet'; end if;
  row_count:=jsonb_array_length(p_plan->'rows');
  if row_count not between 1 and 10000 or jsonb_array_length(p_plan->'products')>row_count or jsonb_array_length(p_plan->'categories')>row_count then
    raise sqlstate 'PT400' using message='Invalid spreadsheet row count'; end if;

  rights:=phonebooks_team_private.sheet_import_permissions(p_plan);
  perform phonebooks_team_private.require_permissions(p_workspace,actor,rights);
  digest:=sha256(plan_bytes);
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
  -- Share typed rows across ledger writes, preserving the original document and duplicate key.
  with prepared as materialized (
    select 'sheet:'||p_request||':'||source.position operation_id,gen_random_uuid() request_id,
      source.document,phonebooks_team_private.sheet_row_digest(source.document) row_digest,
      row.type,row.name,row.date,row.external,row."productId" product_id,row."accountId" account_id,
      row.quantity,row."amountMinor" amount_minor,row."costMinor" cost_minor
    from jsonb_array_elements(p_plan->'rows') with ordinality source(document,position)
    cross join lateral jsonb_to_record(source.document) as row(type text,name text,date date,external text,
      "productId" text,"accountId" text,quantity integer,"amountMinor" bigint,"costMinor" bigint)
  ), receipt_entries as (
    insert into phonebooks_team_private.sheet_entries(workspace_id,batch_id,operation_id,request_id,digest,document)
    select p_workspace,p_request,row.operation_id,row.request_id,row.row_digest,row.document
    from prepared row
    order by row.row_digest
  ), operations as (
    insert into phonebooks_team_private.inventory_operations(workspace_id,id,actor_id,request_id,request_payload,type,status,
      occurred_on,group_id,revenue_minor,cost_minor,expense_minor,cloud_revision,historical)
    select p_workspace,row.operation_id,actor,row.request_id,
      jsonb_build_object('sheetType',row.type,'name',row.name,'external',row.external,
        'lines',jsonb_build_array(jsonb_build_object('productId',row.product_id)),
        'postings',case when row.account_id is not null then jsonb_build_array(jsonb_build_object('amountMinor',-row.amount_minor)) else '[]'::jsonb end),
      case row.type when 'opening' then 'stock_adjustment' when 'historical_sale' then 'sale'
        when 'historical_expense' then 'expense' else row.type end,
      'posted',row.date,
      case when row.type='historical_sale' and coalesce(btrim(row.external),'')<>'' then 'sheet:receipt:'||lower(btrim(row.external)) end,
      case when row.type='historical_sale' then row.amount_minor else 0 end,
      row.cost_minor,case when row.type in ('expense','historical_expense') then row.amount_minor else 0 end,
      revision,row.type not in ('purchase','expense')
    from prepared row
    order by row.operation_id
    returning id
  ), lines as (
    insert into phonebooks_team_private.inventory_operation_lines(workspace_id,operation_id,position,product_id,tracking,quantity,stock_delta)
    select p_workspace,row.operation_id,1,row.product_id,product_tracking->>row.product_id,row.quantity,
      case when row.type in ('opening','purchase') then row.quantity else 0 end
    from prepared row join operations op on op.id=row.operation_id
    where row.product_id is not null
    order by row.operation_id
  ), lots as (
    insert into phonebooks_team_private.stock_lots(workspace_id,product_id,id,acquired_revision,quantity,cost_minor,origin_purchase)
    select p_workspace,row.product_id,row.operation_id,revision,row.quantity,row.amount_minor,
      case when row.type='purchase' then row.operation_id end
    from prepared row
    where row.type in ('opening','purchase')
    order by row.product_id,row.operation_id
  ), postings as (
    insert into phonebooks_team_private.inventory_postings(workspace_id,operation_id,account_id,amount_minor)
    select p_workspace,row.operation_id,row.account_id,-row.amount_minor
    from prepared row join operations op on op.id=row.operation_id
    where row.account_id is not null and row.amount_minor>0
    order by row.operation_id
  ), affected_accounts as (
    select distinct account_id from prepared where account_id is not null
  )
  update phonebooks_team_private.inventory_accounts account set cloud_revision=revision,version=version+1
    from affected_accounts affected where account.workspace_id=p_workspace and account.id=affected.account_id;
  update phonebooks_team_private.inventory_products product
    set quantity=(product.quantity+totals.units)::integer,version=version+1,cloud_revision=revision
    from jsonb_to_recordset(stock_totals) as totals(id text,units bigint)
    where product.workspace_id=p_workspace and product.id=totals.id
      and not (fresh_products ? totals.id);
  update phonebooks_team_private.workspaces set cloud_revision=revision where id=p_workspace;
  insert into phonebooks_team_private.team_audit(workspace_id,actor_id,target_id,kind,current_values,owner_details)
    values(p_workspace,actor,p_request::text,'sheet.import',jsonb_build_object('rows',row_count),true);
  return result;
exception when unique_violation then raise sqlstate 'PT409' using message='В таблице есть повторная операция или карточка.';
  when check_violation or not_null_violation or foreign_key_violation or invalid_text_representation or numeric_value_out_of_range
    or invalid_datetime_format or datetime_field_overflow then raise sqlstate 'PT400' using message='Недопустимые данные таблицы.';
end;
$$;

-- A DELETE leaves dead tuples behind until vacuum. RI lookups for each deleted
-- operation must use the child keys even when the planner estimates a tiny table.
alter function public.phonebooks_team_sheet_revert(uuid,uuid,uuid) set enable_seqscan=off;

notify pgrst, 'reload schema';
commit;
