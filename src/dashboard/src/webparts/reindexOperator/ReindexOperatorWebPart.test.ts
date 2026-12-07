jest.mock('@microsoft/sp-webpart-base', () => ({ BaseClientSideWebPart: class {} }));
jest.mock('@microsoft/sp-http', () => ({ AadHttpClient: { configurations: { v1: {} } } }));
jest.mock('@microsoft/sp-lodash-subset', () => ({ escape: (value: string) => value }));
jest.mock('./OperatorConfig', () => ({
  operatorApiUrl: 'https://example.test/api/operator/reindex-runs',
  operatorApiResource: 'api://example'
}));
jest.mock('ReindexOperatorWebPartStrings', () => ({
  Title: 'Reindex discovery',
  AccessDenied: 'Access denied. Check the Entra security group or app role.',
  RequestFailed: 'Request failed',
  PreviewFailed: 'Preview failed',
  StartFailed: 'Start failed or could not be confirmed',
  RetryWarning: 'Check reports before retrying.',
  PreviewReady: 'Preview ready',
  PreviewIncomplete: 'Preview incomplete'
}), { virtual: true });

import ReindexOperatorWebPart from './ReindexOperatorWebPart';

describe('operator request errors', () => {
  const submit = async (status: number, preview: boolean): Promise<string> => {
    const part: ReindexOperatorWebPart = Object.create(ReindexOperatorWebPart.prototype);
    const domElement = document.createElement('div');
    Object.assign(part, {
      busy: false,
      disposed: false,
      query: 'RefinableString00:*',
      destination: 'https://example.test/library',
      previewQuery: 'RefinableString00:*',
      previewUrl: preview ? '' : 'blob:preview',
      previewComplete: true,
      message: '',
      domElement,
      context: {
        aadHttpClientFactory: {
          getClient: async () => ({ post: async () => ({ ok: false, status }) })
        }
      }
    });
    part.render();
    const button = domElement.querySelector<HTMLButtonElement>(`[data-action="${preview ? 'preview' : 'start'}"]`);
    if (!button) throw new Error('Operator button is missing.');
    button.click();
    await new Promise<void>((resolve) => setTimeout(resolve, 0));
    return domElement.querySelector('[role="status"]')?.textContent || '';
  };

  it.each([true, false])('shows access guidance for HTTP 403 (preview: %s)', async (preview) => {
    jest.spyOn(window, 'confirm').mockReturnValue(true);
    expect(await submit(403, preview)).toBe('Access denied. Check the Entra security group or app role.');
    jest.restoreAllMocks();
  });

  it('retains the retry warning for other start failures', async () => {
    jest.spyOn(window, 'confirm').mockReturnValue(true);
    expect(await submit(500, false)).toBe(
      'Start failed or could not be confirmed: Request failed (HTTP 500). Check reports before retrying.'
    );
    jest.restoreAllMocks();
  });

  it.each([
    ['Complete', true],
    ['Incomplete', false],
    [null, false]
  ])('only allows starting for a confirmed complete CSV (%s)', async (status, canStart) => {
    Object.defineProperty(URL, 'createObjectURL', { value: jest.fn().mockReturnValue('blob:preview'), configurable: true });
    const part: ReindexOperatorWebPart = Object.create(ReindexOperatorWebPart.prototype);
    const domElement = document.createElement('div');
    Object.assign(part, {
      busy: false, disposed: false, query: 'RefinableString00:*',
      destination: 'https://example.test/library', previewQuery: '', previewUrl: '', previewComplete: false,
      message: '', domElement,
      context: {
        aadHttpClientFactory: {
          getClient: async () => ({
            post: async () => ({
              ok: true, status: 200,
              headers: { get: (name: string) => name === 'content-type' ? 'text/csv' : status },
              blob: async () => new Blob(['preview'])
            })
          })
        }
      }
    });
    part.render();
    domElement.querySelector<HTMLButtonElement>('[data-action="preview"]')?.click();
    await new Promise<void>((resolve) => setTimeout(resolve, 0));
    expect(domElement.querySelector('[role="status"]')?.textContent).toBe(canStart ? 'Preview ready' : 'Preview incomplete');
    expect(domElement.querySelector<HTMLButtonElement>('[data-action="start"]')?.disabled).toBe(!canStart);
    expect(domElement.querySelector('a[download]')).not.toBeNull();
  });
});
