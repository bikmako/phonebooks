import React, { useEffect, useId, useState } from 'react';
import { ChartNoAxesCombined, ChevronDown, Coins, Pencil, Smartphone, Wallet, Wrench } from 'lucide-react';
import { FinanceChart } from '../src/product/FinanceChart.jsx';
import { Disclosure, Metrics, PeriodSelect, SectionTitle } from '../src/product/ui.jsx';
import { addDays, formatShortDate, getPeriod, parseDate, toISODate, today } from '../src/utils/format.js';

import { formatMinorMoney as formatMinor } from '../src/utils/format.js';
export { formatMinor };

export function CashAccounts({ accounts, onEdit, disabled, children }) {
  const [accountsOpen, setAccountsOpen] = useState(false);
  const accountsId = useId();
  const visible = accounts.filter(account => Object.hasOwn(account, 'balanceMinor'));
  const active = visible.filter(account => !account.archived);
  const archived = visible.filter(account => account.archived);
  const total = visible.reduce((sum, account) => sum + BigInt(account.balanceMinor), 0n);
  const rows = items => items.map(account => <div key={account.id} className="pb-account-row">
    <dt><span>{account.name}</span>
      {onEdit && account.version != null && <button type="button" className="pb-icon-button"
        aria-label={'Изменить счёт «' + account.name + '»'} disabled={disabled} onClick={() => onEdit(account)}><Pencil size={16} /></button>}
    </dt>
    <dd>{formatMinor(account.balanceMinor)}</dd>
  </div>);
  return <div aria-label="Касса и счета">
    <SectionTitle>Касса и счета</SectionTitle>
    <dl className="metric-list pb-cash-total">
      <div><dt>Общий баланс предприятия</dt><dd>{formatMinor(total)}</dd></div>
    </dl>
    {children}
    <button className="pb-cash-accounts-toggle" type="button" aria-expanded={accountsOpen} aria-controls={accountsId}
      onClick={() => setAccountsOpen(open => !open)}>
      Счета<ChevronDown size={16} aria-hidden="true" />
    </button>
    <div id={accountsId} className="pb-cash-accounts" data-collapsed={!accountsOpen}>
      {active.length > 0 ? <dl className="metric-list">{rows(active)}</dl>
        : <p className="pb-empty">Нет активных счетов.</p>}
      {archived.length > 0 && <details>
        <summary>Архив счетов</summary>
        <dl className="metric-list">{rows(archived)}</dl>
      </details>}
    </div>
  </div>;
}

function reportRanges(period) {
  const range = getPeriod(period);
  if (period === 'day') return [{ from: range.from, to: range.to }];
  if (period === 'week' || period === 'month') {
    const ranges = [];
    for (let from = parseDate(range.from); toISODate(from) <= range.to; from = addDays(from, period === 'week' ? 1 : 7)) {
      ranges.push({ from: toISODate(from), to: [range.to, toISODate(addDays(from, period === 'week' ? 0 : 6))].sort()[0] });
    }
    return ranges;
  }
  const end = parseDate(today());
  const length = period === 'year' ? 13 : 6;
  return Array.from({ length }, (_, index) => {
    const month = end.getMonth() - length + index + 1;
    const from = toISODate(new Date(end.getFullYear(), month, 1));
    const to = toISODate(new Date(end.getFullYear(), month + 1, 0));
    return { from: [from, range.from].sort()[1], to: [to, today()].sort()[0] };
  }).filter(({ from, to }) => from <= to);
}

