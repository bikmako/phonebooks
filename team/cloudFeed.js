const sections = ['categories', 'products', 'accounts', 'operations'];
const sameAccess = (a, b) => a.role === b.role && String(a.permissions) === String(b.permissions);

export async function readCloudFeed(api, scope, current, onAccessChanged) {
  async function scan(previous) {
    let position = { since: previous?.cursor ?? null, pageSize: 500, recentOnly: true };
    let access = previous;
    const contents = {};
    let totals = previous?.totals ?? null;
    do {
      const page = await api('cloud/feed', { ...scope, p_position: position });
      if (access && !sameAccess(access, page)) return null;
      access = page;
      if (previous && !page.next && previous.cursor === page.cursor && Object.keys(contents).length === 0 &&
        sections.every(section => page[section].length === 0) && !Object.hasOwn(page, 'totals')) return previous;
      for (const section of sections) {
        if (!page[section].length) continue;
        const rows = contents[section] ??= new Map((previous?.[section] ?? []).map(row => [row.id, row]));
        for (const row of page[section]) {
          if (section === 'operations') rows.delete(row.id);
          rows.set(row.id, row);
        }
      }
      if (Object.hasOwn(page, 'totals')) totals = page.totals;
      position = page.next;
    } while (position);
    return {
      ...Object.fromEntries(sections.map(section => [
        section, contents[section] ? [...contents[section].values()] : previous?.[section] ?? [],
      ])),
      operations: contents.operations ? [...contents.operations.values()].slice(-50) : previous?.operations ?? [],
      cursor: access.cursor, role: access.role, permissions: access.permissions, totals,
    };
  }
  try {
    const result = await scan(current);
    if (result) return result;
  } catch (error) {
    if (error.status !== 409) throw error;
  }
  onAccessChanged();
  const reset = await scan(null);
  if (!reset) throw new Error('Права изменились во время загрузки.');
  return reset;
}
