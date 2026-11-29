import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';

const [port, baseline, candidate, selected] = process.argv.slice(2);
const user = process.env.PGUSER;
assert.match(port ?? '', /^\d{4,5}$/);
assert.match(baseline ?? '', /^\w+$/);
assert.match(candidate ?? '', /^\w+$/);
assert.notEqual(baseline, candidate);
assert.ok(user, 'Set PGUSER for the isolated baseline and candidate databases.');

function psql(database, sql) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.env.PHONEBOOKS_PSQL ?? 'psql',
      ['-XqAt', '-h', '127.0.0.1', '-p', port, '-U', user, '-d', database, '-v', 'ON_ERROR_STOP=1'],
      { env: { ...process.env, LC_ALL: 'C' }, stdio: ['pipe', 'pipe', 'pipe'] });
    let output = '';
    let errors = '';
    child.stdout.setEncoding('utf8').on('data', data => { output += data; });
    child.stderr.setEncoding('utf8').on('data', data => { errors += data; });
    child.on('error', reject);
    child.stdin.on('error', reject);
    child.on('close', code => code === 0 ? resolve(output) : reject(new Error(errors || String(code))));
    child.stdin.end(sql);
  });
}

const account = 'ac_default_cash';
const rpc = (name, ...args) => `public.phonebooks_team_${name}(:'space', :'actor', ${args.join(', ')})`;
const timing = (label, query) => `\\echo ${label}\n\\timing on\nselect ${query};\n\\timing off\n`;
const authenticate = `begin;
select set_config('request.jwt.claims', jsonb_build_object('sub', :'actor', 'session_id', :'session')::text, true) \\gset
set local role authenticated;`;
const periods = `(select jsonb_agg(jsonb_build_object('from', date '2026-11-01'+i, 'to', date '2026-11-01'+i) order by i)
  from generate_series(0,12) i)`;

function chartSQL(optimized) {
  if (optimized) return rpc('stats_series', 'null', periods);
  return `(select jsonb_agg(jsonb_build_object('revenueMinor', stats->'revenueMinor',
    'grossMinor', stats->'grossMinor', 'netMinor', stats->'netMinor') order by i)
    from generate_series(0,12) i
    cross join lateral (select ${rpc('stats', 'null', "date '2026-11-01'+i", "date '2026-11-01'+i")} stats offset 0) report)`;
}

async function setup(database) {
  await psql(database, `
create schema if not exists performance_fixture;
grant usage on schema performance_fixture to authenticated;
create or replace function performance_fixture.scan(space uuid, actor uuid, pointer jsonb)
returns jsonb language plpgsql as $$
declare page jsonb; pages int:=0; products int:=0; operations int:=0; bytes bigint:=0;
begin
  loop
    page:=public.phonebooks_team_cloud_page(space,actor,pointer);
    pages:=pages+1;
    products:=products+jsonb_array_length(page->'products');
    operations:=operations+jsonb_array_length(page->'operations');
    bytes:=bytes+octet_length(page::text);
    pointer:=page->'next';
    exit when pointer='null'::jsonb;
  end loop;
  return jsonb_build_object('pages',pages,'products',products,'operations',operations,'bytes',bytes);
end;
$$;`);
}

