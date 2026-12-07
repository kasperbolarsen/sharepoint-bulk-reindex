import { encodeODataString, guidPattern, sharePointUrl } from './ReportSummary';

export interface IRunFolder {
  runId: string;
  folderUrl: string;
  createdUtc: string;
}

export interface IReportLibrary {
  siteUrl: string;
  runs: IRunFolder[];
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

export function selectReportRun(runs: IRunFolder[], selection: string): IRunFolder | undefined {
  if (selection === 'latest') return runs[0];
  const run = runs.find(folder => folder.runId === selection);
  if (!run) throw new Error('The selected run is no longer available in this report library.');
  return run;
}

export async function loadReportLibrary(
  libraryUrl: string, origin: string, readJson: (url: string) => Promise<unknown>
): Promise<IReportLibrary> {
  const library = sharePointUrl(libraryUrl.trim(), origin);
  const libraryPath = decodeURIComponent(library.pathname).replace(/\/+$/, '');
  const lookup = await readJson(`${origin}/_api/SP.Web.GetWebUrlFromPageUrl(@v)?@v='${encodeODataString(library.href)}'`);
  if (!isRecord(lookup) || typeof lookup.value !== 'string') {
    throw new Error('SharePoint did not return the web containing the report library.');
  }
  const site = sharePointUrl(lookup.value, origin);
  const sitePath = decodeURIComponent(site.pathname).replace(/\/+$/, '');
  if (!libraryPath.toLowerCase().startsWith(`${sitePath.toLowerCase()}/`)) {
    throw new Error('The report library must be inside the resolved SharePoint web.');
  }
  const reportsPath = `${libraryPath}/ReindexReports`;
  const endpoint = `${site.href.replace(/\/+$/, '')}/_api/web/GetFolderByServerRelativePath(decodedUrl='${encodeODataString(reportsPath)}')/ListItemAllFields/ParentList/Items`;
  const filter = `FSObjType eq 1 and FileDirRef eq '${reportsPath.replace(/'/g, "''")}'`;
  let nextUrl: string | undefined = `${endpoint}?$select=FileLeafRef,Created&$filter=${encodeURIComponent(filter).replace(/'/g, '%27')}&$orderby=Created%20desc,Id%20desc&$top=100`;
  const seenPages = new Set<string>();
  const runs = new Map<string, IRunFolder>();
  while (nextUrl) {
    if (seenPages.has(nextUrl)) throw new Error('SharePoint repeated a run-history page.');
    seenPages.add(nextUrl);
    const result = await readJson(nextUrl);
    if (!isRecord(result) || !Array.isArray(result.value)) throw new Error('Invalid SharePoint run-history response.');
    for (const item of result.value) {
      if (!isRecord(item) || typeof item.FileLeafRef !== 'string') throw new Error('Invalid report folder metadata.');
      if (!guidPattern.test(item.FileLeafRef)) continue;
      if (typeof item.Created !== 'string' || !Number.isFinite(Date.parse(item.Created))) {
        throw new Error('A report folder is missing a valid creation time.');
      }
      const runId = item.FileLeafRef.toLowerCase();
      runs.set(runId, {
        runId, createdUtc: item.Created,
        folderUrl: `${library.origin}${library.pathname.replace(/\/+$/, '')}/ReindexReports/${item.FileLeafRef}`
      });
    }
    const continuation: unknown = result['odata.nextLink'] ?? result['@odata.nextLink'];
    if (continuation === undefined) {
      nextUrl = undefined;
    } else {
      if (typeof continuation !== 'string' || !continuation) throw new Error('Invalid run-history continuation link.');
      const next: URL = new URL(continuation, nextUrl);
      if (next.origin !== origin || next.username || next.password || next.hash ||
          decodeURIComponent(next.pathname).toLowerCase() !== decodeURIComponent(new URL(endpoint).pathname).toLowerCase()) {
        throw new Error('SharePoint returned a run-history continuation outside the report library.');
      }
      nextUrl = next.href;
    }
  }
  return {
    siteUrl: site.href.replace(/\/+$/, ''),
    runs: Array.from(runs.values()).sort((a, b) =>
      Date.parse(b.createdUtc) - Date.parse(a.createdUtc) || a.runId.localeCompare(b.runId))
  };
}
