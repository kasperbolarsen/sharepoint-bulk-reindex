import { Version } from '@microsoft/sp-core-library';
import { type IPropertyPaneConfiguration, PropertyPaneTextField } from '@microsoft/sp-property-pane';
import { BaseClientSideWebPart } from '@microsoft/sp-webpart-base';
import type { IReadonlyTheme } from '@microsoft/sp-component-base';
import { SPHttpClient } from '@microsoft/sp-http';
import { escape } from '@microsoft/sp-lodash-subset';

import styles from './ReindexDashboardWebPart.module.scss';
import * as strings from 'ReindexDashboardWebPartStrings';
import { type IReportSummary, getReportLocation, isReportStale, parseReportSummary } from './ReportSummary';
import { type IReportLibrary, loadReportLibrary, selectReportRun } from './ReportLibrary';

export interface IReindexDashboardWebPartProps {
  libraryUrl: string;
  reportSiteUrl?: string;
  runFolderUrl?: string;
}

export default class ReindexDashboardWebPart extends BaseClientSideWebPart<IReindexDashboardWebPartProps> {
  private _timer: number | undefined;
  private _generation: number = 0;
  private _summary: IReportSummary | undefined;
  private _error: string = '';
  private _loading: boolean = false;
  private _library: IReportLibrary | undefined;
  private _selection: string = 'latest';
  private _selectedRunId: string | undefined;
  private _location: ReturnType<typeof getReportLocation> | undefined;

  public render(): void {
    this._stopPolling();
    const generation = ++this._generation;
    this._summary = undefined;
    this._error = '';
    this._loading = false;
    this._library = undefined;
    this._selection = 'latest';
    this._selectedRunId = undefined;
    this._location = undefined;
    if (!this.properties.libraryUrl?.trim()) {
      this.domElement.innerHTML = `<section class="${styles.reindexDashboard}"><h2>${escape(strings.Title)}</h2>
        <p>${escape(strings.ConfigureMessage)}</p></section>`;
      return;
    }
    this._draw();
    void this._refresh(generation);
    this._timer = window.setInterval(() => { void this._refresh(generation); }, 60000);
  }

  private async _refresh(generation: number): Promise<void> {
    if (this._loading || generation !== this._generation) return;
    this._loading = true;
    this._draw();
    try {
      const library = await loadReportLibrary(
        this.properties.libraryUrl, window.location.origin,
        async url => this._readJson(url, strings.LibraryNotFound)
      );
      if (generation !== this._generation) return;
      this._library = library;
      if (this._selection !== 'latest' && !library.runs.some(run => run.runId === this._selection)) {
        this._summary = undefined;
        this._location = undefined;
      }
      const run = selectReportRun(library.runs, this._selection);
      if (this._selectedRunId !== run?.runId) {
        this._summary = undefined;
        this._location = undefined;
        this._error = '';
      }
      this._selectedRunId = run?.runId;
      if (!run) {
        this._error = '';
        return;
      }
      const location = getReportLocation(library.siteUrl, run.folderUrl, window.location.origin);
      this._location = location;
      this._draw();
      const summary = parseReportSummary(await this._readJson(location.summaryApiUrl, strings.NotFound));
      if (summary.runId.toLowerCase() !== location.runId.toLowerCase()) {
        throw new Error(strings.RunMismatch);
      }
      if (generation !== this._generation) return;
      this._summary = summary;
      this._error = '';
    } catch (error) {
      if (generation !== this._generation) return;
      this._error = error instanceof Error ? error.message : strings.LoadFailed;
    } finally {
      if (generation === this._generation) {
        this._loading = false;
        this._draw();
      }
    }
  }

  private async _readJson(url: string, notFound: string): Promise<unknown> {
    const response = await this.context.spHttpClient.get(
      `${url}${url.indexOf('?') === -1 ? '?' : '&'}dashboardRefresh=${Date.now()}`,
      SPHttpClient.configurations.v1,
      { headers: { Accept: 'application/json;odata=nometadata', 'OData-Version': '3.0', 'Cache-Control': 'no-cache' } }
    );
    if (!response.ok) {
      if (response.status === 404) throw new Error(notFound);
      if (response.status === 401 || response.status === 403) throw new Error(strings.AccessDenied);
      throw new Error(`${strings.LoadFailed} (HTTP ${response.status})`);
    }
    const body: unknown = await response.json();
    return body;
  }

