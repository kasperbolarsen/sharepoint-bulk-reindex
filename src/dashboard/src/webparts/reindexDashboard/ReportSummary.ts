export const outcomes = ['Pending', 'Processing', 'RequestAccepted', 'Skipped', 'Failed', 'Preview'] as const;
export type Outcome = typeof outcomes[number];
export type RunStatus = 'Discovering' | 'Running' | 'Paused' | 'Stopped' | 'Failed' | 'Completed' | 'CompletedWithFailures';

export interface IReportSummary {
  schemaVersion: 1;
  runId: string;
  status: RunStatus;
  testMode: boolean;
  generatedUtc: string;
  totalKnown: boolean;
  selectedSites: number;
  selectedTargets: number;
  completedTargets: number;
  counts: Record<Outcome, number>;
  error: string;
  publicationIntervalSeconds: number;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function isCount(value: unknown): value is number {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0;
}

function isRunStatus(value: unknown): value is RunStatus {
  return typeof value === 'string' &&
    ['Discovering', 'Running', 'Paused', 'Stopped', 'Failed', 'Completed', 'CompletedWithFailures'].indexOf(value) !== -1;
}

export const guidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function sharePointUrl(value: string, origin: string): URL {
  const url = new URL(value);
  if (url.protocol !== 'https:' || url.origin !== origin || url.username || url.password || url.search || url.hash) {
    throw new Error('Use HTTPS report URLs on the same SharePoint host as this page, without query strings.');
  }
  return url;
}

export function encodeODataString(value: string): string {
  return encodeURIComponent(value.replace(/'/g, "''")).replace(/'/g, '%27');
}

export function parseReportSummary(value: unknown): IReportSummary {
  if (!isRecord(value) || value.schemaVersion !== 1 || typeof value.runId !== 'string' ||
      !guidPattern.test(value.runId) || !isRunStatus(value.status) ||
      typeof value.testMode !== 'boolean' || typeof value.totalKnown !== 'boolean' ||
      typeof value.generatedUtc !== 'string' || !Number.isFinite(Date.parse(value.generatedUtc)) ||
      typeof value.error !== 'string' || !isCount(value.selectedSites) ||
      !isCount(value.selectedTargets) || !isCount(value.completedTargets) ||
      !isCount(value.publicationIntervalSeconds) || value.publicationIntervalSeconds < 1 ||
      !isRecord(value.counts)) {
    throw new Error('Invalid or unsupported reindex summary.json. Check the report publisher version.');
  }
  const counts: Record<Outcome, number> = { Pending: 0, Processing: 0, RequestAccepted: 0, Skipped: 0, Failed: 0, Preview: 0 };
  for (const outcome of outcomes) {
    const count = value.counts[outcome];
    if (!isCount(count)) throw new Error(`Invalid reindex summary count: ${outcome}.`);
    counts[outcome] = count;
  }
  const completed = counts.RequestAccepted + counts.Skipped + counts.Failed + counts.Preview;
  const total = completed + counts.Pending + counts.Processing;
  if (total !== value.selectedTargets || completed !== value.completedTargets ||
      value.selectedSites > total || value.totalKnown !== (value.status !== 'Discovering') ||
      (['Completed', 'CompletedWithFailures'].indexOf(value.status) !== -1 && completed !== total)) {
    throw new Error('Inconsistent reindex summary totals or run state.');
  }
  return {
    schemaVersion: 1, runId: value.runId, status: value.status, testMode: value.testMode,
    generatedUtc: value.generatedUtc, totalKnown: value.totalKnown, selectedSites: value.selectedSites,
    selectedTargets: value.selectedTargets, completedTargets: value.completedTargets, counts,
    error: value.error, publicationIntervalSeconds: value.publicationIntervalSeconds
  };
}

export function isReportStale(summary: IReportSummary, now: number): boolean {
  if (['Completed', 'CompletedWithFailures', 'Stopped', 'Failed'].indexOf(summary.status) !== -1) return false;
  return now - Date.parse(summary.generatedUtc) > (summary.publicationIntervalSeconds * 2 + 60) * 1000;
}

export function getReportLocation(siteUrl: string, folderUrl: string, origin: string): {
  runId: string; summaryApiUrl: string; csvUrl: string; htmlUrl: string;
} {
  const site = sharePointUrl(siteUrl, origin);
  const folder = sharePointUrl(folderUrl, origin);
  const sitePath = decodeURIComponent(site.pathname).replace(/\/+$/, '');
  const folderPath = decodeURIComponent(folder.pathname).replace(/\/+$/, '');
  const runId = folderPath.substring(folderPath.lastIndexOf('/') + 1);
  if (!folderPath.toLowerCase().startsWith(`${sitePath.toLowerCase()}/`) || !guidPattern.test(runId)) {
    throw new Error('The run folder must be inside the report site and end with the run ID.');
  }
  const argument = encodeODataString(`${folderPath}/summary.json`);
  const base = `${folder.origin}${folder.pathname.replace(/\/+$/, '')}`;
  return {
    runId,
    summaryApiUrl: `${site.origin}${site.pathname.replace(/\/+$/, '')}/_api/web/GetFileByServerRelativePath(decodedUrl='${argument}')/$value`,
    csvUrl: `${base}/report.csv`, htmlUrl: `${base}/report.html`
  };
}
