import { getReportLocation, isReportStale, parseReportSummary, type IReportSummary } from './ReportSummary';

function snapshot(): IReportSummary {
  return {
    schemaVersion: 1, runId: '7bcc9b60-f783-4046-bb52-d5b3e258f2cc', status: 'Running',
    testMode: false, generatedUtc: '2026-12-04T10:00:00Z', totalKnown: true,
    selectedSites: 1, selectedTargets: 3, completedTargets: 2,
    counts: { RequestAccepted: 1, Skipped: 1, Failed: 0, Preview: 0, Pending: 1, Processing: 0 },
    error: '', publicationIntervalSeconds: 300
  };
}

describe('Dashboard report snapshots', () => {
  it('counts outcomes rather than treating every processed target as accepted', () => {
    const report = parseReportSummary(snapshot());
    expect(report.completedTargets).toBe(2);
    expect(report.counts.RequestAccepted).toBe(1);
    expect(isReportStale(report, Date.parse('2026-12-04T10:11:01Z'))).toBe(true);
    report.publicationIntervalSeconds = 1800;
    expect(isReportStale(report, Date.parse('2026-12-04T10:11:01Z'))).toBe(false);
  });

  it('supports discovery and empty completed runs without inventing a target count', () => {
    const report = snapshot();
    report.status = 'Discovering';
    report.totalKnown = false;
    expect(parseReportSummary(report).totalKnown).toBe(false);
    report.status = 'Completed';
    report.totalKnown = true;
    report.selectedTargets = 0;
    report.completedTargets = 0;
    report.selectedSites = 0;
    report.counts = { RequestAccepted: 0, Skipped: 0, Failed: 0, Preview: 0, Pending: 0, Processing: 0 };
    expect(parseReportSummary(report).selectedTargets).toBe(0);
    expect(isReportStale(report, Date.parse('2026-12-05T10:00:00Z'))).toBe(false);
  });

  it('rejects malformed or contradictory snapshots instead of showing misleading progress', () => {
    expect(() => parseReportSummary({ ...snapshot(), schemaVersion: 2 })).toThrow();
    expect(() => parseReportSummary({ ...snapshot(), selectedTargets: 4 })).toThrow();
    expect(() => parseReportSummary({ ...snapshot(), completedTargets: 3 })).toThrow();
    expect(() => parseReportSummary({ ...snapshot(), status: 'Completed' })).toThrow();
    expect(() => parseReportSummary({ ...snapshot(), generatedUtc: 'invalid' })).toThrow();
    expect(() => parseReportSummary({ ...snapshot(), counts: { ...snapshot().counts, Pending: -1 } })).toThrow();
  });

  it('reads decoded SharePoint paths safely, including apostrophes, percent and hash characters', () => {
    const run = snapshot().runId;
    const location = getReportLocation(
      'https://contoso.sharepoint.com/sites/reports',
      `https://contoso.sharepoint.com/sites/reports/Shared%20Documents/O%27Brien%20%25%23/ReindexReports/${run}`,
      'https://contoso.sharepoint.com'
    );
    expect(location.runId).toBe(run);
    expect(location.summaryApiUrl).toContain("GetFileByServerRelativePath(decodedUrl='");
    expect(location.summaryApiUrl).toContain('O%27%27Brien%20%25%23');
    expect(location.csvUrl).toContain(`/ReindexReports/${run}/report.csv`);
  });

  it('rejects external, sharing and wrong-site locations before making any request', () => {
    const site = 'https://contoso.sharepoint.com/sites/reports';
    const origin = 'https://contoso.sharepoint.com';
    const run = snapshot().runId;
    expect(() => getReportLocation(site, `https://external.example/${run}`, origin)).toThrow();
    expect(() => getReportLocation(site, `${site}/Shared%20Documents/${run}?share=1`, origin)).toThrow();
    expect(() => getReportLocation(site, `https://contoso.sharepoint.com/sites/other/${run}`, origin)).toThrow();
    expect(() => getReportLocation(site, `${site}/Shared%20Documents/not-a-run`, origin)).toThrow();
    expect(() => getReportLocation(site, `${site}/Shared%20Documents/${run}#file`, origin)).toThrow();
  });
});
