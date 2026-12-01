import { describe, expect, it } from 'vitest';
import { nextTicketSorting, parseTicketOrder, parseTicketSort, ticketOrderOptions } from './ticketSorting';

describe('ticket sorting', () => {
  it('accepts the five sortable columns and rejects unknown URL values', () => {
    for (const column of ['title', 'status', 'created_at', 'expected_due_at', 'updated_at']) {
      expect(parseTicketSort(column)).toBe(column);
    }
    expect(parseTicketSort('unexpected')).toBe('created_at');
    expect(parseTicketOrder('unexpected')).toBe('desc');
  });

  it('sorts titles ascending, descending, then restores newest-created first', () => {
    const first = nextTicketSorting({ sort: 'created_at', order: 'desc' }, 'title');
    expect(first).toEqual({ sort: 'title', order: 'asc' });
    const second = nextTicketSorting(first, 'title');
    expect(second).toEqual({ sort: 'title', order: 'desc' });
    expect(nextTicketSorting(second, 'title')).toEqual({ sort: 'created_at', order: 'desc' });
  });

  it('sorts updated dates newest first and toggles to oldest first', () => {
    const first = nextTicketSorting({ sort: 'title', order: 'asc' }, 'updated_at');
    expect(first).toEqual({ sort: 'updated_at', order: 'desc' });
    expect(nextTicketSorting(first, 'updated_at')).toEqual({ sort: 'updated_at', order: 'asc' });
  });

  it('keeps missing deadlines last in both directions', () => {
    expect(ticketOrderOptions('asc')).toEqual({ ascending: true, nullsFirst: false });
    expect(ticketOrderOptions('desc')).toEqual({ ascending: false, nullsFirst: false });
  });
});