async function sample(database, optimized, count, distinct, type, request) {
  const options = optimized ? ',"pageSize":500,"recentOnly":true' : '';
  const output = await psql(database, `
select gen_random_uuid() actor,gen_random_uuid() session \\gset
insert into auth.users values (:'actor', :'actor'||'@team-benchmark.test', now());
insert into auth.sessions values (:'session', :'actor', null);
${authenticate}
select id space from public.phonebooks_team_create_workspace('Team benchmark',gen_random_uuid()) \\gset
commit;
update phonebooks_team_private.inventory_accounts set opening_balance_minor=20000000 where workspace_id=:'space';
set statement_timeout = '${optimized ? '8s' : '90s'}';
with fixture as (
  select i, (i-1)%${distinct}+1 sku from generate_series(1,${count}) i
), products as (
  select jsonb_agg(jsonb_build_object('id','product:sheet_'||lpad(n::text,64,'0'),'name','Товар '||n,
    'categoryId','other','tracking','quantity','attributes','{}'::jsonb) order by n) products
  from generate_series(1,${distinct}) n
), rows as (
  select jsonb_agg(jsonb_build_object('sourceRow',i+1,'type','${type}','name','Товар '||sku,
    'productId','product:sheet_'||lpad(sku::text,64,'0'),'date',date '2026-11-01'+(i%13),'quantity',1,
    'amountMinor',1200,'costMinor',0,'accountId',${type === 'purchase' ? `'${account}'` : 'null'},'external','ROW-'||i) order by i) rows
  from fixture
)
select jsonb_build_object('rows',rows,'products',products,'categories','[]'::jsonb) plan from rows cross join products \\gset
${authenticate}
${timing('checkNew', `jsonb_array_length(${rpc('sheet_check', "'0'", ":'plan'")}->'duplicates')`)}
${timing('import', rpc('sheet_import', `'${request}'`, "'0'", ":'plan'"))}
commit;
${authenticate}
${timing('checkDuplicates', `jsonb_array_length(${rpc('sheet_check', "'1'", ":'plan'")}->'duplicates')`)}
${timing('replay', `${rpc('sheet_import', `'${request}'`, "'0'", ":'plan'")}->'replayed'`)}
${['finance','categories','aging'].map(kind => timing(kind,
    `md5(${rpc('analytics', `'${kind}'`, "'2026-11-01'", "'2026-11-28'")}::text)`)).join('')}
${timing('chart', `md5(${chartSQL(optimized)}::text)`)}
${timing('initial', `performance_fixture.scan(:'space', :'actor', '{"since":null${options}}')`)}
${timing('delta', `performance_fixture.scan(:'space', :'actor', '{"since":"0"${options}}')`)}
commit;
select (select coalesce(sum(amount_minor),0) from phonebooks_team_private.inventory_postings where workspace_id=:'space') as postings,
  (select sum(cost_minor) from phonebooks_team_private.stock_lots where workspace_id=:'space') as stock,
  (select count(*) from phonebooks_team_private.team_audit where workspace_id=:'space' and kind='purchase') as audited \\gset ledger_
${authenticate}
${timing('undo', rpc('sheet_revert', `'${request}'`))}
commit;
select jsonb_build_object('postings',:'ledger_postings'::numeric,'stock',:'ledger_stock'::numeric,
  'audited',:'ledger_audited'::integer) ledger;
select (select count(*) from phonebooks_team_private.inventory_products where workspace_id=:'space')
  +(select count(*) from phonebooks_team_private.inventory_postings where workspace_id=:'space')
  +(select count(*) from phonebooks_team_private.stock_lots where workspace_id=:'space') remaining;`);
  const measured = {};
  const lines = output.trim().split(/\r?\n/);
  assert.equal(lines.pop(), '0');
  const ledger = JSON.parse(lines.pop());
  assert.deepEqual(ledger, { postings: type === 'purchase' ? -1200*count : 0, stock: 1200*count, audited: type === 'purchase' ? count : 0 });
  for (let index = 0; index < lines.length; index += 3) {
    const [label, value, duration] = lines.slice(index, index+3);
    const ms = Number(duration?.match(/^Time: ([\d.,]+) ms/)?.[1].replace(',', '.'));
    assert.ok(Number.isFinite(ms), lines.slice(index, index+3).join('\n'));
    measured[label] = { ms, value: ['finance','categories','aging','chart'].includes(label) ? value : JSON.parse(value) };
  }
  assert.equal(measured.checkNew.value, 0);
  assert.equal(measured.checkDuplicates.value, count);
  assert.equal(measured.import.value.rows, count);
  assert.equal(measured.replay.value, true);
  assert.equal(measured.initial.value.products, distinct);
  assert.equal(measured.delta.value.products, distinct);
  assert.equal(measured.undo.value.replayed, false);
  return measured;
}

await setup(baseline);
await setup(candidate);
const scenarios = [[100,100,'opening'],[1000,1000,'opening'],[10000,10000,'opening'],
  [10000,100,'opening'],[10000,10000,'purchase']].filter(entries => !selected || entries.join(':') === selected);
assert.ok(scenarios.length, 'Unknown scenario. Use rows:products:type.');
for (const [count, distinct, type] of scenarios) {
  const request = randomUUID();
  let before;
  let baselineTimeout;
  try {
    before = await sample(baseline, false, count, distinct, type, request);
  } catch (error) {
    if (!error.message.includes('canceling statement due to statement timeout')) throw error;
    baselineTimeout = error.message.trim();
  }
  const after = await sample(candidate, true, count, distinct, type, request);
  if (before) for (const key of ['finance','categories','aging','chart']) assert.equal(before[key].value, after[key].value, key);
  const summaries = Object.fromEntries(Object.keys(after).map(label => [
    label, { beforeMs: before?.[label].ms ?? null, afterMs: after[label].ms, ...(['initial','delta'].includes(label)
      ? { before: before?.[label].value, after: after[label].value } : {}) },
  ]));
  console.log(JSON.stringify({ count, distinct, type, baselineTimeout, measurements: summaries }));
}