export function CloudReports({ data, workspaceId, actor, api, route, online, navigate, period, setPeriod }) {
  const permissions = data.permissions;
  const company = permissions.includes('analytics.company');
  const personal = permissions.includes('analytics.self');
  const [own, setOwn] = useState(!company);
  const [loaded, setLoaded] = useState(null);
  const mine = personal && (own || !company);
  const canRead = company || personal;
  const chart = route === 'finance';
  const canShowChart = chart && canRead && permissions.includes('finance.revenue.read');
  const reportKey = [workspaceId, actor, permissions.join(','), data.cursor, route, period, mine].join(':');

  useEffect(() => {
    if (!canRead || !online) return;
    let obsolete = false;
    const range = period === 'all' ? { from: null, to: null } : getPeriod(period);
    const query = ({ from, to }) => api('team/stats', {
      p_workspace: workspaceId, p_actor: actor, p_member: mine ? actor : null, p_from: from, p_to: to,
    });
    async function load() {
      try {
        const metrics = await query(range);
        if (obsolete) return;
        setLoaded({ key: reportKey, metrics });
        if (!chart || !Object.hasOwn(metrics, 'revenueMinor')) return;
        const ranges = reportRanges(period);
        const series = await api('team/stats-series', {
          p_workspace: workspaceId, p_actor: actor, p_member: mine ? actor : null, p_ranges: ranges,
        });
        if (obsolete) return;
        if (series.length !== ranges.length) throw new Error('Не удалось загрузить график.');
        const rows = ranges.map((range, index) => {
          const values = series[index];
          return {
            key: range.from, label: formatShortDate(range.from),
            fullLabel: range.from === range.to ? range.from : range.from + ' — ' + range.to,
            income: Number(values.revenueMinor) / 100,
            profit: Number(values.netMinor ?? values.grossMinor ?? 0) / 100,
          };
        });
        setLoaded({ key: reportKey, metrics, rows });
      } catch (error) {
        if (!obsolete) setLoaded(current => current?.key === reportKey
          ? { ...current, chartError: true }
          : { key: reportKey, error: error.message });
      }
    }
    void load();
    return () => { obsolete = true; };
  }, [api, workspaceId, actor, canRead, chart, mine, online, period, reportKey]);

  const current = loaded?.key === reportKey ? loaded : null;
  const stats = current?.metrics;
  const products = data.products.filter(item => !item.archived && item.quantity > 0);
  const metrics = [
    ['revenueMinor', 'Выручка', Coins], ['netMinor', 'Чистая прибыль', ChartNoAxesCombined],
    ...(!Object.hasOwn(stats ?? {}, 'netMinor') ? [['grossMinor', 'Валовая прибыль', ChartNoAxesCombined]] : []),
    ...(chart ? [['expensesMinor', 'Операционные расходы', Wallet]] : []),
    ...(route === 'sales' ? [['sales', 'Продажи', ChartNoAxesCombined], ['returns', 'Возвраты и компенсации', ChartNoAxesCombined],
      ['reservations', 'Бронирования', Smartphone]] : []),
  ].filter(([key]) => Object.hasOwn(stats ?? {}, key)).map(([key, label, Icon]) => ({
    label, Icon, value: ['sales', 'returns', 'reservations'].includes(key) ? stats[key] : formatMinor(stats[key]),
  }));
  if (route === 'dashboard' && permissions.includes('stock.read')) metrics.push(
    { label: 'На складе', Icon: Smartphone, value: products.filter(item => !item.inRepair).reduce((sum, item) => sum + item.quantity, 0) + ' шт.', onClick: () => navigate('purchase') },
    { label: 'В ремонте', Icon: Wrench, value: products.filter(item => item.inRepair).length + ' шт.', onClick: () => navigate('repairs') },
  );

  return <>
    {canRead && <div className="pb-report-toolbar">
      <PeriodSelect value={period} onChange={setPeriod} />
      {company && personal && <div className="pb-tabs" aria-label="Область статистики">
        <button aria-pressed={!mine} onClick={() => setOwn(false)}>Предприятие</button>
        <button aria-pressed={mine} onClick={() => setOwn(true)}>Моя статистика</button>
      </div>}
    </div>}
    <Metrics items={metrics} />
    {current?.error && <p role="alert" className="notice error">{current.error}</p>}
    {canRead && !stats && !current?.error && <p className="pb-empty" role="status">{online ? 'Загружаем показатели…' : 'Показатели недоступны без подключения.'}</p>}
    {!canRead && route === 'dashboard' && !metrics.length && <p className="pb-empty">У вашей роли нет доступа к показателям предприятия.</p>}
    {canShowChart && <Disclosure label="Динамика">
      {current?.rows ? <FinanceChart data={current.rows} series={[
        { key: 'income', label: 'Выручка' },
        ...(Object.hasOwn(stats, 'grossMinor') || Object.hasOwn(stats, 'netMinor') ? [{ key: 'profit', label: Object.hasOwn(stats, 'netMinor') ? 'Чистая прибыль' : 'Валовая прибыль' }] : []),
      ]} /> : <p className="pb-empty" role="status">
        {!online && !stats ? 'График недоступен без подключения.'
          : current?.chartError || current?.error || (stats && !Object.hasOwn(stats, 'revenueMinor'))
            ? 'Не удалось загрузить график.' : 'Загружаем график…'}
      </p>}
    </Disclosure>}
  </>;
}