  private _draw(): void {
    const summary = this._summary;
    let content = '';
    if (summary && this._location) {
      const percentage = summary.totalKnown && summary.selectedTargets > 0
        ? Math.floor(summary.completedTargets / summary.selectedTargets * 100) : 0;
      const progress = summary.totalKnown
        ? `<p>${escape(strings.Processed)}: <strong>${summary.completedTargets} / ${summary.selectedTargets}</strong></p>
            <progress aria-label="${escape(strings.Processed)}" max="${summary.selectedTargets || 1}"
              value="${summary.completedTargets}"></progress>`
        : `<p>${escape(strings.Discovering)}</p>`;
      const location = this._location;
      const counts: [string, number][] = [
        [strings.Accepted, summary.counts.RequestAccepted], [strings.Pending, summary.counts.Pending],
        [strings.Processing, summary.counts.Processing], [strings.Skipped, summary.counts.Skipped],
        [strings.Failed, summary.counts.Failed], [strings.Preview, summary.counts.Preview]
      ];
      content = `
        <p><strong>${escape(strings.StatusLabels[summary.status])}</strong>
          ${summary.totalKnown && summary.selectedTargets > 0 ? ` &mdash; ${percentage}%` : ''}
          ${summary.testMode ? ` &mdash; ${escape(strings.TestMode)}` : ''}</p>
        ${progress}
        <dl class="${styles.counts}">${counts.map(([label, count]) =>
          `<div><dt>${escape(label)}</dt><dd>${count}</dd></div>`).join('')}</dl>
        <p>${escape(strings.SiteCollections)}: ${summary.selectedSites}</p>
        ${summary.error ? `<p class="${styles.error}">${escape(summary.error)}</p>` : ''}
        ${isReportStale(summary, Date.now()) ? `<p class="${styles.warning}" role="status">${escape(strings.Stale)}</p>` : ''}
        <p>${escape(strings.Updated)}: <time datetime="${escape(summary.generatedUtc)}">${escape(new Date(summary.generatedUtc).toLocaleString())}</time></p>
        <p><a href="${escape(location.csvUrl)}">${escape(strings.DownloadCsv)}</a>
          &nbsp;|&nbsp; <a href="${escape(location.htmlUrl)}">${escape(strings.OpenReport)}</a></p>`;
    } else if (!this._error) {
      content = `<p role="status">${escape(this._library?.runs.length === 0 ? strings.NoRuns : strings.Loading)}</p>`;
    }
    this.domElement.innerHTML = `<section class="${styles.reindexDashboard}" aria-label="${escape(strings.Title)}">
      <header><h2>${escape(strings.Title)}</h2><button type="button" ${this._loading ? 'disabled' : ''}>${escape(strings.Refresh)}</button></header>
      ${this._library && this._library.runs.length > 0 ? `<label>${escape(strings.SelectRun)}
        <select aria-label="${escape(strings.SelectRun)}" ${this._loading ? 'disabled' : ''}>
          <option value="latest" ${this._selection === 'latest' ? 'selected' : ''}>${escape(strings.NewestRun)}</option>
          ${this._selection !== 'latest' && !this._library.runs.some(run => run.runId === this._selection) ? `<option selected disabled>${escape(strings.UnavailableRun)}</option>` : ''}
          ${this._library.runs.map(run => `<option value="${escape(run.runId)}" ${this._selection === run.runId ? 'selected' : ''}>${escape(new Date(run.createdUtc).toLocaleString())} - ${escape(run.runId)}</option>`).join('')}
        </select></label>` : ''}
      ${this._selectedRunId ? `<p class="${styles.runId}">${escape(strings.Run)}: ${escape(this._selectedRunId)}</p>` : ''}
      ${this._error ? `<p class="${styles.error}" role="alert">${escape(this._error)} ${summary ? escape(strings.OldSnapshot) : ''}</p>` : ''}
      ${content}
      <p class="${styles.note}">${escape(strings.SnapshotNote)}</p>
      <p class="${styles.note}">${escape(strings.AcceptanceNote)}</p>
    </section>`;
    const button = this.domElement.querySelector('button');
    if (button) button.onclick = () => { void this._refresh(this._generation); };
    const selector = this.domElement.querySelector('select');
    if (selector) selector.onchange = () => {
      this._selection = selector.value;
      this._summary = undefined;
      this._location = undefined;
      this._error = '';
      void this._refresh(this._generation);
    };
  }

  private _stopPolling(): void {
    if (this._timer !== undefined) window.clearInterval(this._timer);
    this._timer = undefined;
  }

  protected onDispose(): void {
    ++this._generation;
    this._stopPolling();
  }

  protected onThemeChanged(theme: IReadonlyTheme | undefined): void {
    if (theme?.semanticColors) {
      this.domElement.style.setProperty('--bodyText', theme.semanticColors.bodyText || null);
      this.domElement.style.setProperty('--bodyBackground', theme.semanticColors.bodyBackground || null);
      this.domElement.style.setProperty('--link', theme.semanticColors.link || null);
    }
  }

  protected onAfterDeserialize(properties: IReindexDashboardWebPartProps): IReindexDashboardWebPartProps {
    if (!properties.libraryUrl && properties.runFolderUrl) {
      properties.libraryUrl = properties.runFolderUrl.replace(
        /\/ReindexReports\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\/?$/i, ''
      );
    }
    delete properties.reportSiteUrl;
    delete properties.runFolderUrl;
    return properties;
  }

  protected get dataVersion(): Version { return Version.parse('1.1'); }

  protected getPropertyPaneConfiguration(): IPropertyPaneConfiguration {
    return {
      pages: [{
        header: { description: strings.PropertyPaneDescription },
        groups: [{
          groupName: strings.ReportSettings,
          groupFields: [
            PropertyPaneTextField('libraryUrl', { label: strings.LibraryLabel, description: strings.LibraryHelp })
          ]
        }]
      }]
    };
  }
}
