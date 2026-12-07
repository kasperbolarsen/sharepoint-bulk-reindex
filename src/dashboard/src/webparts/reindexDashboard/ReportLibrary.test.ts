import { loadReportLibrary, selectReportRun } from './ReportLibrary';

const origin = 'https://contoso.sharepoint.com';
const site = `${origin}/sites/reports`;
const library = `${site}/Shared%20Documents`;
const older = 'b671932c-4ea3-468d-ae75-e548e7966c1e';
const newer = '7bcc9b60-f783-4046-bb52-d5b3e258f2cc';

describe('Report library run history', () => {
  it('resolves a different web and reads all pages before selecting by creation time', async () => {
    let firstPage = '';
    const readJson = jest.fn(async (url: string): Promise<unknown> => {
      if (url.indexOf('GetWebUrlFromPageUrl') !== -1) return { value: site };
      if (url.indexOf('$skiptoken') === -1) {
        firstPage = url;
        return {
          value: [
            { FileLeafRef: older, Created: '2026-12-03T11:00:00Z', Modified: '2026-12-05T00:00:00Z' },
            { FileLeafRef: 'unrelated-folder', Created: '2026-12-05T00:00:00Z' }
          ],
          'odata.nextLink': `${url}&$skiptoken=page2`
        };
      }
      return { value: [{ FileLeafRef: newer, Created: '2026-12-03T15:00:00Z' }] };
    });
    const result = await loadReportLibrary(library, origin, readJson);
    expect(result.siteUrl).toBe(site);
    expect(result.runs.map(run => run.runId)).toEqual([newer, older]);
    expect(result.runs[0].folderUrl).toBe(`${library}/ReindexReports/${newer}`);
    expect(firstPage).toContain('ListItemAllFields/ParentList/Items');
    expect(decodeURIComponent(firstPage)).toContain(`FileDirRef eq '/sites/reports/Shared Documents/ReindexReports'`);
    expect(readJson).toHaveBeenCalledTimes(3);
    expect(selectReportRun(result.runs, 'latest')?.runId).toBe(newer);
    expect(selectReportRun(result.runs, older)?.runId).toBe(older);
  });

  it('keeps an explicitly selected older run when a newer run appears', () => {
    const oldRun = { runId: older, folderUrl: `${library}/ReindexReports/${older}`, createdUtc: '2026-12-03T11:00:00Z' };
    const newRun = { runId: newer, folderUrl: `${library}/ReindexReports/${newer}`, createdUtc: '2026-12-03T15:00:00Z' };
    expect(selectReportRun([oldRun], 'latest')).toBe(oldRun);
    expect(selectReportRun([newRun, oldRun], 'latest')).toBe(newRun);
    expect(selectReportRun([newRun, oldRun], older)).toBe(oldRun);
    expect(() => selectReportRun([newRun], older)).toThrow('no longer available');
    expect(selectReportRun([], 'latest')).toBeUndefined();
  });

  it('distinguishes an empty history from a malformed response', async () => {
    const readJson = jest.fn(async (): Promise<unknown> => ({ value: site }));
    readJson.mockResolvedValueOnce({ value: site }).mockResolvedValueOnce({ value: [] });
    expect((await loadReportLibrary(library, origin, readJson)).runs).toEqual([]);
    readJson.mockResolvedValueOnce({ value: site }).mockResolvedValueOnce({});
    await expect(loadReportLibrary(library, origin, readJson)).rejects.toThrow('Invalid SharePoint run-history');
    readJson.mockResolvedValueOnce({ value: site }).mockResolvedValueOnce({ value: [{ FileLeafRef: newer, Created: 'invalid' }] });
    await expect(loadReportLibrary(library, origin, readJson)).rejects.toThrow('creation time');
  });

  it('fails atomically when a later history page fails rather than selecting from a partial list', async () => {
    const readJson = jest.fn(async (url: string): Promise<unknown> => {
      if (url.indexOf('GetWebUrlFromPageUrl') !== -1) return { value: site };
      if (url.indexOf('page2') !== -1) throw new Error('History unavailable');
      return { value: [{ FileLeafRef: older, Created: '2026-12-03T11:00:00Z' }], 'odata.nextLink': `${url}&$skiptoken=page2` };
    });
    await expect(loadReportLibrary(library, origin, readJson)).rejects.toThrow('History unavailable');
  });

  it('rejects external library URLs, resolved webs and continuation links', async () => {
    const readJson = jest.fn(async (): Promise<unknown> => ({ value: site }));
    await expect(loadReportLibrary('https://external.example/reports', origin, readJson)).rejects.toThrow('same SharePoint host');
    expect(readJson).not.toHaveBeenCalled();
    readJson.mockResolvedValueOnce({ value: 'https://external.example/sites/reports' });
    await expect(loadReportLibrary(library, origin, readJson)).rejects.toThrow('same SharePoint host');
    readJson.mockResolvedValueOnce({ value: site }).mockResolvedValueOnce({ value: [], 'odata.nextLink': `${origin}/_api/other` });
    await expect(loadReportLibrary(library, origin, readJson)).rejects.toThrow('outside the report library');
  });

  it('detects repeated pages instead of looping forever', async () => {
    const readJson = jest.fn(async (url: string): Promise<unknown> =>
      url.indexOf('GetWebUrlFromPageUrl') !== -1 ? { value: site } : { value: [], 'odata.nextLink': url });
    await expect(loadReportLibrary(library, origin, readJson)).rejects.toThrow('repeated');
  });
});
