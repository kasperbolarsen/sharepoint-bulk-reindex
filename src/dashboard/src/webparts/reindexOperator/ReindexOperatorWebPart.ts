import { BaseClientSideWebPart } from '@microsoft/sp-webpart-base';
import { AadHttpClient } from '@microsoft/sp-http';
import { escape } from '@microsoft/sp-lodash-subset';
import { operatorApiResource, operatorApiUrl } from './OperatorConfig';
import { canStartOperatorRun } from './OperatorRun';
import * as strings from 'ReindexOperatorWebPartStrings';

export default class ReindexOperatorWebPart extends BaseClientSideWebPart<Record<string, never>> {
  private busy = false;
  private previewQuery = '';
  private previewUrl = '';
  private previewComplete = false;
  private message = '';
  private query = '';
  private destination = '';
  private disposed = false;

  public render(): void {
    if (!operatorApiUrl || !operatorApiResource) {
      this.domElement.innerHTML = `<section><h2>${escape(strings.Title)}</h2><p>${escape(strings.NotConfigured)}</p></section>`;
      return;
    }
    this.draw();
  }

  private draw(): void {
    const previewReady = !!this.previewUrl && this.previewQuery === this.query;
    this.domElement.innerHTML = `<section aria-label="${escape(strings.Title)}">
      <h2>${escape(strings.Title)}</h2>
      <p>${escape(strings.SearchNote)}</p>
      <label>${escape(strings.QueryLabel)}<br><textarea rows="4" style="width:100%" ${this.busy ? 'disabled' : ''}>${escape(this.query)}</textarea></label>
      <p><label>${escape(strings.DestinationLabel)}<br><input type="url" style="width:100%" value="${escape(this.destination)}" ${this.busy ? 'disabled' : ''}></label></p>
      <button type="button" data-action="preview" ${this.busy ? 'disabled' : ''}>${escape(strings.Preview)}</button>
      <button type="button" data-action="start" ${this.busy || !this.previewComplete || !canStartOperatorRun(this.query, this.destination, this.previewQuery, this.previewUrl) ? 'disabled' : ''}>${escape(strings.Start)}</button>
      ${previewReady ? `<p><a href="${escape(this.previewUrl)}" download="search-preview.csv">${escape(strings.Download)}</a></p>` : ''}
      ${this.message ? `<p role="status">${escape(this.message)}</p>` : ''}
      <p>${escape(strings.AcceptanceNote)}</p>
    </section>`;
    const query = this.domElement.querySelector('textarea');
    const destination = this.domElement.querySelector('input');
    const preview = this.domElement.querySelector<HTMLButtonElement>('[data-action="preview"]');
    const start = this.domElement.querySelector<HTMLButtonElement>('[data-action="start"]');
    if (query) query.oninput = () => {
      this.query = query.value;
      if (start) start.disabled = !this.previewComplete || !canStartOperatorRun(this.query, this.destination, this.previewQuery, this.previewUrl);
    };
    if (destination) destination.oninput = () => {
      this.destination = destination.value;
      if (start) start.disabled = !this.previewComplete || !canStartOperatorRun(this.query, this.destination, this.previewQuery, this.previewUrl);
    };
    if (preview) preview.onclick = () => { void this.submit(true); };
    if (start) start.onclick = () => { void this.submit(false); };
  }

  private async submit(preview: boolean): Promise<void> {
    if (this.busy) return;
    if (!this.query.trim()) {
      this.message = strings.QueryRequired;
      this.draw();
      return;
    }
    if (!preview && (!this.previewComplete || !canStartOperatorRun(this.query, this.destination, this.previewQuery, this.previewUrl))) {
      this.message = strings.PreviewRequired;
      this.draw();
      return;
    }
    if (!preview && !window.confirm(strings.Confirm)) return;
    const submittedQuery = this.query;
    if (preview) this.clearPreview();
    this.busy = true;
    this.message = preview ? strings.Previewing : strings.Starting;
    this.draw();
    try {
      const url = new URL(operatorApiUrl);
      if (url.protocol !== 'https:' || url.username || url.password || url.search || url.hash) {
        throw new Error(strings.InvalidApi);
      }
      const client = await this.context.aadHttpClientFactory.getClient(operatorApiResource);
      const response = await client.post(url.toString(), AadHttpClient.configurations.v1, {
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(preview
          ? { SearchQuery: submittedQuery, PreviewMode: true }
          : { SearchQuery: submittedQuery, ReportDestinationUrl: this.destination, PreviewMode: false })
      });
      if (response.status === 403) {
        this.message = strings.AccessDenied;
        return;
      }
      if (!response.ok) throw new Error(`${strings.RequestFailed} (HTTP ${response.status}).`);
      if (this.disposed) return;
      if (preview) {
        if (response.status !== 200 || !response.headers.get('content-type')?.toLowerCase().startsWith('text/csv')) {
          throw new Error(strings.InvalidCsv);
        }
        const blob = await response.blob();
        if (this.disposed) return;
        this.previewUrl = URL.createObjectURL(blob);
        this.previewQuery = submittedQuery;
        this.previewComplete = response.headers.get('x-reindex-inventory-status') === 'Complete';
        this.message = this.previewComplete ? strings.PreviewReady : strings.PreviewIncomplete;
      } else {
        const result: unknown = await response.json();
        if (this.disposed) return;
        if (response.status !== 202 || !result || typeof result !== 'object' ||
          !('RunId' in result) || typeof result.RunId !== 'string' ||
          !('TestMode' in result) || typeof result.TestMode !== 'boolean') {
          throw new Error(strings.InvalidResponse);
        }
        this.message = `${strings.RunRequested}: ${result.RunId}. ${result.TestMode ? strings.TestMode : strings.LiveMode}`;
        this.clearPreview();
      }
    } catch (error) {
      const detail = error instanceof Error ? error.message : strings.UnknownError;
      this.message = preview ? `${strings.PreviewFailed}: ${detail}` :
        `${strings.StartFailed}: ${detail} ${strings.RetryWarning}`;
    } finally {
      this.busy = false;
      if (!this.disposed) this.draw();
    }
  }

  private clearPreview(): void {
    if (this.previewUrl) URL.revokeObjectURL(this.previewUrl);
    this.previewUrl = '';
    this.previewQuery = '';
    this.previewComplete = false;
  }

  protected onDispose(): void {
    this.disposed = true;
    this.clearPreview();
  }
}
