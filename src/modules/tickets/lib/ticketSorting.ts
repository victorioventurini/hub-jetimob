export const TICKET_SORT_COLUMNS = ['title', 'status', 'created_at', 'expected_due_at', 'updated_at'] as const;
export type TicketSortColumn = typeof TICKET_SORT_COLUMNS[number];
export type TicketSortDirection = 'asc' | 'desc';
export interface TicketSorting {
  sort: TicketSortColumn;
  order: TicketSortDirection;
}

export function parseTicketSort(value: string): TicketSortColumn {
  return TICKET_SORT_COLUMNS.find(column => column === value) ?? 'created_at';
}

export function parseTicketOrder(value: string): TicketSortDirection {
  return value === 'asc' ? 'asc' : 'desc';
}

export const ticketSortingSchema = {
  sort: { key: 'sort', defaultValue: 'created_at' as TicketSortColumn, parse: parseTicketSort },
  order: { key: 'order', defaultValue: 'desc' as TicketSortDirection, parse: parseTicketOrder },
};

export function nextTicketSorting(current: TicketSorting, column: TicketSortColumn): TicketSorting {
  const initialOrder = column === 'title' || column === 'status' ? 'asc' : 'desc';
  if (current.sort !== column) return { sort: column, order: initialOrder };
  if (current.order === initialOrder) {
    return { sort: column, order: initialOrder === 'asc' ? 'desc' : 'asc' };
  }
  return { sort: 'created_at', order: 'desc' };
}

/** Applied before the query limit; missing deadlines always come last. */
export function ticketOrderOptions(order: TicketSortDirection) {
  return { ascending: order === 'asc', nullsFirst: false };
}