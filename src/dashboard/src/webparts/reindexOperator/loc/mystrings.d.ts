declare interface IReindexOperatorWebPartStrings {
  Title: string;
  NotConfigured: string;
  SearchNote: string;
  QueryLabel: string;
  DestinationLabel: string;
  Preview: string;
  Start: string;
  Download: string;
  AcceptanceNote: string;
  QueryRequired: string;
  PreviewRequired: string;
  Confirm: string;
  Previewing: string;
  Starting: string;
  InvalidApi: string;
  RequestFailed: string;
  AccessDenied: string;
  InvalidCsv: string;
  PreviewReady: string;
  PreviewIncomplete: string;
  InvalidResponse: string;
  RunRequested: string;
  TestMode: string;
  LiveMode: string;
  UnknownError: string;
  PreviewFailed: string;
  StartFailed: string;
  RetryWarning: string;
}

declare module 'ReindexOperatorWebPartStrings' {
  const strings: IReindexOperatorWebPartStrings;
  export = strings;
}
