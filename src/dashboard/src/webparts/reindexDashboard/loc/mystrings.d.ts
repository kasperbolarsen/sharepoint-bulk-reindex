declare interface IReindexDashboardWebPartStrings {
  Title: string;
  ConfigureMessage: string;
  PropertyPaneDescription: string;
  ReportSettings: string;
  LibraryLabel: string;
  LibraryHelp: string;
  SelectRun: string;
  NewestRun: string;
  UnavailableRun: string;
  NoRuns: string;
  LibraryNotFound: string;
  NotFound: string;
  AccessDenied: string;
  LoadFailed: string;
  RunMismatch: string;
  Processed: string;
  Discovering: string;
  Accepted: string;
  Pending: string;
  Processing: string;
  Skipped: string;
  Failed: string;
  Preview: string;
  TestMode: string;
  Run: string;
  SiteCollections: string;
  Stale: string;
  Updated: string;
  DownloadCsv: string;
  OpenReport: string;
  Loading: string;
  Refresh: string;
  OldSnapshot: string;
  SnapshotNote: string;
  AcceptanceNote: string;
  StatusLabels: Record<import('../ReportSummary').RunStatus, string>;
}

declare module 'ReindexDashboardWebPartStrings' {
  const strings: IReindexDashboardWebPartStrings;
  export = strings;
}
