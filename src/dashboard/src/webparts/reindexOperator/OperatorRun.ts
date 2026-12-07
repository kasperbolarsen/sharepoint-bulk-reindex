export function canStartOperatorRun(query: string, destination: string, previewQuery: string, previewUrl: string): boolean {
  return !!query.trim() && !!destination.trim() && !!previewUrl && previewQuery === query;
}
