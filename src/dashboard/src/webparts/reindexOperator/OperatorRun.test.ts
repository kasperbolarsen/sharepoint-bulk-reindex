import { canStartOperatorRun } from './OperatorRun';

describe('operator run readiness', () => {
  it('requires a preview of the current query and a report destination', () => {
    expect(canStartOperatorRun('query', 'https://example.test/library', 'query', 'blob:preview')).toBe(true);
    expect(canStartOperatorRun('changed', 'https://example.test/library', 'query', 'blob:preview')).toBe(false);
    expect(canStartOperatorRun('query', 'https://example.test/library', 'query', '')).toBe(false);
    expect(canStartOperatorRun('query', ' ', 'query', 'blob:preview')).toBe(false);
  });
});
